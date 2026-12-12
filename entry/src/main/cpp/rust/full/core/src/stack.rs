// SPDX-FileCopyrightText: 2026 KDE Connect HarmonyOS contributors
// SPDX-License-Identifier: GPL-2.0-or-later
//! 网络栈生命周期与三个后台线程：TCP listener / UDP discovery / timer。
//!
//! 与旧 C++ 栈的对应关系：
//! - `NetStack::start/stop` → [`Stack::start`] / [`Stack::stop`]；
//! - epoll 事件循环 → 每连接线程 + 定时线程（无共享 I/O 状态，锁只保护内存表）；
//! - 事件出口 → [`Shared::emit_event`] → NAPI TSFN。

use std::io;
use std::net::{TcpListener, UdpSocket};
use std::os::unix::io::FromRawFd;
use std::sync::atomic::Ordering;
use std::sync::{Arc, LazyLock, Mutex};
use std::time::{Duration, Instant};

use crate::connection;
use crate::discovery;
use crate::events::emit_connect_error;
use crate::net_util::{find_listening_tcp_port, is_private_ipv4};
use crate::payload;
use crate::state::Shared;
use crate::types::{
    EventType, NetConfig, NetEvent, DISCOVERY_BROADCAST_FAST_COUNT, DISCOVERY_BROADCAST_FAST_MS,
    DISCOVERY_BROADCAST_WHILE_LINKED, DISCOVERY_LONG_INTERVAL_MS, DISCOVERY_TIMEOUT_MS,
    LISTEN_BACKLOG, LOOP_TICK_MS, MAX_UNPAIRED_CONNECTIONS, TCP_PORT_MAX, TCP_PORT_MIN, UDP_PORT,
};
use crate::{loge, logi, logw};

pub struct Stack {
    pub shared: Arc<Shared>,
    threads: Mutex<Vec<std::thread::JoinHandle<()>>>,
}

impl Stack {
    pub fn start(config: NetConfig) -> Result<Arc<Self>, String> {
        Self::start_with(config, std::collections::HashMap::new(), None)
    }

    pub fn start_with(
        config: NetConfig,
        trusted: std::collections::HashMap<String, String>,
        caps: Option<(Vec<String>, Vec<String>)>,
    ) -> Result<Arc<Self>, String> {
        if config.device_id.is_empty() {
            return Err("deviceId is empty".to_owned());
        }
        let tls = crate::tls::build_context(&config.cert_pem, &config.key_pem)?;
        let listener =
            bind_listener(config.tcp_port).map_err(|e| format!("tcp listen failed: {e}"))?;
        let bound_port = listener
            .local_addr()
            .map_err(|e| format!("tcp local_addr: {e}"))?
            .port();
        let udp_port = if config.udp_port == 0 {
            UDP_PORT
        } else {
            config.udp_port
        };
        let udp = discovery::bind_udp(udp_port).map_err(|e| format!("udp init failed: {e}"))?;
        let shared = Shared::new(config, tls, bound_port);
        if let Ok(clone) = udp.try_clone() {
            shared.set_udp_socket(clone);
        }
        // 在启动任何线程之前应用启动前回灌的信任/能力，避免开屏期竞态。
        for (device_id, pem) in trusted {
            shared.set_trusted(&device_id, &pem);
        }
        if let Some((incoming, outgoing)) = caps {
            if let Ok(mut c) = shared.caps_in.lock() {
                *c = incoming;
            }
            if let Ok(mut c) = shared.caps_out.lock() {
                *c = outgoing;
            }
        }
        let stack = Arc::new(Self {
            shared: shared.clone(),
            threads: Mutex::new(Vec::new()),
        });

        // 首次广播（start() 成功即宣告在线）。
        let _ = discovery::broadcast(&udp, udp_port, &shared.identity_frame());

        spawn_thread(&stack, format!("kdc-listener-{bound_port}"), {
            let shared = shared.clone();
            move || listener_loop(shared, listener)
        });
        spawn_thread(&stack, "kdc-discovery".to_owned(), {
            let shared = shared.clone();
            let udp = udp.try_clone().ok();
            move || {
                if let Some(udp) = udp {
                    discovery_loop(shared, udp);
                }
            }
        });
        spawn_thread(&stack, "kdc-timer".to_owned(), {
            let shared = shared.clone();
            move || timer_loop(shared, udp, udp_port)
        });

        // MSG196 §2：start 后打印「已应用 pin 数」，便于设备侧确认 TrustStore 回灌生效。
        let trusted_count = shared.trusted.lock().map(|map| map.len()).unwrap_or(0);
        logi!(
            "net stack started (full Rust): deviceId={} tcpPort={} udpPort={} trusted={}",
            shared.config.device_id,
            bound_port,
            udp_port,
            trusted_count
        );
        Ok(stack)
    }

    pub fn stop(&self) {
        if self.shared.shutdown.swap(true, Ordering::SeqCst) {
            return;
        }
        let ids: Vec<u64> = self
            .shared
            .conns
            .lock()
            .map(|m| m.keys().copied().collect())
            .unwrap_or_default();
        for id in ids {
            self.shared.close_conn(id, "stack stop");
        }
        let handles: Vec<_> = self
            .threads
            .lock()
            .map(|mut h| h.drain(..).collect())
            .unwrap_or_default();
        for handle in handles {
            let _ = handle.join();
        }
        logi!("net stack stopped");
    }

    // ==================== 阶段 B · B-2：配对/设备名原语（CCR-3 §2.1）====================
    // 与旧路径（ArkTS 自拼 JSON 调 sendPacket）等价，只是把**协议细节**收进 native：
    // 帧格式按上游 schema `kdeconnect.pair`（`body.pair` 必填；`timestamp` 仅在**发起**配对时需要）。

    /// 构造 pair 帧（`timestamp` 仅在**发起**配对时需要，见上游 schema `kdeconnect.pair`）。
    fn pair_frame(pair: bool, timestamp: Option<u64>) -> String {
        let body = match timestamp {
            Some(ts) => serde_json::json!({ "pair": pair, "timestamp": ts }),
            None => serde_json::json!({ "pair": pair }),
        };
        let packet = serde_json::json!({
            "id": 0,
            "type": "kdeconnect.pair",
            "body": body,
        });
        let mut frame = packet.to_string();
        frame.push('\n');
        frame
    }

    /// 发起配对：`{"pair":true,"timestamp":<调用方给定>}`。
    ///
    /// **timestamp 由调用方提供**（MSG273 §2 裁决：ArkTS 的验证码用「弹窗打开时固定」的会话 ts，
    /// 若 native 自取 `now()` 会与展示/校验用 ts 不同 ⇒ 两端验证码不一致）。
    /// `<= 0` 时回退当前秒级时间（防御式，正常调用不会走到）。
    pub fn request_pair(&self, device_id: &str, timestamp: i64) -> bool {
        let ts = if timestamp > 0 {
            timestamp as u64
        } else {
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_secs())
                .unwrap_or(0)
        };
        let sent = self.send_packet(device_id, &Self::pair_frame(true, Some(ts)));
        if sent {
            self.shared.mark_pair_pending(device_id);
        }
        sent
    }

    /// 接受配对：`{"pair":true}`（schema：timestamp 仅发起时必需）。
    pub fn accept_pair(&self, device_id: &str) -> bool {
        let sent = self.send_packet(device_id, &Self::pair_frame(true, None));
        if sent {
            // 用户已确认对端请求：立即在 native 信任（对端随后发来的插件包不再撞未配对门禁）。
            self.shared.trust_peer_cert(device_id);
            self.shared.clear_pair_pending(device_id);
        }
        sent
    }

    /// 拒绝配对：`{"pair":false}`。
    pub fn reject_pair(&self, device_id: &str) -> bool {
        self.shared.clear_pair_pending(device_id);
        self.send_packet(device_id, &Self::pair_frame(false, None))
    }

    /// 解除配对：发 `{"pair":false}` **并**清掉本侧信任（AGENTS：解除配对 = unpair + 本侧置未配对）。
    /// 返回「对端是否收到 unpair」（本侧清理总是执行）。
    pub fn unpair(&self, device_id: &str) -> bool {
        let sent = self.reject_pair(device_id);
        self.remove_trusted_certificate(device_id);
        sent
    }

    /// 改本机显示名：更新内存态 → 向**所有已连接设备**重发 identity（对端立即看到新名字）→ 触发 UDP 广播。
    pub fn set_device_name(&self, name: &str) -> bool {
        if name.trim().is_empty() {
            return false;
        }
        self.shared.set_device_name(name);
        let frame = self.shared.identity_frame();
        for device_id in self.shared.connected_device_ids() {
            let _ = self.shared.send_to_device(&device_id, &frame);
        }
        self.trigger_broadcast();
        true
    }

    pub fn send_packet(&self, device_id: &str, packet_json: &str) -> bool {
        // 协议门禁（与 KDE 桌面 `Device::privateReceivedPacket` 对等）：未配对设备只允许 `kdeconnect.pair`。
        // 对端对未配对设备收到任何非 pair 包会执行 `unpair()` 并回 `pair:false`
        // （2026-12-06 实测：连上桌面后 ArkTS 立即发 8 个插件包 ⇒ 桌面回 8 次 unpair，表现为「连上即被解除配对」）。
        if self.shared.trusted_cert(device_id).is_none() {
            let is_pair = crate::packet::parse_packet(packet_json.trim_end_matches('\n'))
                .map(|p| p.r#type == "kdeconnect.pair")
                .unwrap_or(false);
            if !is_pair {
                logw!(
                    "send_packet blocked: peer {} unpaired (only kdeconnect.pair allowed)",
                    if device_id.is_empty() { "?" } else { device_id }
                );
                return false;
            }
        }
        self.shared.send_to_device(device_id, packet_json)
    }

    /// 手动连接（`connectToPeer`）：已知目标优先用 host→deviceId 缓存（持久化），
    /// 否则 UDP 发现探针 + 明文兜底（旧对端）。
    pub fn connect_to_peer(&self, host: String, port: u16) -> bool {
        let target = self
            .shared
            .device_for_host(&host)
            .map(|id| (id, crate::types::PROTOCOL_VERSION));
        self.connect_impl(host, port, target)
    }

    /// 显式目标连接（`connectToPeerTargeted`，KDE 26.12+ 连接包）；`target` 为空时退化为普通连接。
    pub fn connect_to_peer_targeted(
        &self,
        host: String,
        port: u16,
        target_device_id: String,
        target_protocol_version: i32,
    ) -> bool {
        if target_device_id.is_empty() {
            self.shared.emit_error(
                "",
                crate::errors::BAD_PARAM,
                "connectToPeerTargeted: targetDeviceId required",
                "",
                port,
            );
            return false;
        }
        let version = if target_protocol_version > 0 {
            target_protocol_version
        } else {
            crate::types::PROTOCOL_VERSION
        };
        self.connect_impl(host, port, Some((target_device_id, version)))
    }

    fn connect_impl(&self, host: String, port: u16, target: Option<(String, i32)>) -> bool {
        if host.is_empty() {
            self.shared.emit_error(
                "",
                crate::errors::BAD_PARAM,
                "connectToPeer: host required when port unknown",
                "",
                0,
            );
            return false;
        }
        if port == 0 {
            let shared = self.shared.clone();
            std::thread::Builder::new()
                .name(format!("kdc-probe-{host}"))
                .spawn(move || {
                    let guard_shared = shared.clone();
                    crate::panic_guard::guard(
                        guard_shared,
                        "port-probe",
                        || {},
                        move || probe_then_dial(shared, host, target),
                    )
                })
                .ok();
            return true;
        }
        // 已知目标 ⇒ 发 26.12 连接包；否则先 UDP 发现探针（触发对端回拨），
        // 同时保留明文 TCP 拨号兼容旧对端。
        if let Some(target) = target {
            return connection::spawn_outgoing(&self.shared, host, port, Some(target));
        }
        if (crate::types::TCP_PORT_MIN..=crate::types::TCP_PORT_MAX).contains(&port) {
            spawn_udp_discovery_probe(self.shared.clone(), host.clone());
        }
        connection::spawn_outgoing(&self.shared, host, port, None)
    }

    pub fn disconnect(&self, device_id: &str) {
        self.shared.close_device(device_id);
    }

    pub fn set_capabilities(&self, incoming: Vec<String>, outgoing: Vec<String>) {
        if let Ok(mut caps) = self.shared.caps_in.lock() {
            *caps = incoming;
        }
        if let Ok(mut caps) = self.shared.caps_out.lock() {
            *caps = outgoing;
        }
        let identity = self.shared.identity_frame();
        let conns: Vec<_> = self
            .shared
            .conns
            .lock()
            .map(|m| m.values().cloned().collect())
            .unwrap_or_default();
        for conn in conns {
            if conn.connection_state() == crate::types::ConnectionState::Encrypted {
                let _ = self.shared.enqueue_to_conn(&conn, &identity);
            }
        }
        self.shared.force_broadcast.store(true, Ordering::SeqCst);
    }

    pub fn trigger_broadcast(&self) {
        self.shared.force_broadcast.store(true, Ordering::SeqCst);
    }

    pub fn get_peer_certificate(&self, device_id: &str) -> String {
        self.shared.peer_cert_pem(device_id)
    }

    pub fn get_own_certificate(&self) -> String {
        self.shared.config.cert_pem.clone()
    }

    pub fn get_pair_verification_code(&self, device_id: &str, timestamp: i64) -> String {
        self.shared.pair_verification_code(device_id, timestamp)
    }

    pub fn set_trusted_certificate(&self, device_id: &str, cert_pem: &str) {
        self.shared.set_trusted(device_id, cert_pem);
    }

    pub fn remove_trusted_certificate(&self, device_id: &str) {
        self.shared.remove_trusted(device_id);
    }

    pub fn send_payload(
        &self,
        device_id: &str,
        packet_type: &str,
        body_json: &str,
        file_path: &str,
    ) -> u64 {
        payload::start_send(&self.shared, device_id, packet_type, body_json, file_path)
    }

    pub fn keep_payload(&self, transfer_id: u64, dest_path: &str) -> bool {
        payload::settle(&self.shared, transfer_id, dest_path, true)
    }

    pub fn discard_payload(&self, transfer_id: u64) -> bool {
        payload::settle(&self.shared, transfer_id, "", false)
    }

    pub fn cancel_payload(&self, transfer_id: u64) {
        payload::cancel(&self.shared, transfer_id);
    }

    /// 接收模式（契约 `setAcceptMode`）：`spool` | `offer`；非法值返回 false。
    pub fn set_accept_mode(&self, mode: &str) -> bool {
        let value = match mode {
            "spool" => payload::ACCEPT_MODE_SPOOL,
            "offer" => payload::ACCEPT_MODE_OFFER,
            _ => return false,
        };
        self.shared.accept_mode.store(value, Ordering::Relaxed);
        true
    }

    /// offer 模式自动接受超时（秒，契约 `setAutoAcceptSec`；夹在 1..=3600）。
    pub fn set_auto_accept_sec(&self, sec: i64) -> bool {
        if sec < 0 {
            return false;
        }
        let clamped = (sec as u64).clamp(1, payload::MAX_AUTO_ACCEPT_SEC);
        self.shared
            .auto_accept_sec
            .store(clamped, Ordering::Relaxed);
        true
    }

    /// 网络变化提示（契约 `networkChanged`）：广播地址每次发送时重新枚举（getifaddrs），
    /// 置 force 即刻在新接口上重广播，无需重建套接字。
    pub fn network_changed(&self) {
        self.shared.force_broadcast.store(true, Ordering::SeqCst);
    }

    pub fn bound_tcp_port(&self) -> u16 {
        self.shared.bound_tcp_port.load(Ordering::Relaxed)
    }
}

impl Drop for Stack {
    fn drop(&mut self) {
        self.stop();
    }
}

fn spawn_thread(stack: &Arc<Stack>, name: String, f: impl FnOnce() + Send + 'static) {
    let shared = stack.shared.clone();
    let thread_name = name.clone();
    let body = move || crate::panic_guard::guard(shared, &thread_name, || {}, f);
    match std::thread::Builder::new().name(name).spawn(body) {
        Ok(handle) => {
            if let Ok(mut threads) = stack.threads.lock() {
                threads.push(handle);
            }
        }
        Err(e) => loge!("failed to spawn thread: {e}"),
    }
}

/// 绑定 TCP 监听端口：目标被占时顺序回退到 1764（与 KDE 同款语义）。
fn bind_listener(preferred: u16) -> io::Result<TcpListener> {
    let start = if preferred == 0 {
        TCP_PORT_MIN
    } else {
        preferred
    };
    let end = if preferred == 0 || preferred < TCP_PORT_MAX {
        TCP_PORT_MAX
    } else {
        preferred
    };
    let mut last_err = io::Error::new(io::ErrorKind::AddrInUse, "no free tcp port");
    for port in start..=end {
        // SAFETY: socket(2) 返回 fd；失败路径均 close。
        let fd = unsafe { libc::socket(libc::AF_INET, libc::SOCK_STREAM | libc::SOCK_CLOEXEC, 0) };
        if fd < 0 {
            last_err = io::Error::last_os_error();
            continue;
        }
        let one: libc::c_int = 1;
        // SAFETY: one 是有效 c_int。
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
        // SAFETY: fd 由本函数创建。
        let listening = bound && unsafe { libc::listen(fd, LISTEN_BACKLOG) } == 0;
        if listening {
            // SAFETY: fd 有效且所有权移交给 TcpListener。
            let listener = unsafe { TcpListener::from_raw_fd(fd) };
            listener.set_nonblocking(true)?;
            return Ok(listener);
        }
        last_err = io::Error::last_os_error();
        // SAFETY: fd 由本函数创建且未移交。
        unsafe { libc::close(fd) };
    }
    Err(last_err)
}

fn listener_loop(shared: Arc<Shared>, listener: TcpListener) {
    while !shared.shutdown.load(Ordering::SeqCst) {
        match listener.accept() {
            Ok((stream, _)) => {
                let host = stream
                    .peer_addr()
                    .ok()
                    .and_then(|a| match a {
                        std::net::SocketAddr::V4(v4) => Some(v4.ip().to_string()),
                        std::net::SocketAddr::V6(_) => None,
                    })
                    .unwrap_or_default();
                if !is_private_ipv4(&host) {
                    loge!("reject non-private peer {host}");
                    continue;
                }
                if shared.unpaired_count() >= MAX_UNPAIRED_CONNECTIONS {
                    loge!("too many unpaired connections, rejecting {host}");
                    continue;
                }
                connection::spawn_incoming(&shared, stream);
            }
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                std::thread::sleep(Duration::from_millis(50));
            }
            Err(e) => {
                loge!("accept failed: {e}");
                std::thread::sleep(Duration::from_millis(100));
            }
        }
    }
}

fn discovery_loop(shared: Arc<Shared>, udp: UdpSocket) {
    let mut buf = vec![0u8; 16 * 1024];
    while !shared.shutdown.load(Ordering::SeqCst) {
        match discovery::read_identity(&udp, &mut buf) {
            Some((json, host)) => {
                let Some(info) = crate::packet::parse_identity(&json) else {
                    loge!("failed to parse identity from UDP");
                    continue;
                };
                if info.device_id == shared.config.device_id {
                    continue;
                }
                let now = Instant::now();
                if !shared.mark_seen(&info.device_id, now) {
                    continue;
                }
                shared.remember_port(&host, info.tcp_port);
                shared.emit_discovered(
                    &info.device_id,
                    &info.device_name,
                    &info.device_type,
                    &host,
                    info.tcp_port,
                );
                logi!(
                    "device discovered: {} ({}) at {}:{}",
                    info.device_id,
                    info.device_name,
                    host,
                    info.tcp_port
                );
                // 发现回拨（MSG287 N2 / KDE 语义）：无活跃链路时主动建链，
                // 否则已建链一侧静默 ⇒ 新启动的对端永远发现不了我们。
                shared.remember_host_device(&host, &info.device_id);
                if shared.should_dial_discovered(&info.device_id, now) {
                    spawn_discovery_dial(
                        shared.clone(),
                        host,
                        (info.device_id.clone(), info.protocol_version),
                    );
                }
            }
            None => discovery::sleep_poll(),
        }
    }
}

fn timer_loop(shared: Arc<Shared>, udp: UdpSocket, udp_port: u16) {
    let mut last_broadcast = Instant::now();
    let mut broadcast_count = 1u32;
    while !shared.shutdown.load(Ordering::SeqCst) {
        let now = Instant::now();

        // DeviceLost：无活跃链路且 60s 未见广播（有链路则刷新时间戳）。
        let linked = shared.linked_devices();
        let mut lost = Vec::new();
        if let Ok(mut seen) = shared.last_seen.lock() {
            for (device_id, last) in seen.iter_mut() {
                if linked.iter().any(|id| id == device_id) {
                    *last = now;
                    continue;
                }
                if now.duration_since(*last).as_millis() >= u128::from(DISCOVERY_TIMEOUT_MS) {
                    lost.push(device_id.clone());
                }
            }
            for device_id in &lost {
                seen.remove(device_id);
            }
        }
        for device_id in lost {
            logi!("device lost (no broadcast and no link): {device_id}");
            shared.emit_event(NetEvent {
                event_type: EventType::DeviceLost,
                device_id,
                ..Default::default()
            });
        }

        // 周期广播：已建链时默认不播（KDE 收到广播会替换链路）。
        let forced = shared.force_broadcast.swap(false, Ordering::SeqCst);
        let allowed = forced || linked.is_empty() || DISCOVERY_BROADCAST_WHILE_LINKED;
        let interval = if broadcast_count < DISCOVERY_BROADCAST_FAST_COUNT {
            DISCOVERY_BROADCAST_FAST_MS
        } else {
            DISCOVERY_LONG_INTERVAL_MS
        };
        if allowed
            && (forced || now.duration_since(last_broadcast).as_millis() >= u128::from(interval))
        {
            let _ = discovery::broadcast(&udp, udp_port, &shared.identity_frame());
            last_broadcast = now;
            broadcast_count = broadcast_count.saturating_add(1);
        }

        payload::tick(&shared, now);
        std::thread::sleep(Duration::from_millis(LOOP_TICK_MS));
    }
}

/// 未知目标（按 IP 手动连接）：单播一份 identity 到对端发现端口，促使对端按 KDE 语义主动回拨。
/// 26.12.0 起桌面不再接受明文 identity 首包，这是「按 IP 首次连接」的主路径。
fn spawn_udp_discovery_probe(shared: Arc<Shared>, host: String) {
    let _ = std::thread::Builder::new()
        .name(format!("kdc-udp-probe-{host}"))
        .spawn(move || {
            if !shared.send_udp_identity(&host, crate::types::UDP_PORT) {
                // 兜底：主 socket 未登记（异常路径）时用临时 socket。
                if let Ok(udp) = discovery::bind_udp(0) {
                    let _ = udp.send_to(
                        shared.identity_frame().as_bytes(),
                        (host.as_str(), crate::types::UDP_PORT),
                    );
                }
            }
            logi!(
                "udp discovery probe sent to {host}:{}",
                crate::types::UDP_PORT
            );
        });
}

/// 发现回拨：新线程里探测端口并建链（与 `connectToPeer` 同路径，含 panic 隔离）。
fn spawn_discovery_dial(shared: Arc<Shared>, host: String, target_device: (String, i32)) {
    let _ = std::thread::Builder::new()
        .name(format!("kdc-discovery-dial-{host}"))
        .spawn(move || {
            let guard_shared = shared.clone();
            crate::panic_guard::guard(
                guard_shared,
                "discovery-dial",
                || {},
                move || probe_then_dial(shared, host, Some(target_device)),
            )
        });
}

fn probe_then_dial(shared: Arc<Shared>, host: String, target_device: Option<(String, i32)>) {
    let min = if shared.config.port_probe_min != 0 {
        shared.config.port_probe_min
    } else {
        TCP_PORT_MIN
    };
    let max = if shared.config.port_probe_max != 0 {
        shared.config.port_probe_max
    } else {
        TCP_PORT_MAX
    };
    let mut port = shared.cached_port(&host);
    if port != 0
        && find_listening_tcp_port(
            &host,
            port,
            port,
            crate::types::PORT_PROBE_TIMEOUT_MS as i32,
        ) == 0
    {
        logi!("port cache for {host} is stale ({port}), dropping");
        shared.forget_port(&host);
        port = 0;
    }
    if port == 0 {
        port = find_listening_tcp_port(&host, min, max, crate::types::PORT_PROBE_TIMEOUT_MS as i32);
    }
    if port == 0 {
        logi!("port probe: no listener on {host} in {min}-{max}");
        emit_connect_error(&host, 0, crate::errors::PEER_NOT_CONNECTED, "port probe");
        return;
    }
    logi!("port resolved for {host}: {port}");
    connection::spawn_outgoing(&shared, host, port, target_device);
}

static CURRENT: LazyLock<Mutex<Option<Arc<Stack>>>> = LazyLock::new(|| Mutex::new(None));

pub fn current() -> Option<Arc<Stack>> {
    CURRENT.lock().ok().and_then(|guard| guard.clone())
}

pub fn start_global(config: NetConfig) -> bool {
    start_global_with(config, std::collections::HashMap::new(), None)
}

pub fn start_global_with(
    config: NetConfig,
    trusted: std::collections::HashMap<String, String>,
    caps: Option<(Vec<String>, Vec<String>)>,
) -> bool {
    {
        // 契约 103 ALREADY_STARTED：重复启动 ⇒ 派事件后拒绝（幂等失败的调用方需可观测）。
        let already = match CURRENT.lock() {
            Ok(g) => g.is_some(),
            Err(_) => return false,
        };
        if already {
            crate::events::emit_error(
                "",
                "",
                0,
                crate::errors::ALREADY_STARTED,
                "net stack already running",
            );
            return false;
        }
    }
    match Stack::start_with(config, trusted, caps) {
        Ok(stack) => {
            if let Ok(mut guard) = CURRENT.lock() {
                *guard = Some(stack);
            }
            true
        }
        Err(e) => {
            loge!("net stack start failed: {e}");
            false
        }
    }
}

pub fn stop_global() {
    let stack = CURRENT.lock().ok().and_then(|mut guard| guard.take());
    if let Some(stack) = stack {
        stack.stop();
    }
}

/// 测试辅助：停止并清空全局栈。
pub fn take_global() -> Option<Arc<Stack>> {
    CURRENT.lock().ok().and_then(|mut guard| guard.take())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn listener_falls_back_when_busy() {
        let first = bind_listener(0).unwrap();
        let first_port = first.local_addr().unwrap().port();
        let second = bind_listener(0).unwrap();
        let second_port = second.local_addr().unwrap().port();
        assert_ne!(first_port, second_port);
    }

    /// 不绑端口的 `Stack` 外壳（只测纯内存设置器）。
    fn idle_stack(tag: &str) -> (Arc<Shared>, Stack) {
        const ID: &str = "0123456789abcdef0123456789abcdef";
        let dir = std::env::temp_dir().join(format!("kdc-stack-{}-{tag}", std::process::id()));
        let pair = crate::cert_gen::generate_self_signed_ec(ID, 10).expect("cert");
        let tls = crate::tls::build_context(&pair.cert_pem, &pair.key_pem).expect("tls ctx");
        let config = crate::types::NetConfig {
            device_id: ID.to_owned(),
            device_name: "stack-test".to_owned(),
            device_type: "phone".to_owned(),
            spool_dir: dir.to_string_lossy().to_string(),
            ..Default::default()
        };
        let shared = Shared::new(config, tls, 0);
        (
            shared.clone(),
            Stack {
                shared,
                threads: Mutex::new(Vec::new()),
            },
        )
    }

    #[test]
    fn accept_mode_and_auto_accept_sec_contract() {
        let (shared, stack) = idle_stack("modes");

        // setAcceptMode：未知模式 false 且不改当前值（默认 spool）。
        assert_eq!(
            shared.accept_mode.load(Ordering::Relaxed),
            payload::ACCEPT_MODE_SPOOL
        );
        assert!(!stack.set_accept_mode("bogus"));
        assert_eq!(
            shared.accept_mode.load(Ordering::Relaxed),
            payload::ACCEPT_MODE_SPOOL
        );
        assert!(stack.set_accept_mode("offer"));
        assert_eq!(
            shared.accept_mode.load(Ordering::Relaxed),
            payload::ACCEPT_MODE_OFFER
        );
        assert!(stack.set_accept_mode("spool"));
        assert_eq!(
            shared.accept_mode.load(Ordering::Relaxed),
            payload::ACCEPT_MODE_SPOOL
        );

        // setAutoAcceptSec：负值非法 false（不改当前值）；0 / 超上限夹取到 1 / 3600。
        assert!(!stack.set_auto_accept_sec(-1), "负值应非法");
        assert_eq!(
            shared.auto_accept_sec.load(Ordering::Relaxed),
            payload::DEFAULT_AUTO_ACCEPT_SEC
        );
        assert!(stack.set_auto_accept_sec(0));
        assert_eq!(shared.auto_accept_sec.load(Ordering::Relaxed), 1);
        assert!(stack.set_auto_accept_sec(99_999));
        assert_eq!(
            shared.auto_accept_sec.load(Ordering::Relaxed),
            payload::MAX_AUTO_ACCEPT_SEC
        );
        assert!(stack.set_auto_accept_sec(60));
        assert_eq!(shared.auto_accept_sec.load(Ordering::Relaxed), 60);
    }
}
