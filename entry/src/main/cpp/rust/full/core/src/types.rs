// SPDX-FileCopyrightText: 2026 KDE Connect HarmonyOS contributors
// SPDX-License-Identifier: GPL-2.0-or-later
//! 跨模块共享的类型与协议常量。
//!
//! 常量的唯一事实源是 `kdeconnect-meta/schemas/` 与 `devdocs/CPP_GUIDE.md` §6；
//! 数值必须与三端实现（KDE / Android / 本仓 C++ 基线）一致，改一处要核对三处。

use std::sync::Arc;

// 常量的唯一定义在 `limits.rs`；这里重导出，保持既有 `crate::types::<CONST>` 路径可用。
pub use crate::limits::*;

/// 对端 identity 的公开字段（`kdeconnect.identity` 的 `body`）。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct DeviceInfo {
    pub device_id: String,
    pub device_name: String,
    pub device_type: String,
    pub host: String,
    pub tcp_port: u16,
    /// `protocolVersion`（缺失 → 0）；用于二次 identity 一致性校验。
    pub protocol_version: i32,
}

/// `start(config)` 的输入（与 `Index.d.ts` 的 `NetConfig` 对齐）。
#[derive(Debug, Clone, Default)]
pub struct NetConfig {
    pub device_id: String,
    pub device_name: String,
    pub device_type: String,
    pub cert_pem: String,
    pub key_pem: String,
    pub tcp_port: u16,
    /// 0 = 默认 `UDP_PORT`（host 测试注入非标准端口）。
    pub udp_port: u16,
    /// 空 = 设备默认 cacheDir 路径。
    pub spool_dir: String,
    /// 0 = `CONNECT_HANDSHAKE_TIMEOUT_MS`。
    pub connect_handshake_timeout_ms: u64,
    /// 0 = `TCP_PORT_MIN` / `TCP_PORT_MAX`。
    pub port_probe_min: u16,
    pub port_probe_max: u16,
}

/// TLS 角色约定（KDE 强制）：拨号方 = TLS server，被拨方 = TLS client。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum TlsRole {
    Server,
    #[default]
    Client,
}

impl TlsRole {
    pub fn as_str(self) -> &'static str {
        match self {
            TlsRole::Server => "server",
            TlsRole::Client => "client",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum ConnectionState {
    #[default]
    Idle,
    PlainIdentity,
    TlsHandshake,
    Encrypted,
    Closing,
    Closed,
}

/// 事件类型；下标顺序是 NAPI 契约的一部分（见 `napi_event_contract.h`）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum EventType {
    #[default]
    DeviceDiscovered,
    DeviceLost,
    Connected,
    Disconnected,
    PacketReceived,
    PairingRequest,
    Error,
    PayloadTransfer,
}

impl EventType {
    pub fn as_str(self) -> &'static str {
        match self {
            EventType::DeviceDiscovered => "deviceDiscovered",
            EventType::DeviceLost => "deviceLost",
            EventType::Connected => "connected",
            EventType::Disconnected => "disconnected",
            EventType::PacketReceived => "packetReceived",
            EventType::PairingRequest => "pairingRequest",
            EventType::Error => "error",
            EventType::PayloadTransfer => "payloadTransfer",
        }
    }
}

/// 事件对象是扁平结构：与字段无关的值留空（NAPI 侧转成 null）。
#[derive(Debug, Clone, Default)]
pub struct NetEvent {
    pub event_type: EventType,
    pub device_id: String,
    pub device_name: String,
    pub device_type: String,
    pub host: String,
    pub tcp_port: u16,
    pub role: TlsRole,
    pub packet: String,
    pub error_code: i32,
    pub error_message: String,
    pub payload_size: i64,
    pub payload_transfer_port: u16,
    pub payload_transfer_id: u64,
    pub payload_direction_send: bool,
    pub payload_state: String,
    pub payload_file_path: String,
    pub payload_file_name: String,
    pub payload_bytes_done: i64,
}

/// 事件的 JSON 形态（字段名与冻结契约/桥层 JS 对象一致；空字符串字段省略，与 NAPI 侧 `NetEventJs` 同口径）。
///
/// 供 `setOnEvent(kind, eventJson)` 的 kind 通道使用（阶段 B · B-1）。
pub fn net_event_json(ev: &NetEvent) -> String {
    use serde_json::{json, Map, Value};
    let mut obj = Map::new();
    let mut put = |k: &str, v: Value| {
        obj.insert(k.to_owned(), v);
    };
    put("type", json!(ev.event_type.as_str()));
    if !ev.device_id.is_empty() {
        put("deviceId", json!(ev.device_id));
    }
    if !ev.device_name.is_empty() {
        put("deviceName", json!(ev.device_name));
    }
    if !ev.device_type.is_empty() {
        put("deviceType", json!(ev.device_type));
    }
    if !ev.host.is_empty() {
        put("host", json!(ev.host));
    }
    put("tcpPort", json!(ev.tcp_port));
    if ev.event_type == EventType::Connected {
        put("role", json!(ev.role.as_str()));
    }
    if !ev.packet.is_empty() {
        put("packet", json!(ev.packet));
    }
    if ev.event_type == EventType::Error {
        put("errorCode", json!(ev.error_code));
        if !ev.error_message.is_empty() {
            put("errorMessage", json!(ev.error_message));
        }
    }
    if ev.event_type == EventType::PayloadTransfer {
        put(
            "payloadDirection",
            json!(if ev.payload_direction_send {
                "send"
            } else {
                "receive"
            }),
        );
        put("payloadState", json!(ev.payload_state));
        put("payloadTransferId", json!(ev.payload_transfer_id));
        put("payloadSize", json!(ev.payload_size));
        put("payloadBytesDone", json!(ev.payload_bytes_done));
        if !ev.payload_file_name.is_empty() {
            put("payloadFileName", json!(ev.payload_file_name));
        }
        if !ev.payload_file_path.is_empty() {
            put("payloadFilePath", json!(ev.payload_file_path));
        }
        // 与类型化通道（NetEventJs.error_code）对齐：payload 失败/取消原因必须可解码，
        // 否则 ArkTS `PayloadController` 的 errorCode 分支（如 code 7「未取件」）在 kind 通道上失效。
        if ev.error_code != 0 {
            put("errorCode", json!(ev.error_code));
        }
        if !ev.error_message.is_empty() {
            put("errorMessage", json!(ev.error_message));
        }
    }
    Value::Object(obj).to_string()
}

pub type EventCallback = Arc<dyn Fn(NetEvent) + Send + Sync + 'static>;

/// 用于日志/错误消息的 errno 文本。
pub fn errno_text(errno: i32) -> String {
    // SAFETY: `strerror` 返回进程内静态字符串，这里立即拷贝。
    unsafe {
        let ptr = libc::strerror(errno);
        if ptr.is_null() {
            return format!("errno {errno}");
        }
        std::ffi::CStr::from_ptr(ptr).to_string_lossy().into_owned()
    }
}
