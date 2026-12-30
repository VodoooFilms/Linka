//! Pure mode-grant logic (PROTOCOL.md §6), shared by tests and every host.

use crate::messages::{host_caps, ConfigReq, DeviceInfo, Notice, Proto};

#[derive(Debug, Clone)]
pub struct HostEnvironment {
    pub virtual_display_available: bool,
    pub main_display_points: (f64, f64),
}

#[derive(Debug, Clone, PartialEq)]
pub struct Grant {
    pub width: u16,
    pub height: u16,
    pub fps: u16,
    pub codec: u8,
    pub bitrate_kbps: u32,
    pub flags: u8,
    pub app_mode: u8,
    pub logical_w: u16,
    pub logical_h: u16,
    pub host_caps: u32,
    pub mirror: bool,
    pub use_virtual_display: bool,
    pub notices: Vec<Notice>,
}

pub const CONTROL_VIEW_MAX_LONG_EDGE: f64 = 640.0;

fn clamp_fps(requested: u16, default: u16, cap: u16, max_refresh: u16) -> u16 {
    let mut fps = if requested == 0 { default } else { requested };
    if max_refresh >= 1 {
        fps = fps.min(max_refresh);
    }
    fps.clamp(1, cap)
}

fn even_clamp(v: i32, lo: i32, hi: i32) -> i32 {
    (v & !1).clamp(lo, hi & !1)
}

fn auto_bitrate(w: i32, h: i32, fps: i32, divisor: i32, lo: i32, hi: i32) -> u32 {
    let v = w * h * fps / divisor / 1000;
    v.clamp(lo, hi) as u32
}

pub fn grant(req: &ConfigReq, info: Option<&DeviceInfo>, env: &HostEnvironment) -> Grant {
    let dev_w = info.map(|i| i.screen_w as i32).unwrap_or(1920);
    let dev_h = info.map(|i| i.screen_h as i32).unwrap_or(1080);
    let max_refresh = info.map(|i| i.max_refresh as u16).unwrap_or(0);
    let mut notices = Vec::new();

    if req.app_mode == Proto::APP_CONTROL {
        let (main_w, main_h) = env.main_display_points;
        let box_w = if req.width == 0 { 640.0 } else { req.width as f64 };
        let box_h = if req.height == 0 { 640.0 } else { req.height as f64 };
        let scale = (box_w / main_w)
            .min(box_h / main_h)
            .min(CONTROL_VIEW_MAX_LONG_EDGE / main_w.max(main_h));
        let w = even_clamp((main_w * scale) as i32, 16, CONTROL_VIEW_MAX_LONG_EDGE as i32);
        let h = even_clamp((main_h * scale) as i32, 16, CONTROL_VIEW_MAX_LONG_EDGE as i32);
        let fps = clamp_fps(req.refresh_hz, 20, 30, max_refresh);
        return Grant {
            width: w as u16,
            height: h as u16,
            fps,
            codec: 1,
            bitrate_kbps: if req.bitrate_kbps == 0 {
                auto_bitrate(w, h, fps as i32, 6, 300, 2500)
            } else {
                req.bitrate_kbps
            },
            flags: Proto::FLAG_MIRROR | Proto::FLAG_CLIENT_CURSOR,
            app_mode: Proto::APP_CONTROL,
            logical_w: main_w as u16,
            logical_h: main_h as u16,
            host_caps: host_caps::CLIPBOARD | host_caps::TRACKPAD_INPUT,
            mirror: true,
            use_virtual_display: false,
            notices,
        };
    }

    // Extend
    let mut w = if req.width == 0 { dev_w } else { req.width as i32 };
    let mut h = if req.height == 0 { dev_h } else { req.height as i32 };
    let mut limit = 3840i32;
    if let Some(info) = info {
        if info.max_decode_w > 0 {
            limit = limit.min(info.max_decode_w.max(info.max_decode_h) as i32);
        }
    }
    if w > limit || h > limit {
        let k = (limit as f64 / w as f64).min(limit as f64 / h as f64);
        w = (w as f64 * k) as i32;
        h = (h as f64 * k) as i32;
        notices.push(Notice { code: 4, message: "resolution clamped to decoder limit".into() });
    }
    w = even_clamp(w, 320, 3840);
    h = even_clamp(h, 240, 3840);
    let fps = clamp_fps(req.refresh_hz, 30, 120, max_refresh);
    let mirror_requested = req.flags & Proto::FLAG_MIRROR != 0;
    let use_virtual = !mirror_requested && env.virtual_display_available;
    let mirror = !use_virtual;
    if mirror && !mirror_requested {
        notices.push(Notice {
            code: 3,
            message: "virtual display unavailable; mirroring main display".into(),
        });
    }
    let hidpi = req.flags & Proto::FLAG_HIDPI != 0 && use_virtual;
    let mut flags = 0u8;
    if mirror {
        flags |= Proto::FLAG_MIRROR;
    }
    if hidpi {
        flags |= Proto::FLAG_HIDPI;
    }
    let mut caps = host_caps::CLIPBOARD;
    if use_virtual {
        caps |= host_caps::VIRTUAL_DISPLAY;
    }
    if mirror && !env.virtual_display_available {
        caps |= host_caps::MIRROR_ONLY_FALLBACK;
    }
    Grant {
        width: w as u16,
        height: h as u16,
        fps,
        codec: 1,
        bitrate_kbps: if req.bitrate_kbps == 0 {
            auto_bitrate(w, h, fps as i32, 8, 1500, 20000)
        } else {
            req.bitrate_kbps
        },
        flags,
        app_mode: Proto::APP_EXTEND,
        logical_w: if hidpi { (w / 2) as u16 } else { w as u16 },
        logical_h: if hidpi { (h / 2) as u16 } else { h as u16 },
        host_caps: caps,
        mirror,
        use_virtual_display: use_virtual,
        notices,
    }
}
