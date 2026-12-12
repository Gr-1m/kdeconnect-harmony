// SPDX-FileCopyrightText: 2026 KDE Connect HarmonyOS contributors
// SPDX-License-Identifier: GPL-2.0-or-later
//! 全栈 host 端到端：两套 Rust 栈经真实 TCP/TLS 互联。
//!
//! 覆盖：TLS 角色（拨号方=server / 被拨方=client）、明文+加密 identity、
//! `connected`、`pairingRequest`、packetReceived、信任证书、双向 payload 与 settle。

use std::io::Read;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use kdc_native::cert_gen;
use kdc_native::events;
use kdc_native::stack::Stack;
use kdc_native::types::{EventType, NetConfig, NetEvent, TlsRole};

/// kind 回调是进程级单例（`events::set_kind_callback`）⇒ 共享它的用例必须串行。
static KIND_SINK_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

fn device_id(ch: char) -> String {
    std::iter::repeat_n(ch, 32).collect()
}

fn config(ch: char, name: &str, tcp_port: u16, udp_port: u16, spool: &str) -> NetConfig {
    config_with_cert_id(ch, ch, name, tcp_port, udp_port, spool)
}

/// `cert_ch` 与 `ch` 不同 ⇒ 证书 CN != identity deviceId（负路径用）。
fn config_with_cert_id(
    ch: char,
    cert_ch: char,
    name: &str,
    tcp_port: u16,
    udp_port: u16,
    spool: &str,
) -> NetConfig {
    let id = device_id(ch);
    let pair = cert_gen::generate_self_signed_ec(&device_id(cert_ch), 10).expect("cert");
    NetConfig {
        device_id: id,
        device_name: name.to_owned(),
        device_type: "phone".to_owned(),
        cert_pem: pair.cert_pem,
        key_pem: pair.key_pem,
        tcp_port,
        udp_port,
        spool_dir: spool.to_owned(),
        connect_handshake_timeout_ms: 5_000,
        ..Default::default()
    }
}

struct Events {
    sink: Arc<Mutex<Vec<NetEvent>>>,
    from: usize,
}

impl Events {
    fn new() -> Self {
        // 全局单例事件汇（`set_callback` 是进程级 ⇒ 多个 `#[test]` 并行时只能装一次）。
        // 每个 `Events` 在**创建时**记录起点索引：`wait` 只看起点之后的事件，
        // 因此「先到的事件」不会被漏掉（这是本文件多用例并行 + 无序到达的前提）。
        static SINK: std::sync::LazyLock<Arc<Mutex<Vec<NetEvent>>>> =
            std::sync::LazyLock::new(|| {
                let list: Arc<Mutex<Vec<NetEvent>>> = Arc::new(Mutex::new(Vec::new()));
                let sink = list.clone();
                events::set_callback(Some(Arc::new(move |ev| {
                    if let Ok(mut guard) = sink.lock() {
                        guard.push(ev);
                    }
                })));
                list
            });
        let sink = SINK.clone();
        let from = sink.lock().map(|g| g.len()).unwrap_or(0);
        Self { sink, from }
    }

    fn wait(&self, timeout: Duration, pred: impl Fn(&NetEvent) -> bool) -> Option<NetEvent> {
        let deadline = Instant::now() + timeout;
        loop {
            if let Ok(guard) = self.sink.lock() {
                if let Some(found) = guard
                    .get(self.from..)
                    .and_then(|tail| tail.iter().find(|e| pred(e)))
                    .cloned()
                {
                    return Some(found);
                }
            }
            if Instant::now() > deadline {
                return None;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
    }
}

#[test]
fn two_stacks_connect_pair_and_transfer_payload() {
    let events = Events::new();
    let a_id = device_id('a');
    let b_id = device_id('b');
    let spool_a = "/tmp/kdc-rust-e2e-a";
    let spool_b = "/tmp/kdc-rust-e2e-b";
    let _ = std::fs::remove_dir_all(spool_a);
    let _ = std::fs::remove_dir_all(spool_b);

    let a = Stack::start(config('a', "stack-a", 18080, 19171, spool_a)).expect("start a");
    let b = Stack::start(config('b', "stack-b", 18081, 19172, spool_b)).expect("start b");

    // A 主动拨 B：A = TLS server，B = TLS client。
    assert!(a.connect_to_peer("127.0.0.1".to_owned(), b.bound_tcp_port()));

    let connected_a = events
        .wait(Duration::from_secs(10), |e| {
            e.event_type == EventType::Connected && e.device_id == b_id
        })
        .expect("A should report connected");
    assert_eq!(connected_a.role, TlsRole::Server);
    assert_eq!(connected_a.tcp_port, b.bound_tcp_port());

    let connected_b = events
        .wait(Duration::from_secs(10), |e| {
            e.event_type == EventType::Connected && e.device_id == a_id
        })
        .expect("B should report connected");
    assert_eq!(connected_b.role, TlsRole::Client);

    // 明文 identity 与加密 identity 都会触发 pairingRequest（设备名回填依赖它）。
    assert!(events
        .wait(Duration::from_secs(5), |e| {
            e.event_type == EventType::PairingRequest && e.device_id == a_id
        })
        .is_some());

    // 证书必须可从 TLS 层取到，且 CN == deviceId。
    let peer_of_a = a.get_peer_certificate(&b_id);
    let peer_of_b = b.get_peer_certificate(&a_id);
    assert!(peer_of_a.contains("BEGIN CERTIFICATE"));
    assert!(peer_of_b.contains("BEGIN CERTIFICATE"));
    assert_eq!(
        kdc_native::cert_ext::subject_cn_from_der(&kdc_native::cert_ext::cert_der_from_pem(
            &peer_of_a
        ))
        .as_deref(),
        Some(b_id.as_str())
    );

    // 配对成功后的钉扎回灌（ArkTS TrustStore 等价）。
    a.set_trusted_certificate(&b_id, &peer_of_a);
    b.set_trusted_certificate(&a_id, &peer_of_b);

    // 控制帧：B → A。
    let ping = "{\"id\":1,\"type\":\"kdeconnect.ping\",\"body\":{\"message\":\"hi\"}}\n";
    assert!(b.send_packet(&a_id, ping));
    let received = events
        .wait(Duration::from_secs(5), |e| {
            e.event_type == EventType::PacketReceived && e.packet == ping
        })
        .expect("A should receive ping");
    assert_eq!(received.device_id, b_id);

    // A → B 文件 payload。
    let src = "/tmp/kdc-rust-e2e-src.bin";
    let dest = "/tmp/kdc-rust-e2e-dst.bin";
    let _ = std::fs::remove_file(dest);
    let data: Vec<u8> = (0..200_000u32).map(|i| (i % 251) as u8).collect();
    std::fs::write(src, &data).unwrap();

    let start = Instant::now();
    let id = a.send_payload(
        &b_id,
        "kdeconnect.share.request",
        "{\"filename\":\"e2e.bin\"}",
        src,
    );
    assert_ne!(id, 0, "sendPayload should return transfer id");
    // 进度事件：接收侧必须**至少发出一条**带非零字节的 progress（MSG229 §2：UI 进度恒 0 的 native 侧一半）。
    let progress = events
        .wait(Duration::from_secs(10), |e| {
            e.event_type == EventType::PayloadTransfer
                && e.payload_state == "progress"
                && !e.payload_direction_send
                && e.device_id == a_id
        })
        .expect("接收侧必须至少发一次 progress 事件");
    assert!(
        progress.payload_bytes_done > 0 && progress.payload_bytes_done <= data.len() as i64,
        "progress 必须带递增的非零字节，实际={}",
        progress.payload_bytes_done
    );
    // 接收侧的 transferId 是**本端局部**编号（不进协议包、不要求对端一致，MSG218 §1.2）
    // ⇒ 必须使用接收事件回填的 id（此前测试用发送侧 id 只是因为「两栈各自从 1 起」的巧合相等）。
    let finished = events
        .wait(Duration::from_secs(20), |e| {
            e.event_type == EventType::PayloadTransfer
                && e.payload_state == "finished"
                && !e.payload_direction_send
                // 并行用例共享进程级事件汇 ⇒ 必须按 deviceId 过滤（否则会取到别的用例的 finished）
                && e.device_id == a_id
        })
        .expect("B should finish receiving payload");
    assert_eq!(finished.payload_bytes_done, data.len() as i64);
    let recv_id = finished.payload_transfer_id;
    assert_ne!(recv_id, 0, "接收侧 transferId 不得为 0");
    // 契约：接收 finished 必须回填 spool 路径（ArkTS 自动保存分支依赖它，MSG220 §3：若为空则整段不执行）。
    assert!(
        finished.payload_file_path.starts_with(spool_b),
        "receive finished 必须带非空 spool 路径，实际={:?}",
        finished.payload_file_path
    );
    assert_eq!(
        std::fs::metadata(&finished.payload_file_path)
            .map(|m| m.len())
            .ok(),
        Some(data.len() as u64),
        "finished 时 spool 文件应已落盘且长度正确"
    );
    assert!(b.keep_payload(recv_id, dest), "keepPayload should succeed");
    let saved = std::fs::read(dest).unwrap();
    assert_eq!(saved, data, "payload bytes must match");
    eprintln!("payload e2e took {:?}", start.elapsed());

    // 取消路径：契约 v0.2 code 6（用户主动取消）。
    let cancel_id = a.send_payload(
        &b_id,
        "kdeconnect.share.request",
        "{\"filename\":\"cancel.bin\"}",
        src,
    );
    assert_ne!(cancel_id, 0, "cancel scenario should get a transfer id");
    a.cancel_payload(cancel_id);
    let cancelled = events
        .wait(Duration::from_secs(5), |e| {
            e.event_type == EventType::PayloadTransfer
                && e.payload_state == "cancelled"
                && e.payload_transfer_id == cancel_id
        })
        .expect("cancelled event expected");
    assert_eq!(
        cancelled.error_code, 6,
        "cancelled must use contract code 6"
    );

    // 断开与停止：A 主动断开应让 B 收到 disconnected。
    a.disconnect(&b_id);
    assert!(events
        .wait(Duration::from_secs(5), |e| {
            e.event_type == EventType::Disconnected && e.device_id == a_id
        })
        .is_some());

    a.stop();
    b.stop();

    // —— 负路径 1：对端证书 CN != identity deviceId ⇒ fail-closed（不得派发 connected） ——
    let a2_id = device_id('c');
    let a2 = Stack::start(config_with_cert_id(
        'c',
        'e', // 证书 CN 用 e，与 identity deviceId(c) 不一致
        "mismatch-a",
        18082,
        19173,
        "/tmp/kdc-rust-e2e-a2",
    ))
    .expect("start a2");
    let b2 = Stack::start(config(
        'd',
        "mismatch-b",
        18083,
        19174,
        "/tmp/kdc-rust-e2e-b2",
    ))
    .expect("start b2");
    assert!(a2.connect_to_peer("127.0.0.1".to_owned(), b2.bound_tcp_port()));
    let err = events
        .wait(Duration::from_secs(8), |e| {
            e.event_type == EventType::Error
                && e.device_id == a2_id
                && e.error_code == kdc_native::errors::CERT_MISMATCH
        })
        .expect("B2 must reject CN mismatch with EACCES");
    assert!(
        err.error_message.contains("CN"),
        "unexpected error message: {}",
        err.error_message
    );
    assert!(
        events
            .wait(Duration::from_secs(1), |e| {
                e.event_type == EventType::Connected && e.device_id == a2_id
            })
            .is_none(),
        "CN mismatch must not produce connected"
    );
    a2.stop();
    b2.stop();

    // —— 负路径 2：信任证书钉扎不符 ⇒ fail-closed（不得派发 connected） ——
    let a3_id = device_id('f');
    let a3 =
        Stack::start(config('f', "pin-a", 18084, 19175, "/tmp/kdc-rust-e2e-a3")).expect("start a3");
    let b3 =
        Stack::start(config('g', "pin-b", 18085, 19176, "/tmp/kdc-rust-e2e-b3")).expect("start b3");
    let wrong = cert_gen::generate_self_signed_ec(&device_id('h'), 10).expect("wrong cert");
    b3.set_trusted_certificate(&a3_id, &wrong.cert_pem);
    assert!(a3.connect_to_peer("127.0.0.1".to_owned(), b3.bound_tcp_port()));
    let err = events
        .wait(Duration::from_secs(8), |e| {
            e.event_type == EventType::Error
                && e.device_id == a3_id
                && e.error_message.contains("certificate mismatch")
        })
        .expect("B3 must reject pinned certificate mismatch");
    assert_eq!(
        err.error_code,
        kdc_native::errors::CERT_MISMATCH,
        "pinning mismatch should be CERT_MISMATCH(201)"
    );
    assert!(
        events
            .wait(Duration::from_secs(1), |e| {
                e.event_type == EventType::Connected && e.device_id == a3_id
            })
            .is_none(),
        "pinning mismatch must not produce connected"
    );
    a3.stop();
    b3.stop();
}

// ---------------------------------------------------------------------------
// 以下用例对应 CodeArts MSG201 对 `b596260` 的评审缺陷（D1/D2/D3 + 103）。
// ---------------------------------------------------------------------------

/// 原始拨号方（KDE 约定：拨号方 = TLS **server**），线序与真实栈一致：
/// 明文 identity → TLS 握手 → 加密 identity。用于注入协议级非法帧。
fn raw_dialer(port: u16, ch: char) -> (std::net::TcpStream, kdc_native::tls::TlsSession) {
    raw_dialer_with_second(port, ch, None)
}

/// 同上，但**加密通道内的二次 identity 可换成任意帧**（`None` = 与首次相同）。
fn raw_dialer_with_second(
    port: u16,
    ch: char,
    second_identity: Option<&str>,
) -> (std::net::TcpStream, kdc_native::tls::TlsSession) {
    use std::io::Write;

    let id = device_id(ch);
    let pair = cert_gen::generate_self_signed_ec(&id, 10).expect("raw cert");
    let ctx = kdc_native::tls::build_context(&pair.cert_pem, &pair.key_pem).expect("tls ctx");
    let ident = kdc_native::packet::build_identity(&id, "raw-dialer", "phone", 1716, &[], &[]);

    let mut stream = std::net::TcpStream::connect(("127.0.0.1", port)).expect("raw tcp connect");
    stream
        .set_read_timeout(Some(Duration::from_millis(200)))
        .expect("read timeout");
    stream
        .write_all(ident.as_bytes())
        .expect("raw plain identity");
    stream.flush().ok();

    let mut sess = kdc_native::tls::TlsSession::Server(
        kdc_native::tls::server_connection(&ctx).expect("raw server conn"),
    );
    let deadline = Instant::now() + Duration::from_secs(10);
    while sess.is_handshaking() && Instant::now() < deadline {
        match sess.read_tls(&mut stream) {
            Ok(0) => break,
            Ok(_) => {
                sess.process_new_packets().expect("raw tls packets");
            }
            Err(ref e)
                if e.kind() == std::io::ErrorKind::WouldBlock
                    || e.kind() == std::io::ErrorKind::TimedOut => {}
            Err(e) => panic!("raw tls read: {e}"),
        }
        while sess.wants_write() {
            sess.write_tls(&mut stream).expect("raw tls write");
        }
    }
    assert!(
        !sess.is_handshaking(),
        "raw dialer TLS handshake must complete"
    );
    // v8：加密通道内需二次 identity（默认与首次相同；用例可注入畸形/不一致的二次 identity）。
    let second = second_identity.unwrap_or(ident.as_str());
    assert!(raw_send(&mut stream, &mut sess, second.as_bytes()));
    (stream, sess)
}

/// 写入并在链路已断时返回 false（供「故意撑爆链路」的用例使用）。
fn raw_send(
    stream: &mut std::net::TcpStream,
    sess: &mut kdc_native::tls::TlsSession,
    data: &[u8],
) -> bool {
    let mut off = 0;
    while off < data.len() {
        match sess.writer_write(&data[off..]) {
            Ok(0) => return false,
            Ok(n) => off += n,
            Err(_) => return false,
        }
        while sess.wants_write() {
            if sess.write_tls(stream).is_err() {
                return false;
            }
        }
    }
    true
}

/// 契约 103：重复启动必须派 `ALREADY_STARTED` 事件并返回 false。
#[test]
fn duplicate_start_reports_already_started() {
    let events = Events::new();
    let cfg = config('z', "dup-stack", 18090, 19190, "/tmp/kdc-rust-e2e-dup");
    assert!(
        kdc_native::stack::start_global_with(cfg.clone(), Default::default(), None),
        "first start should succeed"
    );
    assert!(
        !kdc_native::stack::start_global_with(cfg, Default::default(), None),
        "second start must be rejected"
    );
    let err = events
        .wait(Duration::from_secs(2), |e| {
            e.event_type == EventType::Error && e.error_code == kdc_native::errors::ALREADY_STARTED
        })
        .expect("duplicate start must report ALREADY_STARTED(103)");
    assert!(
        err.error_message.contains("already"),
        "unexpected message: {}",
        err.error_message
    );
    kdc_native::stack::stop_global();
}

/// D1：未配对设备发起 payload 请求 ⇒ 202 + FatalLink（断链）。
#[test]
fn untrusted_payload_request_closes_link() {
    let events = Events::new();
    let a_id = device_id('m');
    let b_id = device_id('n');
    let _ = std::fs::remove_dir_all("/tmp/kdc-rust-e2e-ut-a");
    let _ = std::fs::remove_dir_all("/tmp/kdc-rust-e2e-ut-b");
    let a = Stack::start(config(
        'm',
        "untrusted-a",
        18092,
        19192,
        "/tmp/kdc-rust-e2e-ut-a",
    ))
    .expect("start a");
    let b = Stack::start(config(
        'n',
        "untrusted-b",
        18093,
        19193,
        "/tmp/kdc-rust-e2e-ut-b",
    ))
    .expect("start b");
    assert!(a.connect_to_peer("127.0.0.1".to_owned(), b.bound_tcp_port()));
    assert!(
        events
            .wait(Duration::from_secs(10), |e| {
                e.event_type == EventType::Connected && e.device_id == a_id
            })
            .is_some(),
        "未钉扎也应能连接（连通性 ≠ 配对）"
    );

    let src = "/tmp/kdc-rust-e2e-ut-src.bin";
    std::fs::write(src, b"untrusted-payload").unwrap();
    let id = a.send_payload(
        &b_id,
        "kdeconnect.share.request",
        "{\"filename\":\"ut.bin\"}",
        src,
    );
    assert_ne!(id, 0, "sendPayload should allocate a transfer id");

    let err = events
        .wait(Duration::from_secs(10), |e| {
            e.event_type == EventType::Error
                && e.error_code == kdc_native::errors::PROTOCOL_VIOLATION
                && e.error_message.contains("not paired/trusted")
        })
        .expect("untrusted payload must report PROTOCOL_VIOLATION(202)");
    assert_eq!(err.device_id, a_id);
    assert!(
        events
            .wait(Duration::from_secs(10), |e| {
                e.event_type == EventType::Disconnected && e.device_id == b_id
            })
            .is_some(),
        "FatalLink ⇒ 未配对 payload 请求必须断链（A 侧应收到 disconnected）"
    );
    a.stop();
    b.stop();
}

/// D3：非法 JSON ⇒ 104 BAD_JSON（DropPacket），链路保持可用。
#[test]
fn bad_json_is_dropped_without_closing_link() {
    let events = Events::new();
    let raw_id = device_id('p');
    let b = Stack::start(config(
        'q',
        "raw-target-json",
        18094,
        19194,
        "/tmp/kdc-rust-e2e-raw-b",
    ))
    .expect("start b");
    let (mut stream, mut sess) = raw_dialer(b.bound_tcp_port(), 'p');
    assert!(
        events
            .wait(Duration::from_secs(10), |e| {
                e.event_type == EventType::PairingRequest && e.device_id == raw_id
            })
            .is_some(),
        "raw dialer identity should reach the stack"
    );

    assert!(raw_send(&mut stream, &mut sess, b"{not-json}\n"));
    let err = events
        .wait(Duration::from_secs(5), |e| {
            e.event_type == EventType::Error
                && e.device_id == raw_id
                && e.error_code == kdc_native::errors::BAD_JSON
        })
        .expect("invalid JSON must report BAD_JSON(104)");
    assert_eq!(err.device_id, raw_id);

    // DropPacket ⇒ 链路继续：未配对对端可发的 `kdeconnect.pair` 必须照常派发
    // （P0-1 之后 ping 等非 identity/pair 包会被拒并断链，见 unpaired_non_pair_packet_is_rejected）。
    let pair = "{\"id\":2,\"type\":\"kdeconnect.pair\",\"body\":{\"pair\":false}}\n";
    assert!(raw_send(&mut stream, &mut sess, pair.as_bytes()));
    assert!(
        events
            .wait(Duration::from_secs(5), |e| {
                e.event_type == EventType::PacketReceived
                    && e.device_id == raw_id
                    && e.packet == pair
            })
            .is_some(),
        "link must survive a bad JSON frame"
    );
    assert!(
        events
            .wait(Duration::from_secs(1), |e| {
                e.event_type == EventType::Disconnected && e.device_id == raw_id
            })
            .is_none(),
        "DropPacket must not close the link"
    );
    b.stop();
}

/// D2：加密通道内单帧超长 ⇒ 203 + FatalLink（与明文 identity 超长路径一致）。
#[test]
fn oversize_frame_reports_line_too_long() {
    let events = Events::new();
    let raw_id = device_id('r');
    let b = Stack::start(config(
        's',
        "raw-target-oversize",
        18095,
        19195,
        "/tmp/kdc-rust-e2e-ov-b",
    ))
    .expect("start b");
    let (mut stream, mut sess) = raw_dialer(b.bound_tcp_port(), 'r');
    assert!(
        events
            .wait(Duration::from_secs(10), |e| {
                e.event_type == EventType::PairingRequest && e.device_id == raw_id
            })
            .is_some(),
        "raw dialer identity should reach the stack"
    );

    // 填充一条不含 '\n' 的超长帧（> MAX_PACKET_SIZE）。
    let chunk = vec![b'x'; 1024 * 1024];
    let mut sent = 0usize;
    while sent <= kdc_native::limits::MAX_PACKET_SIZE {
        if !raw_send(&mut stream, &mut sess, &chunk) {
            break; // 对端已按 FatalLink 断链
        }
        sent += chunk.len();
    }
    assert!(
        sent > kdc_native::limits::MAX_PACKET_SIZE,
        "test must feed more than one max frame (sent={sent})"
    );
    let err = events
        .wait(Duration::from_secs(20), |e| {
            e.event_type == EventType::Error
                && e.device_id == raw_id
                && e.error_code == kdc_native::errors::LINE_TOO_LONG
        })
        .expect("oversize frame must report LINE_TOO_LONG(203)");
    assert_eq!(err.device_id, raw_id);
    assert!(
        events
            .wait(Duration::from_secs(5), |e| {
                e.event_type == EventType::Disconnected && e.device_id == raw_id
            })
            .is_some(),
        "FatalLink ⇒ 超长帧必须断链"
    );
    b.stop();
}

/// v8 一致性：加密通道内的**二次 identity 改 deviceId** ⇒ 204 IDENTITY_INVALID + 断链。
#[test]
fn second_identity_device_id_change_is_fatal() {
    let events = Events::new();
    let raw_id = device_id('v');
    let other_id = device_id('w');
    let b = Stack::start(config(
        'u',
        "raw-target-second-id",
        18096,
        19196,
        "/tmp/kdc-rust-e2e-second-id",
    ))
    .expect("start b");

    let second = kdc_native::packet::build_identity(&other_id, "evil", "phone", 1716, &[], &[]);
    let (_stream, _sess) = raw_dialer_with_second(b.bound_tcp_port(), 'v', Some(&second));

    let err = events
        .wait(Duration::from_secs(10), |e| {
            e.event_type == EventType::Error
                && e.device_id == other_id
                && e.error_code == kdc_native::errors::IDENTITY_INVALID
        })
        .expect("二次 identity 改 deviceId 必须报 IDENTITY_INVALID(204)");
    assert!(
        err.error_message.contains("deviceId"),
        "错误消息应指向 deviceId：{}",
        err.error_message
    );
    // 首次身份（raw_id）不得被替换成 other_id：链路必须断开且不得留下 connected(other_id)
    assert!(
        events
            .wait(Duration::from_secs(5), |e| {
                e.event_type == EventType::Disconnected && e.device_id == raw_id
            })
            .is_some(),
        "身份变更必须断链（首次身份侧应收到 disconnected）"
    );
    b.stop();
}

/// v8 一致性：加密通道内的**二次 identity 改 protocolVersion** ⇒ 204 + 断链。
#[test]
fn second_identity_protocol_version_change_is_fatal() {
    let events = Events::new();
    let raw_id = device_id('x');
    let b = Stack::start(config(
        'y',
        "raw-target-second-ver",
        18097,
        19197,
        "/tmp/kdc-rust-e2e-second-ver",
    ))
    .expect("start b");

    let second = format!(
        "{{\"id\":2,\"type\":\"kdeconnect.identity\",\"body\":{{\"deviceId\":\"{raw_id}\",\"deviceName\":\"raw\",\"deviceType\":\"phone\",\"protocolVersion\":7,\"incoming\":[],\"outgoing\":[],\"tcpPort\":1716}}}}\n"
    );
    let (_stream, _sess) = raw_dialer_with_second(b.bound_tcp_port(), 'x', Some(&second));

    let err = events
        .wait(Duration::from_secs(10), |e| {
            e.event_type == EventType::Error
                && e.device_id == raw_id
                && e.error_code == kdc_native::errors::IDENTITY_INVALID
        })
        .expect("二次 identity 改 protocolVersion 必须报 IDENTITY_INVALID(204)");
    assert!(
        err.error_message.contains("protocolVersion"),
        "错误消息应指向 protocolVersion：{}",
        err.error_message
    );
    assert!(
        events
            .wait(Duration::from_secs(5), |e| {
                e.event_type == EventType::Disconnected && e.device_id == raw_id
            })
            .is_some(),
        "版本变更必须断链"
    );
    b.stop();
}

/// P0-1（MSG262）：**未配对设备发非 identity/pair 包** ⇒ 202 + 断链（不得静默路由到插件）。
#[test]
fn unpaired_non_pair_packet_is_rejected() {
    let events = Events::new();
    let raw_id = device_id('J');
    let b = Stack::start(config(
        'L',
        "raw-target-unpaired",
        18098,
        19198,
        "/tmp/kdc-rust-e2e-unpaired",
    ))
    .expect("start b");
    let (mut stream, mut sess) = raw_dialer(b.bound_tcp_port(), 'J');
    assert!(
        events
            .wait(Duration::from_secs(10), |e| {
                e.event_type == EventType::PairingRequest && e.device_id == raw_id
            })
            .is_some(),
        "raw dialer identity should reach the stack"
    );

    let ping = "{\"id\":9,\"type\":\"kdeconnect.ping\",\"body\":{}}\n";
    assert!(raw_send(&mut stream, &mut sess, ping.as_bytes()));

    let err = events
        .wait(Duration::from_secs(10), |e| {
            e.event_type == EventType::Error
                && e.device_id == raw_id
                && e.error_code == kdc_native::errors::PROTOCOL_VIOLATION
        })
        .expect("未配对发 ping 必须报 PROTOCOL_VIOLATION(202)");
    assert!(
        err.error_message.contains("unpaired"),
        "错误消息应指明未配对：{}",
        err.error_message
    );
    // 不得派发到插件（identity 帧本身仍会走 packetReceived，这里只看 mid ping）
    assert!(
        events
            .wait(Duration::from_secs(1), |e| {
                e.event_type == EventType::PacketReceived
                    && e.device_id == raw_id
                    && e.packet.contains("\"type\":\"kdeconnect.ping\"")
            })
            .is_none(),
        "未配对包不得静默路由到插件"
    );
    assert!(
        events
            .wait(Duration::from_secs(5), |e| {
                e.event_type == EventType::Disconnected && e.device_id == raw_id
            })
            .is_some(),
        "未配对违规包必须断链"
    );
    b.stop();
}

/// 2026-12-06 实测回归：未配对设备**发出**非 pair 包 ⇒ KDE 桌面 `Device::privateReceivedPacket`
/// 会 `unpair()` 并回 `pair:false`（实测 8 个插件包 → 8 次解除配对）。本侧发送门禁必须拒绝。
#[test]
fn unpaired_stack_blocks_non_pair_send() {
    let events = Events::new();
    let a = Stack::start(config(
        'j',
        "send-guard-a",
        18140,
        19240,
        "/tmp/kdc-rust-e2e-guard-a",
    ))
    .expect("start a");
    let b = Stack::start(config(
        'k',
        "send-guard-b",
        18141,
        19241,
        "/tmp/kdc-rust-e2e-guard-b",
    ))
    .expect("start b");
    let a_id = device_id('j');
    let b_id = device_id('k');
    assert!(a.connect_to_peer("127.0.0.1".to_owned(), b.bound_tcp_port()));
    assert!(
        events
            .wait(Duration::from_secs(10), |e| {
                e.event_type == EventType::Connected && e.device_id == b_id
            })
            .is_some(),
        "A 应连上 B"
    );

    assert!(
        !a.send_packet(
            &b_id,
            "{\"id\":9,\"type\":\"kdeconnect.ping\",\"body\":{}}\n"
        ),
        "未配对发 ping 必须被本侧拒绝"
    );
    assert!(
        a.send_packet(
            &b_id,
            "{\"id\":10,\"type\":\"kdeconnect.pair\",\"body\":{\"pair\":false}}\n"
        ),
        "pair 帧必须放行"
    );
    assert!(
        events
            .wait(Duration::from_secs(5), |e| {
                e.event_type == EventType::PacketReceived
                    && e.device_id == a_id
                    && e.packet.contains("\"type\":\"kdeconnect.pair\"")
            })
            .is_some(),
        "pair 帧应到达对端"
    );
    assert!(
        events
            .wait(Duration::from_millis(500), |e| {
                e.event_type == EventType::PacketReceived
                    && e.device_id == a_id
                    && e.packet.contains("\"type\":\"kdeconnect.ping\"")
            })
            .is_none(),
        "被拒绝的 ping 不得到达对端"
    );
    a.stop();
    b.stop();
}

/// 配对接受的信任必须**原子化**：对端在确认帧后立刻发插件包，不得撞「未配对」门禁（E202）；
/// 收到 `pair:false` 必须立刻清本侧信任（否则对端反复 unpair，实测 8 连）。
#[test]
fn pair_acceptance_trusts_atomically_and_unpair_clears() {
    let events = Events::new();
    let a = Stack::start(config(
        'i',
        "pair-sync-a",
        18142,
        19242,
        "/tmp/kdc-rust-e2e-pairsync-a",
    ))
    .expect("start a");
    let b = Stack::start(config(
        'l',
        "pair-sync-b",
        18143,
        19243,
        "/tmp/kdc-rust-e2e-pairsync-b",
    ))
    .expect("start b");
    let a_id = device_id('i');
    let b_id = device_id('l');
    assert!(a.connect_to_peer("127.0.0.1".to_owned(), b.bound_tcp_port()));
    assert!(
        events
            .wait(Duration::from_secs(10), |e| {
                e.event_type == EventType::Connected && e.device_id == b_id
            })
            .is_some(),
        "A 应连上 B"
    );

    assert!(a.request_pair(&b_id, 1_700_000_000), "发起配对应成功");
    assert!(b.accept_pair(&a_id), "B 接受配对应成功");
    // 接受方在 accept 当刻即信任对端：紧接着发的插件包必须放行。
    assert!(
        b.send_packet(
            &a_id,
            "{\"id\":2,\"type\":\"kdeconnect.battery\",\"body\":{}}\n"
        ),
        "接受方应已信任对端"
    );
    // 真实竞态：接受帧之后**紧接**插件包（同一连接顺序）⇒ 请求方必须先处理接受并信任，再放行插件包。
    assert!(
        events
            .wait(Duration::from_secs(5), |e| {
                e.event_type == EventType::PacketReceived
                    && e.device_id == b_id
                    && e.packet.contains("\"type\":\"kdeconnect.battery\"")
            })
            .is_some(),
        "插件包应到达（不得被未配对门禁误杀）"
    );
    // 请求方此时已因接受帧而信任（此前被发送门禁拦住）。
    assert!(
        a.send_packet(
            &b_id,
            "{\"id\":3,\"type\":\"kdeconnect.ping\",\"body\":{}}\n"
        ),
        "请求方收到接受后应立即信任"
    );
    assert!(
        events
            .wait(Duration::from_millis(300), |e| {
                e.event_type == EventType::Error
                    && e.error_code == kdc_native::errors::PROTOCOL_VIOLATION
                    && (e.device_id == a_id || e.device_id == b_id)
            })
            .is_none(),
        "配对完成后不得因插件包报未配对违规"
    );

    // 对端解除配对 ⇒ 本侧信任立即失效（后续发送被门禁拒绝）。
    assert!(a.unpair(&b_id));
    assert!(
        events
            .wait(Duration::from_secs(5), |e| {
                e.event_type == EventType::PacketReceived
                    && e.device_id == a_id
                    && e.packet.contains("\"pair\":false")
            })
            .is_some(),
        "B 应收到 pair:false"
    );
    assert!(
        !b.send_packet(
            &a_id,
            "{\"id\":4,\"type\":\"kdeconnect.ping\",\"body\":{}}\n"
        ),
        "收到 pair:false 后必须不再信任对端"
    );
    assert!(!a.send_packet(
        &b_id,
        "{\"id\":5,\"type\":\"kdeconnect.ping\",\"body\":{}}\n"
    ));
    a.stop();
    b.stop();
}

/// P0-2（MSG262）：线程 panic ⇒ 501 ENGINE_PANIC + 连接清理（进程不受影响）。
#[test]
fn thread_panic_is_reported_and_cleanup_runs() {
    let events = Events::new();
    let dialer_id = device_id('K');
    let b = Stack::start(config(
        'M',
        "panic-target",
        18099,
        19199,
        "/tmp/kdc-rust-e2e-panic",
    ))
    .expect("start b");

    kdc_native::panic_guard::panic_on_identity_of_for_test(&dialer_id);
    let (_stream, _sess) = raw_dialer(b.bound_tcp_port(), 'K');

    let err = events
        .wait(Duration::from_secs(10), |e| {
            e.event_type == EventType::Error && e.error_code == kdc_native::errors::ENGINE_PANIC
        })
        .expect("线程 panic 必须派发 ENGINE_PANIC(501)");
    assert!(
        err.error_message.contains("panic"),
        "错误消息应含 panic 与线程名：{}",
        err.error_message
    );
    assert!(
        events
            .wait(Duration::from_secs(5), |e| {
                e.event_type == EventType::Disconnected && e.device_id == dialer_id
            })
            .is_some(),
        "panic 后必须清理连接（派发 disconnected）"
    );
    b.stop();
}

// ---------------------------------------------------------------------------
// 阶段 B · B-2：配对 / 设备名原语（native 侧构造协议帧）
// ---------------------------------------------------------------------------

/// 配对原语发出的帧必须符合上游 `kdeconnect.pair` schema（`pair` 布尔；`timestamp` 仅**发起**时带）。
#[test]
fn pair_primitives_send_schema_conformant_frames() {
    let events = Events::new();
    let a_id = device_id('N');
    let b_id = device_id('P');
    let a = Stack::start(config(
        'N',
        "pair-a",
        18100,
        19200,
        "/tmp/kdc-rust-e2e-pair-a",
    ))
    .expect("start a");
    let b = Stack::start(config(
        'P',
        "pair-b",
        18101,
        19201,
        "/tmp/kdc-rust-e2e-pair-b",
    ))
    .expect("start b");
    assert!(a.connect_to_peer("127.0.0.1".to_owned(), b.bound_tcp_port()));
    assert!(
        events
            .wait(Duration::from_secs(10), |e| {
                e.event_type == EventType::Connected && e.device_id == b_id
            })
            .is_some(),
        "A 应连上 B"
    );

    // ① 发起：pair=true + **调用方给定的** timestamp（MSG273 §2：验证码与会话 ts 必须一致）
    const SESSION_TS: i64 = 1_762_000_000;
    assert!(a.request_pair(&b_id, SESSION_TS), "requestPair 应发送成功");
    let req = events
        .wait(Duration::from_secs(5), |e| {
            e.event_type == EventType::PacketReceived
                && e.device_id == a_id
                && e.packet.contains("kdeconnect.pair")
                && e.packet.contains("\"pair\":true")
        })
        .expect("B 应收到发起帧");
    let body: serde_json::Value = serde_json::from_str(req.packet.trim()).expect("合法 JSON");
    assert_eq!(body["type"], "kdeconnect.pair");
    assert_eq!(body["body"]["pair"], true);
    assert_eq!(
        body["body"]["timestamp"].as_i64(),
        Some(SESSION_TS),
        "发起帧必须原样使用调用方的会话 timestamp（否则两端验证码不一致）"
    );

    // ② 接受：pair=true 且**不带** timestamp（schema：仅发起时必需）
    assert!(a.accept_pair(&b_id));
    assert!(
        events
            .wait(Duration::from_secs(5), |e| {
                e.event_type == EventType::PacketReceived
                    && e.device_id == a_id
                    && e.packet.contains("\"pair\":true")
                    && !e.packet.contains("timestamp")
            })
            .is_some(),
        "接受帧不应带 timestamp"
    );

    // ③ 拒绝：pair=false
    assert!(a.reject_pair(&b_id));
    assert!(
        events
            .wait(Duration::from_secs(5), |e| {
                e.event_type == EventType::PacketReceived
                    && e.device_id == a_id
                    && e.packet.contains("\"pair\":false")
            })
            .is_some(),
        "拒绝帧应为 pair=false"
    );
    a.stop();
    b.stop();
}

/// `unpair` = 发 `pair:false` **且**清本侧信任（之后对端发 payload 必被拒）。
#[test]
fn unpair_sends_false_and_clears_trust() {
    let events = Events::new();
    let a_id = device_id('Q');
    let b_id = device_id('R');
    let a = Stack::start(config(
        'Q',
        "unpair-a",
        18102,
        19202,
        "/tmp/kdc-rust-e2e-unpair-a",
    ))
    .expect("start a");
    let b = Stack::start(config(
        'R',
        "unpair-b",
        18103,
        19203,
        "/tmp/kdc-rust-e2e-unpair-b",
    ))
    .expect("start b");
    assert!(a.connect_to_peer("127.0.0.1".to_owned(), b.bound_tcp_port()));
    assert!(
        events
            .wait(Duration::from_secs(10), |e| {
                e.event_type == EventType::Connected && e.device_id == b_id
            })
            .is_some(),
        "A 应连上 B"
    );
    // 先互设信任（等价于「已配对」）
    let peer_of_a = a.get_peer_certificate(&b_id);
    let peer_of_b = b.get_peer_certificate(&a_id);
    a.set_trusted_certificate(&b_id, &peer_of_a);
    b.set_trusted_certificate(&a_id, &peer_of_b);

    assert!(a.unpair(&b_id), "unpair 应发出 pair:false");
    assert!(
        events
            .wait(Duration::from_secs(5), |e| {
                e.event_type == EventType::PacketReceived
                    && e.device_id == a_id
                    && e.packet.contains("\"pair\":false")
            })
            .is_some(),
        "B 应收到 pair=false"
    );

    // 信任已清除：B 发 payload ⇒ A 侧按「未配对」拒绝（202）并断链
    let src = "/tmp/kdc-rust-e2e-unpair-src.bin";
    std::fs::write(src, vec![7u8; 4096]).unwrap();
    let id = b.send_payload(
        &a_id,
        "kdeconnect.share.request",
        "{\"filename\":\"x.bin\"}",
        src,
    );
    assert_ne!(id, 0, "sendPayload 应分配 transfer id");
    let err = events
        .wait(Duration::from_secs(10), |e| {
            e.event_type == EventType::Error
                && e.device_id == b_id
                && e.error_code == kdc_native::errors::PROTOCOL_VIOLATION
        })
        .expect("unpair 后 A 必须拒绝来自 B 的 payload（202）");
    assert!(
        err.error_message.contains("not paired/trusted"),
        "错误消息应指向未配对：{}",
        err.error_message
    );
    a.stop();
    b.stop();
}

/// `setDeviceName` 立即向已连接对端重发 identity（对端看到新名字）。
#[test]
fn set_device_name_resends_identity_to_peers() {
    let events = Events::new();
    let a_id = device_id('S');
    let b_id = device_id('T');
    let a = Stack::start(config(
        'S',
        "rename-a",
        18104,
        19204,
        "/tmp/kdc-rust-e2e-rename-a",
    ))
    .expect("start a");
    let b = Stack::start(config(
        'T',
        "rename-b",
        18105,
        19205,
        "/tmp/kdc-rust-e2e-rename-b",
    ))
    .expect("start b");
    assert!(a.connect_to_peer("127.0.0.1".to_owned(), b.bound_tcp_port()));
    assert!(
        events
            .wait(Duration::from_secs(10), |e| {
                e.event_type == EventType::Connected && e.device_id == b_id
            })
            .is_some(),
        "A 应连上 B"
    );

    assert!(a.set_device_name("Harmony Renamed"));
    assert!(
        events
            .wait(Duration::from_secs(5), |e| {
                e.event_type == EventType::PacketReceived
                    && e.device_id == a_id
                    && e.packet.contains("kdeconnect.identity")
                    && e.packet.contains("Harmony Renamed")
            })
            .is_some(),
        "对端应收到带新名字的 identity 帧"
    );
    a.stop();
    b.stop();
}

/// 等待 kind 通道里出现满足谓词的事件（kind 汇为进程级、异步投递 ⇒ 轮询）。
fn wait_kind(
    seen: &Arc<std::sync::Mutex<Vec<(i32, String)>>>,
    secs: u64,
    pred: impl Fn(i32, &str) -> bool,
) -> bool {
    let deadline = Instant::now() + Duration::from_secs(secs);
    loop {
        let hit = seen
            .lock()
            .map(|g| g.iter().any(|(k, j)| pred(*k, j.as_str())))
            .unwrap_or(false);
        if hit || Instant::now() > deadline {
            return hit;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
}

/// 阶段 B · B-1 依赖：kind 通道（`setOnEvent`）在**真实链路**上按冻结 `EventKind` 投递。
#[test]
fn kind_channel_emits_frozen_kinds_on_real_link() {
    use std::sync::{Arc, Mutex};
    let _sink_guard = KIND_SINK_LOCK.lock().unwrap_or_else(|e| e.into_inner());

    let seen: Arc<Mutex<Vec<(i32, String)>>> = Arc::new(Mutex::new(Vec::new()));
    let sink = seen.clone();
    events::set_kind_callback(Some(Arc::new(move |kind: i32, json: String| {
        if let Ok(mut guard) = sink.lock() {
            guard.push((kind, json));
        }
    })));

    let events_sink = Events::new();
    let a_id = device_id('U');
    let b_id = device_id('V');
    let a = Stack::start(config(
        'U',
        "kind-a",
        18106,
        19206,
        "/tmp/kdc-rust-e2e-kind-a",
    ))
    .expect("start a");
    let b = Stack::start(config(
        'V',
        "kind-b",
        18107,
        19207,
        "/tmp/kdc-rust-e2e-kind-b",
    ))
    .expect("start b");
    assert!(a.connect_to_peer("127.0.0.1".to_owned(), b.bound_tcp_port()));
    assert!(
        events_sink
            .wait(Duration::from_secs(10), |e| {
                e.event_type == EventType::Connected && e.device_id == b_id
            })
            .is_some(),
        "A 应连上 B"
    );
    // payload 门禁要求「已配对」⇒ 先互设信任（与主用例同口径）
    let peer_of_a = a.get_peer_certificate(&b_id);
    let peer_of_b = b.get_peer_certificate(&a_id);
    a.set_trusted_certificate(&b_id, &peer_of_a);
    b.set_trusted_certificate(&a_id, &peer_of_b);

    let ping = "{\"id\":1,\"type\":\"kdeconnect.ping\",\"body\":{}}\n";
    assert!(b.send_packet(&a_id, ping));

    // payload：走 10/13（12 是否出现取决于分片时序，不作硬断言）
    let src = "/tmp/kdc-rust-e2e-kind-src.bin";
    std::fs::write(src, vec![3u8; 256 * 1024]).unwrap();
    let id = a.send_payload(
        &b_id,
        "kdeconnect.share.request",
        "{\"filename\":\"kind.bin\"}",
        src,
    );
    assert_ne!(id, 0);
    assert!(
        events_sink
            .wait(Duration::from_secs(20), |e| {
                e.event_type == EventType::PayloadTransfer
                    && e.payload_state == "finished"
                    && !e.payload_direction_send
                    && e.device_id == a_id
            })
            .is_some(),
        "B 应完成接收"
    );

    let kinds: Vec<i32> = seen
        .lock()
        .map(|g| g.iter().map(|(k, _)| *k).collect())
        .unwrap_or_default();
    // CCR-3a 之后 connected/disconnected/error 也有 kind ⇒ 本链路至少应出现 15（Connected）
    for expected in [7, 9, 10, 13, 15] {
        assert!(
            kinds.contains(&expected),
            "kind {expected} 应出现，实际={kinds:?}"
        );
    }
    // json 形态：Packet(9) 的载荷应含 type=device 与 deviceId
    let packet_json = seen
        .lock()
        .ok()
        .and_then(|g| g.iter().find(|(k, _)| *k == 9).map(|(_, j)| j.clone()))
        .expect("应有 kind=9 的 json");
    let v: serde_json::Value = serde_json::from_str(&packet_json).expect("合法 JSON");
    assert_eq!(v["type"], "packetReceived");
    assert_eq!(v["deviceId"].as_str().map(str::len), Some(32));

    // CCR-3a 后缺口已消除；本用例只连一台设备（无发现流程）⇒ 不应出现 3/4
    assert!(
        !kinds.contains(&3) || !kinds.contains(&4),
        "本用例只连一台设备，不应出现 DeviceVisible/Gone：{kinds:?}"
    );

    // 16（Disconnected）：主动断开后应出现，json 带对端 deviceId（端到端证据）
    a.disconnect(&b_id);
    assert!(
        wait_kind(&seen, 5, |kind, json| kind == 16
            && json.contains("\"disconnected\"")
            && json.contains(&b_id)),
        "断开后应看到 kind 16（Disconnected）且带对端 id"
    );

    // 17（Error）：连一个关闭端口 ⇒ 301 PEER_NOT_CONNECTED，json 含 errorCode（端到端证据）
    assert!(a.connect_to_peer("127.0.0.1".to_owned(), 65533));
    assert!(
        wait_kind(&seen, 8, |kind, json| kind == 17
            && json.contains("\"errorCode\":301")),
        "连接关闭端口应产生 kind 17（Error）且 errorCode=301"
    );

    events::set_kind_callback(None);
    a.stop();
    b.stop();
}

// ---------------------------------------------------------------------------
// offer 模式（契约 `setAcceptMode("offer")` / `setAutoAcceptSec` / kind 11）
// ---------------------------------------------------------------------------

/// 建立一对已配对、已互设信任的栈（供 offer 用例复用）。
#[allow(clippy::too_many_arguments)]
fn paired_pair(
    a_ch: char,
    b_ch: char,
    a_tcp: u16,
    b_tcp: u16,
    a_udp: u16,
    b_udp: u16,
    a_spool: &str,
    b_spool: &str,
) -> (Arc<Stack>, Arc<Stack>, String, String, Events) {
    let events_sink = Events::new();
    let a_id = device_id(a_ch);
    let b_id = device_id(b_ch);
    let _ = std::fs::remove_dir_all(a_spool);
    let _ = std::fs::remove_dir_all(b_spool);
    let a = Stack::start(config(a_ch, "offer-a", a_tcp, a_udp, a_spool)).expect("start a");
    let b = Stack::start(config(b_ch, "offer-b", b_tcp, b_udp, b_spool)).expect("start b");
    assert!(a.connect_to_peer("127.0.0.1".to_owned(), b.bound_tcp_port()));
    assert!(
        events_sink
            .wait(Duration::from_secs(10), |e| {
                e.event_type == EventType::Connected && e.device_id == b_id
            })
            .is_some(),
        "A 应连上 B"
    );
    let peer_of_a = a.get_peer_certificate(&b_id);
    let peer_of_b = b.get_peer_certificate(&a_id);
    a.set_trusted_certificate(&b_id, &peer_of_a);
    b.set_trusted_certificate(&a_id, &peer_of_b);
    (a, b, a_id, b_id, events_sink)
}

fn install_kind_sink() -> Arc<Mutex<Vec<(i32, String)>>> {
    let seen: Arc<Mutex<Vec<(i32, String)>>> = Arc::new(Mutex::new(Vec::new()));
    let sink = seen.clone();
    events::set_kind_callback(Some(Arc::new(move |kind: i32, json: String| {
        if let Ok(mut guard) = sink.lock() {
            guard.push((kind, json));
        }
    })));
    seen
}

fn offer_tid_for_file(seen: &Arc<Mutex<Vec<(i32, String)>>>, file_name: &str) -> u64 {
    let json = seen
        .lock()
        .unwrap()
        .iter()
        .find(|(k, j)| *k == 11 && j.contains(file_name))
        .map(|(_, j)| j.clone())
        .expect("应已收到 TransferOffer(11)");
    let v: serde_json::Value = serde_json::from_str(&json).expect("offer json 合法");
    assert_eq!(v["payloadState"], "offer");
    assert_eq!(v["payloadDirection"], "receive");
    v["payloadTransferId"].as_u64().expect("payloadTransferId")
}

#[test]
fn offer_mode_accept_keeps_to_dest() {
    let _sink_guard = KIND_SINK_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let seen = install_kind_sink();
    let (a, b, a_id, _b_id, _events_sink) = paired_pair(
        'W',
        'X',
        18120,
        18121,
        19220,
        19221,
        "/tmp/kdc-rust-e2e-offer-a",
        "/tmp/kdc-rust-e2e-offer-b",
    );

    assert!(a.set_accept_mode("offer"), "offer 模式应可用");
    assert!(a.set_auto_accept_sec(60), "超时应可调（测试内不触发）");
    assert!(!a.set_accept_mode("bogus"), "非法模式应拒绝");

    let src = "/tmp/kdc-rust-e2e-offer-src.bin";
    let dest = "/tmp/kdc-rust-e2e-offer-dst.bin";
    let _ = std::fs::remove_file(dest);
    std::fs::write(src, vec![7u8; 128 * 1024]).unwrap();
    let sent = b.send_payload(
        &a_id,
        "kdeconnect.share.request",
        "{\"filename\":\"offer.bin\"}",
        src,
    );
    assert_ne!(sent, 0, "B 应能发起发送");

    assert!(
        wait_kind(&seen, 10, |k, j| k == 11 && j.contains("offer.bin")),
        "A 应先派 TransferOffer(11)（而不是直接 started）"
    );
    let tid = offer_tid_for_file(&seen, "offer.bin");
    let tid_key = format!("\"payloadTransferId\":{tid}");
    assert!(
        !seen
            .lock()
            .unwrap()
            .iter()
            .any(|(k, j)| (*k == 10 || *k == 13) && j.contains(&tid_key)),
        "接受前不得出现 started/done（offer 应先待决）"
    );

    assert!(a.keep_payload(tid, dest), "接受 offer 应成功");
    assert!(
        wait_kind(&seen, 15, |k, j| k == 13
            && j.contains("\"payloadState\":\"finished\"")
            && j.contains(&tid_key)
            && j.contains(dest)),
        "收完 finished 事件应直接带 dest 路径"
    );
    assert_eq!(std::fs::read(dest).unwrap().len(), 128 * 1024);

    events::set_kind_callback(None);
    a.stop();
    b.stop();
}

#[test]
fn offer_mode_reject_emits_cancelled_without_file() {
    let _sink_guard = KIND_SINK_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let seen = install_kind_sink();
    let (a, b, a_id, _b_id, _events_sink) = paired_pair(
        'Y',
        'Z',
        18122,
        18123,
        19222,
        19223,
        "/tmp/kdc-rust-e2e-offer2-a",
        "/tmp/kdc-rust-e2e-offer2-b",
    );
    assert!(a.set_accept_mode("offer"));
    assert!(a.set_auto_accept_sec(60));

    let src = "/tmp/kdc-rust-e2e-offer2-src.bin";
    std::fs::write(src, vec![9u8; 32 * 1024]).unwrap();
    assert_ne!(
        b.send_payload(
            &a_id,
            "kdeconnect.share.request",
            "{\"filename\":\"reject.bin\"}",
            src,
        ),
        0
    );
    assert!(
        wait_kind(&seen, 10, |k, j| k == 11 && j.contains("reject.bin")),
        "应收到 TransferOffer(11)"
    );
    let tid = offer_tid_for_file(&seen, "reject.bin");
    let tid_key = format!("\"payloadTransferId\":{tid}");

    assert!(a.discard_payload(tid), "拒绝 offer 应成功");
    assert!(
        wait_kind(&seen, 10, |k, j| k == 13
            && j.contains("\"payloadState\":\"cancelled\"")
            && j.contains(&tid_key)),
        "拒绝后应派 TransferDone(cancelled)"
    );
    assert!(
        !std::path::Path::new(&format!(
            "{}/payload_{tid}.bin",
            "/tmp/kdc-rust-e2e-offer2-a"
        ))
        .exists(),
        "拒绝的 offer 不得留下 spool 文件"
    );

    events::set_kind_callback(None);
    a.stop();
    b.stop();
}

#[test]
fn offer_mode_auto_accepts_after_timeout() {
    let _sink_guard = KIND_SINK_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let seen = install_kind_sink();
    let (a, b, a_id, _b_id, _events_sink) = paired_pair(
        'Q',
        'R',
        18124,
        18125,
        19224,
        19225,
        "/tmp/kdc-rust-e2e-offer3-a",
        "/tmp/kdc-rust-e2e-offer3-b",
    );
    assert!(a.set_accept_mode("offer"));
    assert!(a.set_auto_accept_sec(1));

    let src = "/tmp/kdc-rust-e2e-offer3-src.bin";
    std::fs::write(src, vec![5u8; 16 * 1024]).unwrap();
    assert_ne!(
        b.send_payload(
            &a_id,
            "kdeconnect.share.request",
            "{\"filename\":\"auto.bin\"}",
            src,
        ),
        0
    );
    assert!(
        wait_kind(&seen, 10, |k, j| k == 11 && j.contains("auto.bin")),
        "应收到 TransferOffer(11)"
    );
    let tid = offer_tid_for_file(&seen, "auto.bin");
    let tid_key = format!("\"payloadTransferId\":{tid}");
    // 不做任何决定 ⇒ 超时（1s）后自动接受并完成（落 spool）
    assert!(
        wait_kind(&seen, 20, |k, j| k == 13
            && j.contains("\"payloadState\":\"finished\"")
            && j.contains(&tid_key)),
        "超时后应自动接受并完成"
    );
    let finished_json = seen
        .lock()
        .unwrap()
        .iter()
        .find(|(k, j)| {
            *k == 13 && j.contains("\"payloadState\":\"finished\"") && j.contains(&tid_key)
        })
        .map(|(_, j)| j.clone())
        .expect("finished json");
    let v: serde_json::Value = serde_json::from_str(&finished_json).unwrap();
    let path = v["payloadFilePath"].as_str().expect("payloadFilePath");
    assert!(
        std::path::Path::new(path).exists(),
        "自动接受的完成文件应落 spool"
    );

    events::set_kind_callback(None);
    a.stop();
    b.stop();
}

#[test]
fn network_changed_rebroadcasts_presence() {
    // 契约 `networkChanged`：网络切换后立即重广播（广播地址每次发送时重新枚举接口）。
    let events_sink = Events::new();
    // 发现要求双方监听同一 UDP 端口（生产恒 1716；host 测试靠 SO_REUSEADDR 共享）。
    let a = Stack::start(config(
        'M',
        "net-a",
        18130,
        19230,
        "/tmp/kdc-rust-e2e-net-a",
    ))
    .expect("start a");
    let b = Stack::start(config(
        'N',
        "net-b",
        18131,
        19230,
        "/tmp/kdc-rust-e2e-net-b",
    ))
    .expect("start b");
    let a_id = device_id('M');

    // 先等到 B 自然发现 A（首轮广播）。
    assert!(
        events_sink
            .wait(Duration::from_secs(10), |e| {
                e.event_type == EventType::DeviceDiscovered && e.device_id == a_id
            })
            .is_some(),
        "B 应先自然发现 A"
    );
    // 越过发现去重窗（2s），再触发 networkChanged ⇒ 应立即在新接口重广播并被 B 重新发现。
    std::thread::sleep(Duration::from_millis(2_500));
    let before = events_sink
        .sink
        .lock()
        .map(|g| {
            g.iter()
                .filter(|e| e.event_type == EventType::DeviceDiscovered && e.device_id == a_id)
                .count()
        })
        .unwrap_or(0);
    let mark = events_sink.sink.lock().map(|g| g.len()).unwrap_or(0);
    a.network_changed();
    // 必须看到 **mark 之后** 的新事件（`Events::wait` 会命中旧事件，不能用于「新事件」判定）。
    let deadline = Instant::now() + Duration::from_secs(5);
    let mut fresh = false;
    while Instant::now() < deadline {
        fresh = events_sink
            .sink
            .lock()
            .map(|g| {
                g.get(mark..)
                    .map(|tail| {
                        tail.iter().any(|e| {
                            e.event_type == EventType::DeviceDiscovered && e.device_id == a_id
                        })
                    })
                    .unwrap_or(false)
            })
            .unwrap_or(false);
        if fresh {
            break;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    assert!(fresh, "networkChanged 后 B 应重新发现 A");
    let after = events_sink
        .sink
        .lock()
        .map(|g| {
            g.iter()
                .filter(|e| e.event_type == EventType::DeviceDiscovered && e.device_id == a_id)
                .count()
        })
        .unwrap_or(0);
    assert!(after > before, "networkChanged 应产生新的 DeviceDiscovered");

    a.stop();
    b.stop();
}

/// MSG287 N2：发现回拨——已建链（A↔C）时不重播，但收到新对端 B 的 identity 必须回拨建链；
/// 已建链设备（C）的 identity 不得触发重复建链。
#[test]
fn discovery_dialback_connects_new_peer_without_touching_existing_link() {
    let _sink_guard = KIND_SINK_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let (a, c, a_id, c_id, events) = paired_pair(
        'o',
        't',
        18144,
        18145,
        19244,
        19245,
        "/tmp/kdc-rust-e2e-disc-a",
        "/tmp/kdc-rust-e2e-disc-c",
    );
    let b = Stack::start(config(
        'A',
        "disc-b",
        18146,
        19246,
        "/tmp/kdc-rust-e2e-disc-b",
    ))
    .expect("start b");
    let b_id = device_id('A');

    // 把 B 的 identity 单播给 A 的发现端口（等价于 B 启动广播被 A 收到；B 自己的广播发往 19246，
    // A 不会从该路径收到，故本用例只验证「收到 identity ⇒ 回拨」）。
    let sock = std::net::UdpSocket::bind("127.0.0.1:0").expect("udp sender");
    sock.send_to(b.shared.identity_frame().as_bytes(), ("127.0.0.1", 19244))
        .expect("send identity");

    assert!(
        events
            .wait(Duration::from_secs(10), |e| {
                e.event_type == EventType::Connected && e.device_id == b_id
            })
            .is_some(),
        "A 收到 B 的 identity 后应回拨并建链"
    );
    assert!(
        events
            .wait(Duration::from_millis(500), |e| {
                e.event_type == EventType::Disconnected && e.device_id == c_id
            })
            .is_none(),
        "回拨新对端不得打断已有链路（A↔C）"
    );
    assert!(
        a.shared.linked_devices().iter().any(|id| id == &c_id)
            && a.shared.linked_devices().iter().any(|id| id == &b_id),
        "A 应同时保有 C 与 B 两条链路: {:?}",
        a.shared.linked_devices()
    );

    // 已建链设备的 identity 再到达 ⇒ 不回拨（连接数不变）。
    let before = a.shared.conns.lock().map(|m| m.len()).unwrap_or(0);
    sock.send_to(c.shared.identity_frame().as_bytes(), ("127.0.0.1", 19244))
        .expect("send identity of linked peer");
    std::thread::sleep(Duration::from_millis(700));
    let after = a.shared.conns.lock().map(|m| m.len()).unwrap_or(0);
    assert_eq!(after, before, "已建链设备不得触发重复建链");

    a.stop();
    b.stop();
    c.stop();
    let _ = a_id;
}

/// KDE 26.12+：已知目标（发现回拨路径）的首包必须是连接包（含 targetDeviceId），
/// 否则桌面 `isValidConnectionPacket` 失败并直接 abort（Invalid connection packet received）。
#[test]
fn discovery_dialback_first_packet_is_connection_packet() {
    let _sink_guard = KIND_SINK_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("listener");
    let port = listener.local_addr().unwrap().port();
    let a = Stack::start(config(
        'B',
        "conn-pkt",
        18147,
        19247,
        "/tmp/kdc-rust-e2e-connpkt",
    ))
    .expect("start a");

    let fake_id = "C".repeat(32);
    let fake = kdc_native::packet::build_identity(&fake_id, "fake", "phone", port, &[], &[]);
    let udp = std::net::UdpSocket::bind("127.0.0.1:0").expect("udp");
    udp.send_to(fake.as_bytes(), ("127.0.0.1", 19247))
        .expect("send identity");

    // probe_then_dial 会先用 connect-and-close 探测端口 ⇒ 跳过无数据的探测连接，等真正的拨号。
    listener.set_nonblocking(false).ok();
    let deadline = Instant::now() + Duration::from_secs(10);
    let mut line = String::new();
    while Instant::now() < deadline && line.is_empty() {
        let (mut sock, _) = listener.accept().expect("A 应回拨（连接包）");
        sock.set_read_timeout(Some(Duration::from_millis(800))).ok();
        let mut buf = Vec::new();
        let mut chunk = [0u8; 4096];
        while !buf.contains(&b'\n') {
            match sock.read(&mut chunk) {
                Ok(0) => break,
                Ok(n) => buf.extend_from_slice(&chunk[..n]),
                Err(_) => break,
            }
        }
        line = String::from_utf8_lossy(&buf).to_string();
    }
    assert!(
        line.contains(&format!("\"targetDeviceId\":\"{fake_id}\"")),
        "首包必须是连接包（含 targetDeviceId）: {line}"
    );
    assert!(
        line.contains("\"targetProtocolVersion\":8"),
        "连接包需带 targetProtocolVersion: {line}"
    );
    a.stop();
}

/// 手动按 IP 且调用方已知 deviceId（记忆设备/重连）⇒ 首包即连接包。
#[test]
fn manual_connect_with_known_target_sends_connection_packet() {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("listener");
    let port = listener.local_addr().unwrap().port();
    let a = Stack::start(config(
        'D',
        "conn-target",
        18148,
        19248,
        "/tmp/kdc-rust-e2e-conn-target",
    ))
    .expect("start a");
    let fake_id = "E".repeat(32);
    assert!(a.connect_to_peer_targeted("127.0.0.1".to_owned(), port, fake_id.clone(), 8));
    let (mut sock, _) = listener.accept().expect("A 应发起连接");
    sock.set_read_timeout(Some(Duration::from_secs(5))).ok();
    let mut buf = Vec::new();
    let mut chunk = [0u8; 4096];
    while !buf.contains(&b'\n') {
        let n = sock.read(&mut chunk).expect("read first packet");
        if n == 0 {
            break;
        }
        buf.extend_from_slice(&chunk[..n]);
    }
    let line = String::from_utf8_lossy(&buf);
    assert!(
        line.contains(&format!("\"targetDeviceId\":\"{fake_id}\"")),
        "显式已知目标必须发连接包: {line}"
    );
    a.stop();
}

/// port==0 的探测路径（probe_then_dial）也必须携带显式目标字段。
#[test]
fn targeted_connect_probe_path_sends_connection_packet() {
    let listener = std::net::TcpListener::bind("127.0.0.1:1761").expect("1761 应空闲");
    let a = Stack::start(config(
        'F',
        "conn-probe",
        18149,
        19249,
        "/tmp/kdc-rust-e2e-conn-probe",
    ))
    .expect("start a");
    let fake_id = "G".repeat(32);
    // 探测路径按端口缓存/1716 起扫描；先登记缓存，确保拨到本用例的监听端口（避免扫到宿主桌面 1716）。
    a.shared.remember_port("127.0.0.1", 1761);
    assert!(a.connect_to_peer_targeted("127.0.0.1".to_owned(), 0, fake_id.clone(), 8));
    listener.set_nonblocking(true).ok();
    let deadline = Instant::now() + Duration::from_secs(10);
    let mut line = String::new();
    while Instant::now() < deadline && line.is_empty() {
        let mut sock = match listener.accept() {
            Ok((s, _)) => s,
            Err(_) => {
                std::thread::sleep(Duration::from_millis(50));
                continue;
            }
        };
        sock.set_read_timeout(Some(Duration::from_millis(800))).ok();
        let mut buf = Vec::new();
        let mut chunk = [0u8; 4096];
        while !buf.contains(&b'\n') {
            match sock.read(&mut chunk) {
                Ok(0) => break,
                Ok(n) => buf.extend_from_slice(&chunk[..n]),
                Err(_) => break,
            }
        }
        line = String::from_utf8_lossy(&buf).to_string();
    }
    assert!(
        line.contains(&format!("\"targetDeviceId\":\"{fake_id}\"")),
        "探测路径首包必须是连接包: {line}"
    );
    a.stop();
}
