//! Message bodies (PROTOCOL.md §4–5). Little-endian throughout.

use crate::wire::{ByteReader, ByteWriter};

pub struct Proto;
impl Proto {
    pub const PORT: u16 = 37920;
    pub const SERVICE_TYPE: &str = "_linka._tcp";
    pub const MAGIC: &[u8; 4] = b"LNKA";
    pub const SAS_INFO: &str = "linka/2 sas";
    pub const KEYS_INFO: &str = "linka/2 keys";
    pub const MAJOR: u16 = 1;

    pub const CH_CONTROL: u8 = 0;
    pub const CH_VIDEO: u8 = 1;
    pub const CH_CURSOR: u8 = 2;
    pub const CH_INPUT: u8 = 3;

    pub const T_HELLO_C: u8 = 0x01;
    pub const T_HELLO_H: u8 = 0x02;
    pub const T_AUTH_H: u8 = 0x03;
    pub const T_AUTH_C: u8 = 0x04;
    pub const T_AUTH_FAIL: u8 = 0x05;
    pub const T_SAS_OK: u8 = 0x06;
    pub const T_PAIR: u8 = 0x07;
    pub const T_REVEAL: u8 = 0x08;
    pub const T_DEVICE_INFO: u8 = 0x10;
    pub const T_CONFIG_REQ: u8 = 0x11;
    pub const T_CONFIG: u8 = 0x12;
    pub const T_MODE_SET: u8 = 0x13;
    pub const T_PING: u8 = 0x14;
    pub const T_PONG: u8 = 0x15;
    pub const T_STATS: u8 = 0x16;
    pub const T_KEYFRAME_REQ: u8 = 0x17;
    pub const T_NOTICE: u8 = 0x18;
    pub const T_CLIPBOARD: u8 = 0x19;
    pub const T_BYE: u8 = 0x1A;

    pub const T_VIDEO_FRAME: u8 = 0x20;
    pub const T_FRAME_ACK: u8 = 0x21;
    pub const T_CURSOR_POS: u8 = 0x30;

    pub const T_TOUCH: u8 = 0x50;
    pub const T_KEY: u8 = 0x52;
    pub const T_TEXT: u8 = 0x53;
    pub const T_SCROLL: u8 = 0x54;
    pub const T_MOUSE: u8 = 0x55;

    pub const AUTH_NONE: u8 = 0;
    pub const AUTH_SAS: u8 = 1;
    pub const AUTH_PAIRED: u8 = 2;

    pub const LINK_LOOPBACK: u8 = 0;
    pub const LINK_NETWORK: u8 = 1;
    pub const LINK_USB: u8 = 2;

    pub const APP_EXTEND: u8 = 0;
    pub const APP_CONTROL: u8 = 1;

    pub const FLAG_HIDPI: u8 = 1;
    pub const FLAG_CLIENT_CURSOR: u8 = 2;
    pub const FLAG_MIRROR: u8 = 4;
}

pub mod host_caps {
    pub const VIRTUAL_DISPLAY: u32 = 1 << 0;
    pub const CLIPBOARD: u32 = 1 << 1;
    pub const TRACKPAD_INPUT: u32 = 1 << 2;
    pub const MIRROR_ONLY_FALLBACK: u32 = 1 << 3;
}

pub mod fail_reason {
    pub const BAD_VERSION: u8 = 1;
    pub const AUTH_REQUIRED: u8 = 2;
    pub const UNKNOWN_HOST: u8 = 3;
    pub const BAD_MAC: u8 = 4;
    pub const USER_REJECTED: u8 = 5;
    pub const BUSY: u8 = 6;
    pub const BAD_COMMIT: u8 = 7;
}

fn check_magic(r: &mut ByteReader) -> Result<(), Box<dyn std::error::Error>> {
    if r.raw(4)? != Proto::MAGIC {
        return Err("bad magic".into());
    }
    if r.u16()? != Proto::MAJOR {
        return Err("bad major".into());
    }
    r.u16()?;
    Ok(())
}

#[derive(Debug, Clone, PartialEq)]
pub struct HelloC {
    pub device_id: Vec<u8>,
    pub device_name: String,
    pub link: u8,
    pub auth_required: bool,
    pub client_pub: Vec<u8>,
    pub client_commit: Vec<u8>,
}

impl HelloC {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ByteWriter::new();
        w.raw(Proto::MAGIC);
        w.u16(Proto::MAJOR);
        w.u16(0);
        w.raw(&self.device_id);
        w.str(&self.device_name);
        w.u8(self.link);
        w.u8(u8::from(self.auth_required));
        w.raw(&self.client_pub);
        w.raw(&self.client_commit);
        w.data
    }
    pub fn decode(body: &[u8]) -> Result<Self, Box<dyn std::error::Error>> {
        let mut r = ByteReader::new(body);
        check_magic(&mut r)?;
        Ok(Self {
            device_id: r.raw(16)?.to_vec(),
            device_name: r.str()?,
            link: r.u8()?,
            auth_required: r.u8()? != 0,
            client_pub: r.raw(65)?.to_vec(),
            client_commit: r.raw(32)?.to_vec(),
        })
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct HelloH {
    pub host_id: Vec<u8>,
    pub host_name: String,
    pub host_os: String,
    pub auth_mode: u8,
    pub host_pub: Vec<u8>,
    pub host_nonce: Vec<u8>,
}

impl HelloH {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ByteWriter::new();
        w.raw(Proto::MAGIC);
        w.u16(Proto::MAJOR);
        w.u16(0);
        w.raw(&self.host_id);
        w.str(&self.host_name);
        w.str(&self.host_os);
        w.u8(self.auth_mode);
        w.raw(&self.host_pub);
        w.raw(&self.host_nonce);
        w.data
    }
    pub fn decode(body: &[u8]) -> Result<Self, Box<dyn std::error::Error>> {
        let mut r = ByteReader::new(body);
        check_magic(&mut r)?;
        Ok(Self {
            host_id: r.raw(16)?.to_vec(),
            host_name: r.str()?,
            host_os: r.str()?,
            auth_mode: r.u8()?,
            host_pub: r.raw(65)?.to_vec(),
            host_nonce: r.raw(32)?.to_vec(),
        })
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct DeviceInfo {
    pub screen_w: u16,
    pub screen_h: u16,
    pub xdpi: f32,
    pub ydpi: f32,
    pub max_refresh: f32,
    pub codecs: u32,
    pub max_decode_w: u16,
    pub max_decode_h: u16,
    pub model: String,
    pub os_version: String,
}

impl DeviceInfo {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ByteWriter::new();
        w.u16(self.screen_w);
        w.u16(self.screen_h);
        w.f32(self.xdpi);
        w.f32(self.ydpi);
        w.f32(self.max_refresh);
        w.u32(self.codecs);
        w.u16(self.max_decode_w);
        w.u16(self.max_decode_h);
        w.str(&self.model);
        w.str(&self.os_version);
        w.data
    }
    pub fn decode(body: &[u8]) -> Result<Self, Box<dyn std::error::Error>> {
        let mut r = ByteReader::new(body);
        Ok(Self {
            screen_w: r.u16()?,
            screen_h: r.u16()?,
            xdpi: r.f32()?,
            ydpi: r.f32()?,
            max_refresh: r.f32()?,
            codecs: r.u32()?,
            max_decode_w: r.u16()?,
            max_decode_h: r.u16()?,
            model: r.str()?,
            os_version: r.str()?,
        })
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct ConfigReq {
    pub width: u16,
    pub height: u16,
    pub refresh_hz: u16,
    pub codec: u8,
    pub bitrate_kbps: u32,
    pub quality: u8,
    pub flags: u8,
    pub app_mode: u8,
}

impl ConfigReq {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ByteWriter::new();
        w.u16(self.width);
        w.u16(self.height);
        w.u16(self.refresh_hz);
        w.u8(self.codec);
        w.u32(self.bitrate_kbps);
        w.u8(self.quality);
        w.u8(self.flags);
        w.u8(self.app_mode);
        w.data
    }
    pub fn decode(body: &[u8]) -> Result<Self, Box<dyn std::error::Error>> {
        let mut r = ByteReader::new(body);
        Ok(Self {
            width: r.u16()?,
            height: r.u16()?,
            refresh_hz: r.u16()?,
            codec: r.u8()?,
            bitrate_kbps: r.u32()?,
            quality: r.u8()?,
            flags: r.u8()?,
            app_mode: r.u8()?,
        })
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Config {
    pub stream_id: u32,
    pub width: u16,
    pub height: u16,
    pub refresh_hz: u16,
    pub codec: u8,
    pub bitrate_kbps: u32,
    pub flags: u8,
    pub app_mode: u8,
    pub logical_w: u16,
    pub logical_h: u16,
    pub host_caps: u32,
}

impl Config {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ByteWriter::new();
        w.u32(self.stream_id);
        w.u16(self.width);
        w.u16(self.height);
        w.u16(self.refresh_hz);
        w.u8(self.codec);
        w.u32(self.bitrate_kbps);
        w.u8(self.flags);
        w.u8(self.app_mode);
        w.u16(self.logical_w);
        w.u16(self.logical_h);
        w.u32(self.host_caps);
        w.data
    }
    pub fn decode(body: &[u8]) -> Result<Self, Box<dyn std::error::Error>> {
        let mut r = ByteReader::new(body);
        Ok(Self {
            stream_id: r.u32()?,
            width: r.u16()?,
            height: r.u16()?,
            refresh_hz: r.u16()?,
            codec: r.u8()?,
            bitrate_kbps: r.u32()?,
            flags: r.u8()?,
            app_mode: r.u8()?,
            logical_w: r.u16()?,
            logical_h: r.u16()?,
            host_caps: r.u32()?,
        })
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct PingPong {
    pub seq: u32,
    pub time_us: u64,
}

impl PingPong {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ByteWriter::new();
        w.u32(self.seq);
        w.u64(self.time_us);
        w.data
    }
    pub fn decode(body: &[u8]) -> Result<Self, Box<dyn std::error::Error>> {
        let mut r = ByteReader::new(body);
        Ok(Self { seq: r.u32()?, time_us: r.u64()? })
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Notice {
    pub code: u16,
    pub message: String,
}

impl Notice {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ByteWriter::new();
        w.u16(self.code);
        w.str(&self.message);
        w.data
    }
    pub fn decode(body: &[u8]) -> Result<Self, Box<dyn std::error::Error>> {
        let mut r = ByteReader::new(body);
        Ok(Self { code: r.u16()?, message: r.str()? })
    }
}

pub fn normalize(v: f32) -> u16 {
    (v * 65535.0).round().clamp(0.0, 65535.0) as u16
}

pub mod input_bodies {
    use super::normalize;
    use crate::wire::ByteWriter;

    pub const ACTION_MOVE: u8 = 0;
    pub const ACTION_DOWN: u8 = 1;
    pub const ACTION_UP: u8 = 2;

    pub fn mouse(action: u8, button: u8, nx: f32, ny: f32) -> Vec<u8> {
        let mut w = ByteWriter::new();
        w.u8(action);
        w.u8(button);
        w.u16(normalize(nx));
        w.u16(normalize(ny));
        w.data
    }

    pub fn scroll(nx: f32, ny: f32, dx: i16, dy: i16, phase: u8) -> Vec<u8> {
        let mut w = ByteWriter::new();
        w.u16(normalize(nx));
        w.u16(normalize(ny));
        w.i16(dx);
        w.i16(dy);
        w.u8(phase);
        w.data
    }

    pub fn key(action: u8, hid_usage: u16, modifiers: u16) -> Vec<u8> {
        let mut w = ByteWriter::new();
        w.u8(action);
        w.u16(hid_usage);
        w.u16(modifiers);
        w.data
    }

    pub fn text(text: &str) -> Vec<u8> {
        let mut w = ByteWriter::new();
        w.str(text);
        w.data
    }

    pub fn frame_ack(stream_id: u32, frame_id: u32, decode_us: u32) -> Vec<u8> {
        let mut w = ByteWriter::new();
        w.u32(stream_id);
        w.u32(frame_id);
        w.u32(decode_us);
        w.data
    }
}
