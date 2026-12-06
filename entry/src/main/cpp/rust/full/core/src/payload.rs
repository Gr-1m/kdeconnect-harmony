// SPDX-FileCopyrightText: 2026 KDE Connect HarmonyOS contributors
// SPDX-License-Identifier: GPL-2.0-or-later
//! 二进制 payload 传输（`payload/payload.cpp` 的 Rust 等价）。
//!
//! 协议要点：
//! - 发送方（TLS server）先打开 `payloadTransferInfo.port` 监听并发出控制包，
//!   对端连入后由本机推文件；
//! - 接收方（TLS client）在收到带 payload 元数据的 packet 后回连对端端口；
//! - payload 通道同样校验对端证书 CN == deviceId；
//! - 30s 建连/握手超时、30s 无进展超时、接收完成后的 spool 由 settle 处置。

use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
use std::net::{SocketAddrV4, TcpListener, TcpStream};
use std::os::unix::io::FromRawFd;
use std::sync::atomic::{AtomicBool, AtomicI64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde_json::{json, Value};

use crate::state::Shared;
use crate::tls::{self, TlsSession};
use crate::types::{
    EventType, NetEvent, PAYLOAD_ACCEPT_TIMEOUT_MS, PAYLOAD_CHUNK, PAYLOAD_PORT_MIN,
    PAYLOAD_PROGRESS_INTERVAL_MS, PAYLOAD_RECEIVE_KEEP_MS, PAYLOAD_SPOOL_DIR_DEFAULT,
    PAYLOAD_STALL_TIMEOUT_MS, TCP_PORT_MAX,
};
use crate::{loge, logi, logw};

/// `payloadTransfer` 事件的错误码（契约 v0.2 / `DESIGN_FILESHARE_20261110.md` §5）。
/// ArkTS 已按此表消费（`PayloadController.ets` 的 `errorCode === 7` = 对端未取件）。
pub mod code {
    pub const OK: i32 = 0;
    /// 端口连接失败 / 30s 超时（含发送方监听无人连入）。
    pub const PORT_TIMEOUT: i32 = 1;
    /// 通道 TLS 握手/证书/角色失败。
    pub const TLS_FAILED: i32 = 2;
    /// 传输中断（对端提前关闭 / 读写失败 / 无进展）。
    pub const INTERRUPTED: i32 = 3;
    /// 本端文件读失败 / 权限不足。
    pub const READ_FAILED: i32 = 4;
    /// 落盘失败 / 空间不足。
    pub const DISK_FAILED: i32 = 5;
    /// 用户主动取消。
    pub const USER_CANCELLED: i32 = 6;
    /// 对端超时未取件（spool 自动回收）。
    pub const PEER_UNFETCHED: i32 = 7;
}

#[derive(Default)]
struct JobState {
    name: String,
    code: i32,
    message: String,
}

/// 接收模式（对应契约 `setAcceptMode`；CCR-1a 默认 spool）。
pub const ACCEPT_MODE_SPOOL: u8 = 0;
pub const ACCEPT_MODE_OFFER: u8 = 1;
/// offer 模式默认自动接受超时（契约 `setAutoAcceptSec` 默认 10s）。
pub const DEFAULT_AUTO_ACCEPT_SEC: u64 = 10;
/// `setAutoAcceptSec` 上限（防呆）。
pub const MAX_AUTO_ACCEPT_SEC: u64 = 3600;

/// 待决的收取要约（offer 模式）：收到带 payload 的控制包先派 kind 11（TransferOffer），
/// 由 `acceptTransfer(destPath)` / `rejectTransfer` 或超时决定。
#[derive(Clone)]
pub struct Offer {
    pub id: u64,
    pub device_id: String,
    pub host: String,
    pub port: u16,
    pub payload_size: i64,
    pub file_name: String,
    pub deadline: Instant,
}

pub struct PayloadJob {
    pub id: u64,
    pub device_id: String,
    pub file_name: String,
    pub send: bool,
    pub total: i64,
    pub done: AtomicI64,
    pub finished: AtomicBool,
    pub finished_at: Mutex<Option<Instant>>,
    state: Mutex<JobState>,
    pub spool_path: Mutex<String>,
    /// offer 模式 acceptTransfer 指定的落盘路径（收完自动 keep）。
    pickup_dest: Mutex<String>,
    shutdown: AtomicBool,
    socket: Mutex<Option<TcpStream>>,
    deadline: Mutex<Option<Instant>>,
    last_progress: Mutex<Instant>,
    last_progress_event: Mutex<Instant>,
}

impl PayloadJob {
    fn new(id: u64, device_id: String, file_name: String, send: bool, total: i64) -> Self {
        let now = Instant::now();
        Self {
            id,
            device_id,
            file_name,
            send,
            total,
            done: AtomicI64::new(0),
            finished: AtomicBool::new(false),
            finished_at: Mutex::new(None),
            state: Mutex::new(JobState::default()),
            spool_path: Mutex::new(String::new()),
            pickup_dest: Mutex::new(String::new()),
            shutdown: AtomicBool::new(false),
            socket: Mutex::new(None),
            deadline: Mutex::new(Some(now + Duration::from_millis(PAYLOAD_ACCEPT_TIMEOUT_MS))),
            last_progress: Mutex::new(now),
            // 首个分片必须发出一条 progress：否则传输较快时整段一个 progress 都不发
            // （基线 = 创建时刻，而 data 常在 <100ms 内跑完）⇒ UI 行永远停在 `0% · 0 / 总大小`。
            // 把节流基线放到「一个节流窗之前」，等价于「首片必发、其后 100ms 节流」。
            last_progress_event: Mutex::new(
                now.checked_sub(Duration::from_millis(PAYLOAD_PROGRESS_INTERVAL_MS))
                    .unwrap_or(now),
            ),
        }
    }

    fn take_pickup_dest(&self) -> String {
        self.pickup_dest
            .lock()
            .map(|mut d| std::mem::take(&mut *d))
            .unwrap_or_default()
    }

    fn set_socket(&self, stream: &TcpStream) {
        if let Ok(mut guard) = self.socket.lock() {
            *guard = stream.try_clone().ok();
        }
    }

    fn clear_deadline(&self) {
        if let Ok(mut guard) = self.deadline.lock() {
            *guard = None;
        }
    }

    fn note_progress(&self) -> bool {
        let now = Instant::now();
        if let Ok(mut last) = self.last_progress.lock() {
            *last = now;
        }
        let should_emit = self
            .last_progress_event
            .lock()
            .map(|mut last| {
                if now.duration_since(*last).as_millis() >= u128::from(PAYLOAD_PROGRESS_INTERVAL_MS)
                {
                    *last = now;
                    true
                } else {
                    false
                }
            })
            .unwrap_or(false);
        should_emit
    }

    fn emit(&self, shared: &Shared, state: &str, code: i32, message: &str) {
        let spool = self
            .spool_path
            .lock()
            .map(|p| p.clone())
            .unwrap_or_default();
        if let Ok(mut s) = self.state.lock() {
            s.name = state.to_owned();
            s.code = code;
            s.message = message.to_owned();
        }
        shared.emit_event(NetEvent {
            event_type: EventType::PayloadTransfer,
            device_id: self.device_id.clone(),
            payload_transfer_id: self.id,
            payload_direction_send: self.send,
            payload_state: state.to_owned(),
            payload_file_name: self.file_name.clone(),
            payload_file_path: spool,
            payload_size: self.total,
            payload_bytes_done: self.done.load(Ordering::Relaxed),
            error_code: code,
            error_message: message.to_owned(),
            ..Default::default()
        });
    }

    /// 终态收敛：幂等；失败/取消的接收任务会清理半成品 spool。
    fn finish(&self, shared: &Shared, state: &str, code: i32, message: &str) {
        if self.finished.swap(true, Ordering::SeqCst) {
            return;
        }
        self.shutdown.store(true, Ordering::SeqCst);
        if let Ok(mut at) = self.finished_at.lock() {
            *at = Some(Instant::now());
        }
        if let Ok(guard) = self.socket.lock() {
            if let Some(stream) = guard.as_ref() {
                let _ = stream.shutdown(std::net::Shutdown::Both);
            }
        }
        if !self.send && state != "finished" {
            if let Ok(mut spool) = self.spool_path.lock() {
                if !spool.is_empty() {
                    let _ = fs::remove_file(&*spool);
                    spool.clear();
                }
            }
        }
        self.emit(shared, state, code, message);
        if state == "finished" {
            logi!(
                "[KDC-PAYLOAD] id={} send={} state={} bytes={}",
                self.id,
                self.send,
                state,
                self.done.load(Ordering::Relaxed)
            );
        } else {
            logw!(
                "[KDC-PAYLOAD] id={} send={} state={} code={} msg={}",
                self.id,
                self.send,
                state,
                code,
                message
            );
        }
    }
}

fn valid_device_id(device_id: &str) -> bool {
    kdc_core::packet::is_valid_device_id(device_id)
}

fn bind_payload_listener() -> io::Result<(TcpListener, u16)> {
    for port in PAYLOAD_PORT_MIN..=TCP_PORT_MAX {
        // SAFETY: socket(2) 返回 fd；失败/后续失败路径都会 close。
        let fd = unsafe { libc::socket(libc::AF_INET, libc::SOCK_STREAM | libc::SOCK_CLOEXEC, 0) };
        if fd < 0 {
            continue;
        }
        let one: libc::c_int = 1;
        // SAFETY: one 是有效的 c_int。
        unsafe {
            libc::setsockopt(
                fd,
                libc::SOL_SOCKET,
                libc::SO_REUSEADDR,
                &one as *const _ as *const libc::c_void,
                std::mem::size_of::<libc::c_int>() as libc::socklen_t,
            );
        }
        let mut addr: libc::sockaddr_in = unsafe { std::mem::zeroed() };
        addr.sin_family = libc::AF_INET as libc::sa_family_t;
        addr.sin_port = port.to_be();
        addr.sin_addr.s_addr = libc::INADDR_ANY;
        // SAFETY: addr 是有效 sockaddr_in。
        let bound = unsafe {
            libc::bind(
                fd,
                &addr as *const _ as *const libc::sockaddr,
                std::mem::size_of::<libc::sockaddr_in>() as libc::socklen_t,
            )
        } == 0;
        let listening = bound && unsafe { libc::listen(fd, 1) } == 0;
        if listening {
            // SAFETY: fd 有效且所有权移交 TcpListener。
            let listener = unsafe { TcpListener::from_raw_fd(fd) };
            listener.set_nonblocking(true)?;
            return Ok((listener, port));
        }
        // SAFETY: fd 由本函数创建且未移交。
        unsafe { libc::close(fd) };
    }
    Err(io::Error::new(
        io::ErrorKind::AddrInUse,
        "no free payload port",
    ))
}

fn spool_dir(shared: &Shared) -> String {
    if shared.config.spool_dir.is_empty() {
        PAYLOAD_SPOOL_DIR_DEFAULT.to_owned()
    } else {
        shared.config.spool_dir.clone()
    }
}

fn body_file_name(body_json: &str) -> String {
    serde_json::from_str::<Value>(body_json)
        .ok()
        .and_then(|v| v.get("filename").and_then(Value::as_str).map(str::to_owned))
        .unwrap_or_default()
}

pub fn start_send(
    shared: &Arc<Shared>,
    device_id: &str,
    packet_type: &str,
    body_json: &str,
    file_path: &str,
) -> u64 {
    if !valid_device_id(device_id) {
        return 0;
    }
    let Ok(meta) = fs::metadata(file_path) else {
        return 0;
    };
    let total = meta.len() as i64;
    let file = match File::open(file_path) {
        Ok(f) => f,
        Err(_) => return 0,
    };

    let (listener, bound) = if total > 0 {
        match bind_payload_listener() {
            Ok(v) => (Some(v.0), v.1),
            Err(e) => {
                loge!("payload send: bind failed: {e}");
                return 0;
            }
        }
    } else {
        (None, 0)
    };

    let body: Value = serde_json::from_str(body_json).unwrap_or_else(|_| json!({}));
    let file_name = body_file_name(body_json);
    let mut root = json!({
        "id": 0,
        "type": packet_type,
        "body": body,
        "payloadSize": total,
    });
    if total > 0 {
        root["payloadTransferInfo"] = json!({ "port": bound });
    }
    let mut frame = serde_json::to_string(&root).unwrap_or_else(|_| "{}".to_owned());
    frame.push('\n');

    if !shared.send_to_device(device_id, &frame) {
        return 0;
    }

    let id = shared.alloc_job_id();
    let job = Arc::new(PayloadJob::new(
        id,
        device_id.to_owned(),
        file_name,
        true,
        total,
    ));
    if let Ok(mut jobs) = shared.jobs.lock() {
        jobs.insert(id, job.clone());
    }
    job.emit(shared, "started", 0, "");

    if total == 0 {
        job.finish(shared, "finished", 0, "");
        return id;
    }

    let shared2 = shared.clone();
    let job2 = job.clone();
    let listener = listener.expect("listener for non-empty payload");
    std::thread::Builder::new()
        .name(format!("kdc-payload-send-{id}"))
        .spawn(move || {
            let guard_shared = shared2.clone();
            let cleanup_shared = shared2.clone();
            let cleanup_job = job2.clone();
            crate::panic_guard::guard(
                guard_shared,
                "payload-send",
                move || {
                    cleanup_job.finish(
                        &cleanup_shared,
                        "failed",
                        code::INTERRUPTED,
                        "thread panicked",
                    )
                },
                move || send_thread(shared2, job2, listener, file),
            )
        })
        .ok();
    id
}

fn send_thread(shared: Arc<Shared>, job: Arc<PayloadJob>, listener: TcpListener, mut file: File) {
    let deadline = Instant::now() + Duration::from_millis(PAYLOAD_ACCEPT_TIMEOUT_MS);
    let mut stream = loop {
        if job.shutdown.load(Ordering::SeqCst) {
            job.finish(
                &shared,
                "cancelled",
                code::USER_CANCELLED,
                "cancelled by local user",
            );
            return;
        }
        match listener.accept() {
            Ok((stream, _)) => break stream,
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                if Instant::now() > deadline {
                    job.finish(
                        &shared,
                        "failed",
                        code::PORT_TIMEOUT,
                        "payload accept timeout",
                    );
                    return;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            Err(_e) => {
                job.finish(
                    &shared,
                    "failed",
                    code::PORT_TIMEOUT,
                    "payload accept failed",
                );
                return;
            }
        }
    };
    let _ = stream.set_read_timeout(Some(Duration::from_millis(200)));
    let _ = stream.set_write_timeout(Some(Duration::from_millis(2000)));
    job.set_socket(&stream);

    let mut session = match tls::server_connection(&shared.tls) {
        Ok(c) => TlsSession::Server(c),
        Err(e) => {
            job.finish(
                &shared,
                "failed",
                code::TLS_FAILED,
                &format!("payload tls init failed: {e}"),
            );
            return;
        }
    };
    if let Err(e) = tls_handshake(&mut session, &mut stream, Duration::from_secs(30)) {
        job.finish(
            &shared,
            "failed",
            code::TLS_FAILED,
            &format!("payload tls handshake failed: {e}"),
        );
        return;
    }
    job.clear_deadline();
    match session.peer_cn() {
        Some(cn) if cn == job.device_id => {}
        other => {
            job.finish(
                &shared,
                "failed",
                code::TLS_FAILED,
                &format!("payload peer cert mismatch (cn={other:?})"),
            );
            return;
        }
    }

    let mut buf = vec![0u8; PAYLOAD_CHUNK];
    loop {
        if job.shutdown.load(Ordering::SeqCst) {
            job.finish(
                &shared,
                "cancelled",
                code::USER_CANCELLED,
                "cancelled by local user",
            );
            return;
        }
        let n = match file.read(&mut buf) {
            Ok(0) => {
                if job.total >= 0 && job.done.load(Ordering::Relaxed) < job.total {
                    job.finish(
                        &shared,
                        "failed",
                        code::READ_FAILED,
                        "payload source shorter than payloadSize",
                    );
                } else {
                    let _ = tls_flush(&mut session, &mut stream);
                    job.finish(&shared, "finished", 0, "");
                }
                return;
            }
            Ok(n) => n,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(_e) => {
                job.finish(
                    &shared,
                    "failed",
                    code::READ_FAILED,
                    "payload source read failed",
                );
                return;
            }
        };
        if let Err(_e) = tls_write_all(&mut session, &mut stream, &buf[..n]) {
            job.finish(
                &shared,
                "failed",
                code::INTERRUPTED,
                "payload tls write failed",
            );
            return;
        }
        job.done.fetch_add(n as i64, Ordering::Relaxed);
        if job.note_progress() {
            job.emit(&shared, "progress", 0, "");
        }
    }
}

pub fn start_receive(
    shared: &Arc<Shared>,
    device_id: &str,
    host: &str,
    port: u16,
    payload_size: i64,
    body_json: &str,
) -> u64 {
    start_receive_impl(
        shared,
        ReceiveSpec {
            preset_id: 0,
            device_id,
            host,
            port,
            payload_size,
            file_name: body_file_name(body_json),
            pickup_dest: "",
        },
    )
}

/// 接收任务的启动参数：`preset_id != 0` 复用 offer 已分配的 transferId（事件前后一致）；
/// `pickup_dest` 非空 ⇒ 收完自动落到该路径（offer 模式 `acceptTransfer(tid, dest)`）。
struct ReceiveSpec<'a> {
    preset_id: u64,
    device_id: &'a str,
    host: &'a str,
    port: u16,
    payload_size: i64,
    file_name: String,
    pickup_dest: &'a str,
}

fn start_receive_impl(shared: &Arc<Shared>, spec: ReceiveSpec<'_>) -> u64 {
    let ReceiveSpec {
        preset_id,
        device_id,
        host,
        port,
        payload_size,
        file_name,
        pickup_dest,
    } = spec;
    if !valid_device_id(device_id) {
        return 0;
    }
    let Ok(addr) = format!("{host}:{port}").parse::<SocketAddrV4>() else {
        return 0;
    };
    let dir = spool_dir(shared);
    if fs::create_dir_all(&dir).is_err() {
        return 0;
    }
    let id = if preset_id != 0 {
        preset_id
    } else {
        shared.alloc_job_id()
    };
    let spool = format!("{dir}/payload_{id}.bin");
    let file = match OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .open(&spool)
    {
        Ok(f) => f,
        Err(e) => {
            loge!("payload receive: spool open failed: {e}");
            return 0;
        }
    };
    let job = Arc::new(PayloadJob::new(
        id,
        device_id.to_owned(),
        file_name,
        false,
        payload_size,
    ));
    if let Ok(mut p) = job.spool_path.lock() {
        *p = spool;
    }
    if let Ok(mut d) = job.pickup_dest.lock() {
        *d = pickup_dest.to_owned();
    }
    if let Ok(mut jobs) = shared.jobs.lock() {
        jobs.insert(id, job.clone());
    }
    job.emit(shared, "started", 0, "");

    let shared2 = shared.clone();
    let job2 = job.clone();
    std::thread::Builder::new()
        .name(format!("kdc-payload-recv-{id}"))
        .spawn(move || {
            let guard_shared = shared2.clone();
            let cleanup_shared = shared2.clone();
            let cleanup_job = job2.clone();
            crate::panic_guard::guard(
                guard_shared,
                "payload-receive",
                move || {
                    cleanup_job.finish(
                        &cleanup_shared,
                        "failed",
                        code::INTERRUPTED,
                        "thread panicked",
                    )
                },
                move || receive_thread(shared2, job2, addr, file),
            )
        })
        .ok();
    id
}

/// 收到带 payload 的控制包时的入口：spool 模式直接收，offer 模式先派 kind 11 待决。
pub fn offer_incoming(
    shared: &Arc<Shared>,
    device_id: &str,
    host: &str,
    port: u16,
    payload_size: i64,
    body_json: &str,
) -> u64 {
    if shared.accept_mode.load(Ordering::Relaxed) != ACCEPT_MODE_OFFER {
        return start_receive(shared, device_id, host, port, payload_size, body_json);
    }
    if !valid_device_id(device_id) || format!("{host}:{port}").parse::<SocketAddrV4>().is_err() {
        return 0;
    }
    if fs::create_dir_all(spool_dir(shared)).is_err() {
        return 0;
    }
    let id = shared.alloc_job_id();
    let sec = shared.auto_accept_sec.load(Ordering::Relaxed).max(1);
    let offer = Offer {
        id,
        device_id: device_id.to_owned(),
        host: host.to_owned(),
        port,
        payload_size,
        file_name: body_file_name(body_json),
        deadline: Instant::now() + Duration::from_secs(sec),
    };
    if let Ok(mut offers) = shared.offers.lock() {
        offers.insert(id, offer.clone());
    }
    emit_offer_state(shared, &offer, "offer", code::OK, "");
    id
}

fn emit_offer_state(shared: &Shared, offer: &Offer, state: &str, error_code: i32, message: &str) {
    shared.emit_event(NetEvent {
        event_type: EventType::PayloadTransfer,
        device_id: offer.device_id.clone(),
        payload_transfer_id: offer.id,
        payload_direction_send: false,
        payload_state: state.to_owned(),
        payload_file_name: offer.file_name.clone(),
        payload_size: offer.payload_size,
        payload_transfer_port: offer.port,
        error_code,
        error_message: message.to_owned(),
        ..Default::default()
    });
}

/// 接受待决要约（= `acceptTransfer(transferId, destPath)`）；`dest_path` 非空则收完自动落盘。
pub fn accept_offer(shared: &Arc<Shared>, id: u64, dest_path: &str) -> bool {
    if !dest_path.is_empty() && dest_path.contains("..") {
        // 与 spool 模式 `settle` 一致：非法路径只返回 false，**不消耗要约**
        // （调用方可换路径重试；未决要约到时仍按 setAutoAcceptSec 自动接受）。
        loge!("payload offer accept: invalid destPath '{dest_path}' (id={id})");
        return false;
    }
    let Some(offer) = shared.offers.lock().ok().and_then(|mut o| o.remove(&id)) else {
        return false;
    };
    let started = start_receive_impl(
        shared,
        ReceiveSpec {
            preset_id: id,
            device_id: &offer.device_id,
            host: &offer.host,
            port: offer.port,
            payload_size: offer.payload_size,
            file_name: offer.file_name.clone(),
            pickup_dest: dest_path,
        },
    );
    if started == 0 {
        emit_offer_state(
            shared,
            &offer,
            "failed",
            code::INTERRUPTED,
            "transfer offer start failed",
        );
        return false;
    }
    true
}

/// 拒绝待决要约（= `rejectTransfer`）：派 TransferDone(cancelled)，不留文件。
pub fn reject_offer(shared: &Shared, id: u64) -> bool {
    let Some(offer) = shared.offers.lock().ok().and_then(|mut o| o.remove(&id)) else {
        return false;
    };
    emit_offer_state(
        shared,
        &offer,
        "cancelled",
        code::USER_CANCELLED,
        "rejected by local user",
    );
    true
}

/// 接收完成：若带 pickup_dest（offer 模式 acceptTransfer 指定）则先把 spool 落到目标路径，
/// 让 finished 事件直接带最终路径；随后移除任务（不再走 spool 超时回收）。
fn finish_receive(shared: &Shared, job: &Arc<PayloadJob>) {
    let dest = job.take_pickup_dest();
    let spool = job.spool_path.lock().map(|p| p.clone()).unwrap_or_default();
    if !dest.is_empty() && !spool.is_empty() {
        let ok = match fs::rename(&spool, &dest) {
            Ok(()) => true,
            Err(_) => copy_then_remove(&spool, &dest),
        };
        if !ok {
            loge!("payload auto-keep failed (id={}, dest={dest})", job.id);
            job.finish(
                shared,
                "failed",
                code::DISK_FAILED,
                "auto-keep to destPath failed",
            );
            return;
        }
        if let Ok(mut p) = job.spool_path.lock() {
            *p = dest;
        }
        if let Ok(mut jobs) = shared.jobs.lock() {
            jobs.remove(&job.id);
        }
    }
    job.finish(shared, "finished", 0, "");
}

fn receive_thread(shared: Arc<Shared>, job: Arc<PayloadJob>, addr: SocketAddrV4, mut file: File) {
    let mut stream = match TcpStream::connect_timeout(
        &std::net::SocketAddr::V4(addr),
        Duration::from_millis(PAYLOAD_ACCEPT_TIMEOUT_MS),
    ) {
        Ok(s) => s,
        Err(_e) => {
            job.finish(
                &shared,
                "failed",
                code::PORT_TIMEOUT,
                "payload connect failed",
            );
            return;
        }
    };
    let _ = stream.set_read_timeout(Some(Duration::from_millis(200)));
    let _ = stream.set_write_timeout(Some(Duration::from_millis(2000)));
    job.set_socket(&stream);

    let mut session = match tls::client_connection(&shared.tls, &addr.ip().to_string()) {
        Ok(c) => TlsSession::Client(c),
        Err(e) => {
            job.finish(
                &shared,
                "failed",
                code::TLS_FAILED,
                &format!("payload tls init failed: {e}"),
            );
            return;
        }
    };
    if let Err(e) = tls_handshake(&mut session, &mut stream, Duration::from_secs(30)) {
        job.finish(
            &shared,
            "failed",
            code::TLS_FAILED,
            &format!("payload tls handshake failed: {e}"),
        );
        return;
    }
    job.clear_deadline();
    match session.peer_cn() {
        Some(cn) if cn == job.device_id => {}
        other => {
            job.finish(
                &shared,
                "failed",
                code::TLS_FAILED,
                &format!("payload peer cert mismatch (cn={other:?})"),
            );
            return;
        }
    }

    let mut buf = vec![0u8; PAYLOAD_CHUNK];
    let mut eof = false;
    while job.total < 0 || job.done.load(Ordering::Relaxed) < job.total {
        if job.shutdown.load(Ordering::SeqCst) {
            job.finish(
                &shared,
                "cancelled",
                code::USER_CANCELLED,
                "cancelled by local user",
            );
            return;
        }
        match session.read_tls(&mut stream) {
            Ok(0) => {
                eof = true;
            }
            Ok(_) => {
                if let Err(e) = session.process_new_packets() {
                    job.finish(
                        &shared,
                        "failed",
                        code::INTERRUPTED,
                        &format!("payload tls read failed: {e}"),
                    );
                    return;
                }
            }
            Err(e)
                if e.kind() == io::ErrorKind::WouldBlock || e.kind() == io::ErrorKind::TimedOut => {
            }
            Err(_e) => {
                job.finish(
                    &shared,
                    "failed",
                    code::INTERRUPTED,
                    "payload tls read failed",
                );
                return;
            }
        }
        loop {
            match session.reader_read(&mut buf) {
                Ok(0) => {
                    eof = true;
                    break;
                }
                Ok(n) => {
                    if let Err(_e) = file.write_all(&buf[..n]) {
                        job.finish(
                            &shared,
                            "failed",
                            code::DISK_FAILED,
                            "payload spool write failed",
                        );
                        return;
                    }
                    let done = job.done.fetch_add(n as i64, Ordering::Relaxed) + n as i64;
                    if job.note_progress() {
                        job.emit(&shared, "progress", 0, "");
                    }
                    if job.total >= 0 && done >= job.total {
                        break;
                    }
                }
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => break,
                Err(_e) => {
                    job.finish(
                        &shared,
                        "failed",
                        code::INTERRUPTED,
                        "payload tls read failed",
                    );
                    return;
                }
            }
        }
        if job.total >= 0 && job.done.load(Ordering::Relaxed) >= job.total {
            finish_receive(&shared, &job);
            return;
        }
        if eof {
            if job.total < 0 {
                finish_receive(&shared, &job);
            } else {
                job.finish(
                    &shared,
                    "failed",
                    code::INTERRUPTED,
                    "payload peer closed early",
                );
            }
            return;
        }
    }
    finish_receive(&shared, &job);
}

fn tls_handshake(
    session: &mut TlsSession,
    stream: &mut TcpStream,
    timeout: Duration,
) -> io::Result<()> {
    let deadline = Instant::now() + timeout;
    while session.is_handshaking() {
        if Instant::now() > deadline {
            return Err(io::Error::new(io::ErrorKind::TimedOut, "handshake timeout"));
        }
        match session.read_tls(stream) {
            Ok(0) => return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "eof")),
            Ok(_) => session
                .process_new_packets()
                .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?,
            Err(e)
                if e.kind() == io::ErrorKind::WouldBlock || e.kind() == io::ErrorKind::TimedOut => {
            }
            Err(e) => return Err(e),
        }
        tls_flush(session, stream)?;
    }
    tls_flush(session, stream)
}

fn tls_flush(session: &mut TlsSession, stream: &mut TcpStream) -> io::Result<()> {
    loop {
        match session.write_tls(stream) {
            Ok(0) => return Ok(()),
            Ok(_) => {}
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => return Ok(()),
            Err(e) => return Err(e),
        }
    }
}

fn tls_write_all(
    session: &mut TlsSession,
    stream: &mut TcpStream,
    mut data: &[u8],
) -> io::Result<()> {
    while !data.is_empty() {
        match session.writer_write(data) {
            Ok(0) => {
                tls_flush(session, stream)?;
                std::thread::sleep(Duration::from_millis(2));
            }
            Ok(n) => {
                data = &data[n..];
                tls_flush(session, stream)?;
            }
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                tls_flush(session, stream)?;
                std::thread::sleep(Duration::from_millis(2));
            }
            Err(e) => return Err(e),
        }
    }
    tls_flush(session, stream)
}

pub fn settle(shared: &Arc<Shared>, id: u64, dest_path: &str, keep: bool) -> bool {
    // offer 未决：keep = 接受（destPath 落盘），否则拒绝。
    if shared
        .offers
        .lock()
        .map(|o| o.contains_key(&id))
        .unwrap_or(false)
    {
        return if keep {
            accept_offer(shared, id, dest_path)
        } else {
            reject_offer(shared, id)
        };
    }
    let job = shared
        .jobs
        .lock()
        .ok()
        .and_then(|jobs| jobs.get(&id).cloned());
    let Some(job) = job else {
        return false;
    };
    if !job.finished.load(Ordering::SeqCst) || job.send {
        return false;
    }
    if keep && (dest_path.is_empty() || dest_path.contains("..")) {
        loge!("payload settle: invalid destPath '{dest_path}' (id={id})");
        return false;
    }
    let spool = job.spool_path.lock().map(|p| p.clone()).unwrap_or_default();
    if spool.is_empty() {
        return false;
    }

    let ok = if !keep {
        fs::remove_file(&spool).is_ok()
    } else {
        match fs::rename(&spool, dest_path) {
            Ok(()) => true,
            Err(_) => copy_then_remove(&spool, dest_path),
        }
    };
    if ok {
        if let Ok(mut jobs) = shared.jobs.lock() {
            jobs.remove(&id);
        }
    }
    ok
}

fn copy_then_remove(src: &str, dst: &str) -> bool {
    let ok = fs::copy(src, dst).is_ok();
    if ok {
        let _ = fs::remove_file(src);
    } else {
        let _ = fs::remove_file(dst);
    }
    ok
}

pub fn cancel(shared: &Shared, id: u64) {
    if shared
        .offers
        .lock()
        .map(|o| o.contains_key(&id))
        .unwrap_or(false)
    {
        reject_offer(shared, id);
        return;
    }
    let job = shared
        .jobs
        .lock()
        .ok()
        .and_then(|jobs| jobs.get(&id).cloned());
    if let Some(job) = job {
        if !job.finished.load(Ordering::SeqCst) {
            job.finish(
                shared,
                "cancelled",
                code::USER_CANCELLED,
                "cancelled by local user",
            );
        }
    }
}

pub fn on_device_down(shared: &Shared, device_id: &str) {
    let dropped: Vec<Offer> = shared
        .offers
        .lock()
        .map(|mut offers| {
            let ids: Vec<u64> = offers
                .values()
                .filter(|o| o.device_id == device_id)
                .map(|o| o.id)
                .collect();
            ids.into_iter()
                .filter_map(|id| offers.remove(&id))
                .collect()
        })
        .unwrap_or_default();
    for offer in dropped {
        emit_offer_state(
            shared,
            &offer,
            "cancelled",
            code::INTERRUPTED,
            "control connection closed",
        );
    }
    let jobs: Vec<Arc<PayloadJob>> = shared
        .jobs
        .lock()
        .map(|jobs| jobs.values().cloned().collect())
        .unwrap_or_default();
    for job in jobs {
        if !job.finished.load(Ordering::SeqCst) && job.device_id == device_id {
            job.finish(
                shared,
                "failed",
                code::INTERRUPTED,
                "control connection closed",
            );
        }
    }
}

pub fn tick(shared: &Arc<Shared>, now: Instant) {
    // offer 超时 ⇒ 自动接受（契约 `setAutoAcceptSec`，默认 10s）。
    let expired_offers: Vec<Offer> = shared
        .offers
        .lock()
        .map(|offers| {
            offers
                .values()
                .filter(|o| now > o.deadline)
                .cloned()
                .collect()
        })
        .unwrap_or_default();
    for offer in expired_offers {
        if accept_offer(shared, offer.id, "") {
            logi!(
                "[KDC-PAYLOAD] offer auto-accepted id={} (timeout)",
                offer.id
            );
        }
    }
    let jobs: Vec<Arc<PayloadJob>> = shared
        .jobs
        .lock()
        .map(|jobs| jobs.values().cloned().collect())
        .unwrap_or_default();
    let mut reap = Vec::new();
    for job in jobs {
        if job.finished.load(Ordering::SeqCst) {
            let finished_at = job.finished_at.lock().ok().and_then(|at| *at);
            if let Some(at) = finished_at {
                let age = now.duration_since(at).as_millis();
                // 只有「收完但未处置」的接收任务要保留 spool 等取件；发送任务与失败/取消的接收任务
                // 已发过终态（spool 已清），短延迟后静默回收——否则 24h 后补发的 code 7 会把
                // ArkTS 行的失败原因（如 code 5 落盘失败）改写成「未取件」。
                let awaiting_pickup = !job.send
                    && job
                        .state
                        .lock()
                        .map(|s| s.name == "finished")
                        .unwrap_or(false);
                if !awaiting_pickup {
                    if age >= u128::from(crate::types::PAYLOAD_JOB_REAP_MS) {
                        reap.push(job.id);
                    }
                } else if age >= u128::from(PAYLOAD_RECEIVE_KEEP_MS) {
                    // 契约 v0.2 code 7：对端超时未取件（spool 自动回收）。
                    // 任务已 finished，不能再走 finish()（幂等早返回），此处直接补一条 failed 事件，
                    // ArkTS 据此把条目显示为「未取件」。
                    job.emit(
                        shared,
                        "failed",
                        code::PEER_UNFETCHED,
                        "payload spool expired (peer did not fetch)",
                    );
                    if let Ok(spool) = job.spool_path.lock() {
                        if !spool.is_empty() {
                            let _ = fs::remove_file(&*spool);
                        }
                    }
                    reap.push(job.id);
                }
            }
            continue;
        }
        let expired = job
            .deadline
            .lock()
            .ok()
            .and_then(|d| *d)
            .is_some_and(|d| now > d);
        if expired {
            // deadline 覆盖「accept 等待」与「TLS 握手」两段；统一报 1（端口超时），
            // 具体阶段留在 errorMessage。
            job.finish(
                shared,
                "failed",
                code::PORT_TIMEOUT,
                "payload handshake/accept timeout",
            );
            continue;
        }
        let stalled = job
            .last_progress
            .lock()
            .map(|last| {
                now.duration_since(*last).as_millis() >= u128::from(PAYLOAD_STALL_TIMEOUT_MS)
            })
            .unwrap_or(false);
        if stalled {
            job.finish(
                shared,
                "failed",
                code::INTERRUPTED,
                "payload stalled (no progress)",
            );
        }
    }
    if !reap.is_empty() {
        if let Ok(mut jobs) = shared.jobs.lock() {
            for id in reap {
                jobs.remove(&id);
            }
        }
    }
}

pub fn job_count(shared: &Arc<Shared>) -> usize {
    shared.jobs.lock().map(|jobs| jobs.len()).unwrap_or(0)
}

/// 保持模块被链接（测试/诊断入口）。
pub fn file_name_of(body_json: &str) -> String {
    body_file_name(body_json)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::types::PAYLOAD_JOB_REAP_MS;

    #[test]
    fn first_progress_event_is_emitted_immediately() {
        // 小文件（如 75B png）通常**只有一个分片**：若首片恰落在 100ms 节流窗内就一个 progress 都不发，
        // UI 行会一直停在 `0% · 0 / 总大小`（MSG229 §2 真机现象）。
        // 约定：首个分片必发、其后按 PAYLOAD_PROGRESS_INTERVAL_MS 节流。
        let job = PayloadJob::new(1, "d".repeat(32), "a.png".to_owned(), false, 75);
        assert!(job.note_progress(), "首个分片必须立即出 progress");
        assert!(!job.note_progress(), "紧随其后的分片应被节流拦住");
    }

    #[test]
    fn filename_extraction() {
        assert_eq!(body_file_name(r#"{"filename":"a.jpg","size":1}"#), "a.jpg");
        assert_eq!(body_file_name("{}"), "");
    }

    #[test]
    fn payload_listener_binds_range() {
        let (listener, port) = bind_payload_listener().unwrap();
        assert!((PAYLOAD_PORT_MIN..=TCP_PORT_MAX).contains(&port));
        drop(listener);
    }

    fn test_shared(tag: &str) -> Arc<Shared> {
        const ID: &str = "0123456789abcdef0123456789abcdef";
        let dir = std::env::temp_dir().join(format!("kdc-payload-{}-{tag}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let _ = fs::create_dir_all(&dir);
        let pair = crate::cert_gen::generate_self_signed_ec(ID, 10).expect("cert");
        let tls = tls::build_context(&pair.cert_pem, &pair.key_pem).expect("tls ctx");
        let config = crate::types::NetConfig {
            device_id: ID.to_owned(),
            device_name: "payload-test".to_owned(),
            device_type: "phone".to_owned(),
            spool_dir: dir.to_string_lossy().to_string(),
            ..Default::default()
        };
        Shared::new(config, tls, 0)
    }

    fn insert_job(shared: &Shared, job: &Arc<PayloadJob>) {
        shared.jobs.lock().unwrap().insert(job.id, job.clone());
    }

    fn job_state(job: &PayloadJob) -> (String, i32) {
        let s = job.state.lock().unwrap();
        (s.name.clone(), s.code)
    }

    #[test]
    fn failed_receive_is_reaped_without_peer_unfetched_rewrite() {
        // 落盘失败（code 5）的接收任务不得在 24h 后被补发 code 7 改写成「未取件」。
        let shared = test_shared("reap-failed");
        let job = Arc::new(PayloadJob::new(
            41,
            "d".repeat(32),
            "x.bin".to_owned(),
            false,
            1,
        ));
        insert_job(&shared, &job);
        job.finish(&shared, "failed", code::DISK_FAILED, "disk");

        let at = job.finished_at.lock().unwrap().expect("finished_at");
        tick(
            &shared,
            at + Duration::from_millis(PAYLOAD_RECEIVE_KEEP_MS + 1),
        );
        assert!(
            !shared.jobs.lock().unwrap().contains_key(&41),
            "失败任务应被回收"
        );
        assert_eq!(job_state(&job), ("failed".to_owned(), code::DISK_FAILED));
    }

    #[test]
    fn failed_receive_is_reaped_after_short_delay() {
        let shared = test_shared("reap-short");
        let job = Arc::new(PayloadJob::new(
            42,
            "d".repeat(32),
            "x.bin".to_owned(),
            false,
            1,
        ));
        insert_job(&shared, &job);
        job.finish(&shared, "cancelled", code::USER_CANCELLED, "user");

        let at = job.finished_at.lock().unwrap().expect("finished_at");
        tick(&shared, at + Duration::from_millis(PAYLOAD_JOB_REAP_MS + 1));
        assert!(
            !shared.jobs.lock().unwrap().contains_key(&42),
            "取消的接收任务不应占用 jobs 表 24h"
        );
    }

    #[test]
    fn finished_receive_waits_for_pickup_then_expires_with_code_7() {
        let shared = test_shared("reap-pickup");
        let spool =
            std::env::temp_dir().join(format!("kdc-payload-{}-pickup.bin", std::process::id()));
        fs::write(&spool, b"x").unwrap();
        let job = Arc::new(PayloadJob::new(
            43,
            "d".repeat(32),
            "x.bin".to_owned(),
            false,
            1,
        ));
        *job.spool_path.lock().unwrap() = spool.to_string_lossy().to_string();
        insert_job(&shared, &job);
        job.finish(&shared, "finished", 0, "");

        let at = job.finished_at.lock().unwrap().expect("finished_at");
        tick(&shared, at + Duration::from_millis(PAYLOAD_JOB_REAP_MS + 1));
        assert!(
            shared.jobs.lock().unwrap().contains_key(&43),
            "待取件任务应保留"
        );
        assert!(spool.exists());

        tick(
            &shared,
            at + Duration::from_millis(PAYLOAD_RECEIVE_KEEP_MS + 1),
        );
        assert!(!shared.jobs.lock().unwrap().contains_key(&43));
        assert!(!spool.exists(), "超时未取件应清 spool");
        assert_eq!(job_state(&job), ("failed".to_owned(), code::PEER_UNFETCHED));
    }

    #[test]
    fn settle_reject_removes_finished_spool_and_is_not_retryable() {
        // spool 模式 rejectTransfer(= discardPayload)：删 spool 并移除任务；重复调用 false。
        let shared = test_shared("settle-reject");
        let spool =
            std::env::temp_dir().join(format!("kdc-payload-{}-reject.bin", std::process::id()));
        fs::write(&spool, b"y").unwrap();
        let job = Arc::new(PayloadJob::new(
            61,
            "d".repeat(32),
            "r.bin".to_owned(),
            false,
            1,
        ));
        *job.spool_path.lock().unwrap() = spool.to_string_lossy().to_string();
        insert_job(&shared, &job);
        job.finish(&shared, "finished", 0, "");

        assert!(settle(&shared, 61, "", false), "reject 应成功");
        assert!(!spool.exists(), "reject 必须清 spool");
        assert!(!shared.jobs.lock().unwrap().contains_key(&61));
        assert!(!settle(&shared, 61, "", false), "重复 reject 应返回 false");
    }

    #[test]
    fn settle_accept_unwritable_dest_fails_and_keeps_spool_for_retry() {
        // 不可写目标路径：settle 返回 false，spool 与任务保留，换路径可重试。
        let shared = test_shared("settle-unwritable");
        let spool =
            std::env::temp_dir().join(format!("kdc-payload-{}-unwritable.bin", std::process::id()));
        fs::write(&spool, b"z").unwrap();
        let job = Arc::new(PayloadJob::new(
            62,
            "d".repeat(32),
            "u.bin".to_owned(),
            false,
            1,
        ));
        *job.spool_path.lock().unwrap() = spool.to_string_lossy().to_string();
        insert_job(&shared, &job);
        job.finish(&shared, "finished", 0, "");

        let bad = spool.parent().unwrap().join("no-such-dir").join("x.bin");
        assert!(
            !settle(&shared, 62, &bad.to_string_lossy(), true),
            "不可写目标应返回 false"
        );
        assert!(spool.exists(), "失败后 spool 必须保留（可换路径重试）");
        assert!(
            shared.jobs.lock().unwrap().contains_key(&62),
            "失败不得移除任务"
        );

        let good =
            std::env::temp_dir().join(format!("kdc-payload-{}-retry.bin", std::process::id()));
        let _ = fs::remove_file(&good);
        assert!(
            settle(&shared, 62, &good.to_string_lossy(), true),
            "换可写路径应成功"
        );
        assert_eq!(fs::read(&good).unwrap(), b"z");
        assert!(!spool.exists());
        let _ = fs::remove_file(&good);
    }

    #[test]
    fn cancel_pending_offer_equals_reject() {
        // 契约 Index.d.ts：cancelPayload 对未决 offer 等价 rejectTransfer（cancelled + code 6，要约消失）。
        static SINK_LOCK: Mutex<()> = Mutex::new(());
        let _guard = SINK_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let seen: Arc<Mutex<Vec<(i32, String)>>> = Arc::new(Mutex::new(Vec::new()));
        let sink = seen.clone();
        crate::events::set_kind_callback(Some(Arc::new(move |kind: i32, json: String| {
            if let Ok(mut g) = sink.lock() {
                g.push((kind, json));
            }
        })));

        let shared = test_shared("cancel-offer");
        pending_offer(&shared, 71);
        cancel(&shared, 71);
        crate::events::set_kind_callback(None);

        assert!(
            !shared.offers.lock().unwrap().contains_key(&71),
            "cancel 未决 offer 应移除要约"
        );
        let hit = seen.lock().unwrap().iter().any(|(kind, json)| {
            *kind == 13
                && json.contains("\"payloadTransferId\":71")
                && json.contains("\"payloadState\":\"cancelled\"")
                && json.contains("\"errorCode\":6")
        });
        assert!(
            hit,
            "cancel 未决 offer 必须与 reject 同语义（cancelled + code 6）"
        );
        cancel(&shared, 71); // 重复取消 / 未知 id 应为无害 no-op
    }

    #[test]
    fn device_down_cancels_only_that_devices_offers_and_jobs() {
        // 断链清理：该设备的未决 offer 与未完成任务必须失败（code 3 INTERRUPTED），其他设备不受影响。
        let shared = test_shared("device-down");
        let d1 = "d".repeat(32);
        let d2 = "e".repeat(32);
        pending_offer(&shared, 81); // device_id = d1

        let j1 = Arc::new(PayloadJob::new(
            82,
            d1.clone(),
            "a.bin".to_owned(),
            false,
            1,
        ));
        let j2 = Arc::new(PayloadJob::new(
            83,
            d2.clone(),
            "b.bin".to_owned(),
            false,
            1,
        ));
        insert_job(&shared, &j1);
        insert_job(&shared, &j2);

        on_device_down(&shared, &d1);

        assert!(
            !shared.offers.lock().unwrap().contains_key(&81),
            "该设备的待决 offer 应被清理"
        );
        assert_eq!(
            job_state(&j1),
            ("failed".to_owned(), code::INTERRUPTED),
            "该设备未完成的任务应失败为 code 3"
        );
        assert!(j1.finished.load(Ordering::SeqCst), "finish 必须置位");
        assert!(
            !j2.finished.load(Ordering::SeqCst) && shared.jobs.lock().unwrap().contains_key(&83),
            "其他设备的任务不得被误伤"
        );
    }

    fn pending_offer(shared: &Shared, id: u64) {
        let offer = Offer {
            id,
            device_id: "d".repeat(32),
            host: "127.0.0.1".to_owned(),
            port: 1739,
            payload_size: 1,
            file_name: "o.bin".to_owned(),
            deadline: Instant::now() + Duration::from_secs(60),
        };
        shared.offers.lock().unwrap().insert(id, offer);
    }

    #[test]
    fn invalid_dest_keeps_offer_pending() {
        let shared = test_shared("offer-dest");
        pending_offer(&shared, 51);
        assert!(
            !settle(&shared, 51, "/tmp/../etc/x", true),
            "含 .. 的路径应拒绝"
        );
        assert!(
            shared.offers.lock().unwrap().contains_key(&51),
            "非法路径不得消耗要约（可换路径重试）"
        );
        assert!(settle(&shared, 51, "", false), "仍可拒绝");
        assert!(!shared.offers.lock().unwrap().contains_key(&51));
        assert!(!settle(&shared, 51, "", false), "重复拒绝应返回 false");
    }
}
