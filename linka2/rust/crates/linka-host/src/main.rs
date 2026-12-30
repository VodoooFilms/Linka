//! Linka host daemon (Rust core).
//!
//! Listens on 37920 for the Android client (the Mac app's QR points the phone
//! here), runs the encrypted handshake, grants streams per mode and persists
//! per-device profiles. Capture/encode/display/input injection are delegated
//! to a small platform helper (see PLAN-LINKA-2.md §5); until it is attached
//! this build answers CONFIG and reports that honestly via NOTICE 2.

use linka_protocol::crypto::{random_bytes, FrameCipher, SessionKeys};
use linka_protocol::grants::{grant, HostEnvironment};
use linka_protocol::handshake::{HandshakeEvent, HostHandshake};
use linka_protocol::messages::{fail_reason, Config, DeviceInfo, Notice, PingPong, Proto};
use linka_protocol::wire::{encode_frame, Frame, FrameSplitter};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::io::{self, BufRead};
use std::path::PathBuf;
use std::sync::Arc;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::mpsc;

// MARK: - persistent store

#[derive(Debug, Clone, Serialize, Deserialize)]
struct DeviceProfile {
    #[serde(default)]
    device_name: String,
    #[serde(default = "default_mode")]
    last_mode: u8,
    #[serde(default = "default_side")]
    side: String,
    #[serde(default = "default_preset")]
    preset: String,
    #[serde(default = "default_gain")]
    trackpad_gain: f32,
}

fn default_mode() -> u8 {
    Proto::APP_CONTROL
}
fn default_side() -> String {
    "right".into()
}
fn default_preset() -> String {
    "eco".into()
}
fn default_gain() -> f32 {
    1.25
}

impl Default for DeviceProfile {
    fn default() -> Self {
        Self {
            device_name: String::new(),
            last_mode: default_mode(),
            side: default_side(),
            preset: default_preset(),
            trackpad_gain: default_gain(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct StoreFile {
    host_id_hex: String,
    #[serde(default)]
    profiles: HashMap<String, DeviceProfile>,
    #[serde(default)]
    secrets: HashMap<String, String>,
}

struct Store {
    path: PathBuf,
    file: StoreFile,
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn unhex(s: &str) -> Option<Vec<u8>> {
    if s.len() % 2 != 0 {
        return None;
    }
    (0..s.len() / 2)
        .map(|i| u8::from_str_radix(&s[i * 2..i * 2 + 2], 16).ok())
        .collect()
}

impl Store {
    fn load() -> Self {
        let home = std::env::var("HOME").unwrap_or_else(|_| ".".into());
        let dir = PathBuf::from(home).join(".linka");
        let path = dir.join("store.json");
        let file = std::fs::read_to_string(&path)
            .ok()
            .and_then(|text| serde_json::from_str::<StoreFile>(&text).ok())
            .unwrap_or_else(|| StoreFile {
                host_id_hex: hex(&random_bytes(16)),
                profiles: HashMap::new(),
                secrets: HashMap::new(),
            });
        let store = Self { path, file };
        store.persist(); // host id must be stable from the first run
        store
    }

    fn persist(&self) {
        if let Some(parent) = self.path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        if let Ok(text) = serde_json::to_string_pretty(&self.file) {
            let _ = std::fs::write(&self.path, text);
        }
    }

    fn host_id(&self) -> Vec<u8> {
        unhex(&self.file.host_id_hex).unwrap_or_else(|| vec![0u8; 16])
    }

    fn profile(&self, device_id: &[u8]) -> DeviceProfile {
        self.file
            .profiles
            .get(&hex(device_id))
            .cloned()
            .unwrap_or_default()
    }

    fn save_profile(&mut self, device_id: &[u8], profile: DeviceProfile) {
        self.file.profiles.insert(hex(device_id), profile);
        self.persist();
    }

    fn pair_secret(&self, device_id: &[u8]) -> Option<Vec<u8>> {
        self.file.secrets.get(&hex(device_id)).and_then(|s| unhex(s))
    }

    fn set_pair_secret(&mut self, device_id: &[u8], secret: &[u8]) {
        self.file.secrets.insert(hex(device_id), hex(secret));
        self.persist();
    }
}

// MARK: - framing IO

struct FrameIo {
    buffer: Vec<u8>,
}

impl FrameIo {
    fn new() -> Self {
        Self { buffer: Vec::new() }
    }

    async fn read_frame<R: tokio::io::AsyncReadExt + Unpin>(
        &mut self,
        reader: &mut R,
    ) -> Result<Frame, String> {
        loop {
            if self.buffer.len() >= 4 {
                let len =
                    u32::from_le_bytes([self.buffer[0], self.buffer[1], self.buffer[2], self.buffer[3]]);
                if !(2..=linka_protocol::wire::MAX_FRAME_LENGTH).contains(&len) {
                    return Err(format!("bad frame length {len}"));
                }
                let total = 4 + len as usize;
                if self.buffer.len() >= total {
                    let channel = self.buffer[4];
                    let type_ = self.buffer[5];
                    let body = self.buffer[6..total].to_vec();
                    self.buffer.drain(..total);
                    return Ok(Frame { channel, type_, body });
                }
            }
            let mut chunk = [0u8; 65536];
            let n = reader.read(&mut chunk).await.map_err(|e| e.to_string())?;
            if n == 0 {
                return Err("socket closed".into());
            }
            self.buffer.extend_from_slice(&chunk[..n]);
        }
    }
}

async fn write_frame<W: tokio::io::AsyncWriteExt + Unpin>(writer: &mut W, frame: &Frame) -> Result<(), String> {
    writer
        .write_all(&encode_frame(frame))
        .await
        .map_err(|e| e.to_string())?;
    writer.flush().await.map_err(|e| e.to_string())
}

// MARK: - session

struct SessionShared {
    store: Arc<tokio::sync::Mutex<Store>>,
}

async fn confirm_sas_cli(code: &str) -> bool {
    eprintln!("[linka] SAS code: {code}");
    eprintln!("[linka] ¿Coinciden? [s/N]");
    let (tx, rx) = tokio::sync::oneshot::channel();
    tokio::task::spawn_blocking(move || {
        let mut line = String::new();
        let _ = io::stdin().lock().read_line(&mut line);
        let _ = tx.send(line);
    });
    match rx.await {
        Ok(line) => {
            let a = line.trim().to_lowercase();
            a.starts_with('s') || a.starts_with('y')
        }
        _ => false,
    }
}

async fn run_session(socket: TcpStream, shared: Arc<SessionShared>, host_name: String) {
    let _ = socket.set_nodelay(true);
    let (mut reader, mut writer) = socket.into_split();
    let mut io = FrameIo::new();

    // --- handshake (plain) ---
    let host_id = shared.store.lock().await.host_id();
    let store_for_lookup = shared.store.clone();
    let mut hs = HostHandshake::new(host_id, host_name.clone(), std::env::consts::OS.to_string(), move |device_id| {
        // Synchronous lookup against a snapshot taken under a blocking lock.
        // The store mutex is only contended at handshake/config time.
        let store = store_for_lookup.blocking_lock();
        store.pair_secret(device_id)
    });

    let first = match io.read_frame(&mut reader).await {
        Ok(f) => f,
        Err(e) => {
            eprintln!("[linka] read error pre-handshake: {e}");
            return;
        }
    };
    if first.type_ != Proto::T_HELLO_C {
        let _ = write_frame(
            &mut writer,
            &Frame { channel: Proto::CH_CONTROL, type_: Proto::T_AUTH_FAIL, body: vec![fail_reason::BAD_VERSION] },
        )
        .await;
        return;
    }
    let mut events = hs.on_hello_c(&first.body);
    let mut completed: Option<(SessionKeys, u8, Vec<u8>, String)> = None;
    loop {
        let mut next_events: Vec<HandshakeEvent> = Vec::new();
        for event in events.drain(..) {
            match event {
                HandshakeEvent::Send(frame) => {
                    if let Err(e) = write_frame(&mut writer, &frame).await {
                        eprintln!("[linka] write failed: {e}");
                        return;
                    }
                }
                HandshakeEvent::NeedSasConfirmation(code) => {
                    let ok = confirm_sas_cli(&code).await;
                    next_events.extend(hs.user_confirmed(ok));
                }
                HandshakeEvent::Completed { keys, auth_mode, peer_id, peer_name, .. } => {
                    completed = Some((keys, auth_mode, peer_id, peer_name));
                }
                HandshakeEvent::Failed(_) => return,
            }
        }
        if completed.is_some() {
            break;
        }
        // Drive the next handshake step.
        let frame = match io.read_frame(&mut reader).await {
            Ok(f) => f,
            Err(e) => {
                eprintln!("[linka] handshake read error: {e}");
                return;
            }
        };
        events = match frame.type_ {
            Proto::T_REVEAL => hs.on_reveal(&frame.body),
            Proto::T_SAS_OK => hs.on_sas_ok(),
            Proto::T_AUTH_C => hs.on_auth_c(&frame.body),
            _ => {
                eprintln!("[linka] unexpected handshake frame type {}", frame.type_);
                return;
            }
        };
        if events.iter().any(|e| matches!(e, HandshakeEvent::NeedSasConfirmation(_))) {
            for event in events.drain(..) {
                match event {
                    HandshakeEvent::Send(frame) => {
                        if let Err(e) = write_frame(&mut writer, &frame).await {
                            eprintln!("[linka] write failed: {e}");
                            return;
                        }
                    }
                    HandshakeEvent::NeedSasConfirmation(code) => {
                        let ok = confirm_sas_cli(&code).await;
                        next_events.extend(hs.user_confirmed(ok));
                    }
                    HandshakeEvent::Completed { keys, auth_mode, peer_id, peer_name, .. } => {
                        completed = Some((keys, auth_mode, peer_id, peer_name));
                    }
                    HandshakeEvent::Failed(_) => return,
                }
            }
            events.append(&mut next_events);
            if completed.is_some() {
                break;
            }
        }
    }

    let (keys, auth_mode, device_id, device_name) = completed.unwrap();
    eprintln!("[linka] handshake done (auth mode {auth_mode}, device {device_name})");
    {
        let mut store = shared.store.lock().await;
        let mut profile = store.profile(&device_id);
        if profile.device_name.is_empty() {
            profile.device_name = device_name.clone();
            store.save_profile(&device_id, profile);
        }
    }

    // --- encrypted session ---
    let (tx, mut rx) = mpsc::unbounded_channel::<Frame>();
    let mut enc_cipher = FrameCipher::new(keys.host_to_client);
    let mut dec_cipher = FrameCipher::new(keys.client_to_host);
    let writer_task = tokio::spawn(async move {
        while let Some(frame) = rx.recv().await {
            let wire_body = enc_cipher.seal(frame.channel, frame.type_, &frame.body);
            let wire = Frame { channel: frame.channel, type_: frame.type_, body: wire_body };
            if writer.write_all(&encode_frame(&wire)).await.is_err() {
                break;
            }
            if writer.flush().await.is_err() {
                break;
            }
        }
    });
    let send = |tx: &mpsc::UnboundedSender<Frame>, frame: Frame| {
        let _ = tx.send(frame);
    };

    let mut awaiting_pair = auth_mode == Proto::AUTH_SAS;
    let mut device_info: Option<DeviceInfo> = None;
    let mut stream_id: u32 = 0;
    let mut ping_seq: u32 = 0;
    let mut input_counts: HashMap<u8, u64> = HashMap::new();
    let mut ping_timer = tokio::time::interval(std::time::Duration::from_secs(1));
    ping_timer.tick().await; // consume immediate tick

    loop {
        tokio::select! {
            _ = ping_timer.tick() => {
                let now_us = std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .map(|d| d.as_micros() as u64)
                    .unwrap_or(0);
                send(&tx, Frame {
                    channel: Proto::CH_CONTROL,
                    type_: Proto::T_PING,
                    body: PingPong { seq: ping_seq, time_us: now_us }.encode(),
                });
                ping_seq = ping_seq.wrapping_add(1);
            }
            read_result = io.read_frame(&mut reader) => {
                let frame = match read_result {
                    Ok(f) => f,
                    Err(e) => {
                        eprintln!("[linka] session read ended: {e}");
                        break;
                    }
                };
                let body = match dec_cipher.open(frame.channel, frame.type_, &frame.body) {
                    Ok(b) => b,
                    Err(e) => {
                        eprintln!("[linka] decrypt failed: {e}");
                        break;
                    }
                };
                if awaiting_pair {
                    if frame.channel == Proto::CH_CONTROL && frame.type_ == Proto::T_PAIR {
                        if let Some(secret) = HostHandshake::accept_pair(&body) {
                            shared.store.lock().await.set_pair_secret(&device_id, &secret);
                            awaiting_pair = false;
                            eprintln!("[linka] paired with device {}", &hex(&device_id)[..8.min(device_id.len() * 2)]);
                            continue;
                        }
                    }
                    eprintln!("[linka] expected PAIR frame");
                    break;
                }
                match frame.channel {
                    Proto::CH_CONTROL => {
                        match frame.type_ {
                            Proto::T_DEVICE_INFO => {
                                device_info = DeviceInfo::decode(&body).ok();
                                if let Some(info) = &device_info {
                                    eprintln!("[linka] device: {} {}, screen {}x{}", info.model, info.os_version, info.screen_w, info.screen_h);
                                }
                            }
                            Proto::T_CONFIG_REQ => {
                                let req = match linka_protocol::messages::ConfigReq::decode(&body) {
                                    Ok(r) => r,
                                    Err(_) => continue,
                                };
                                let env = HostEnvironment {
                                    virtual_display_available: true,
                                    main_display_points: env_main_points(),
                                };
                                let g = grant(&req, device_info.as_ref(), &env);
                                stream_id = stream_id.wrapping_add(1);
                                let config = Config {
                                    stream_id,
                                    width: g.width,
                                    height: g.height,
                                    refresh_hz: g.fps,
                                    codec: g.codec,
                                    bitrate_kbps: g.bitrate_kbps,
                                    flags: g.flags,
                                    app_mode: g.app_mode,
                                    logical_w: g.logical_w,
                                    logical_h: g.logical_h,
                                    host_caps: g.host_caps,
                                };
                                send(&tx, Frame { channel: Proto::CH_CONTROL, type_: Proto::T_CONFIG, body: config.encode() });
                                for notice in &g.notices {
                                    send(&tx, Frame { channel: Proto::CH_CONTROL, type_: Proto::T_NOTICE, body: notice.encode() });
                                }
                                // Capture/encode/display come from the platform helper (next milestone).
                                send(&tx, Frame {
                                    channel: Proto::CH_CONTROL,
                                    type_: Proto::T_NOTICE,
                                    body: Notice { code: 2, message: "capture helper not attached yet".into() }.encode(),
                                });
                                eprintln!("[linka] stream {stream_id}: mode={} {}x{}@{} mirror={}", g.app_mode, g.width, g.height, g.fps, g.mirror);
                                {
                                    let mut store = shared.store.lock().await;
                                    let mut profile = store.profile(&device_id);
                                    profile.last_mode = g.app_mode;
                                    store.save_profile(&device_id, profile);
                                }
                            }
                            Proto::T_MODE_SET => {
                                if let Some(mode) = body.first() {
                                    let mut store = shared.store.lock().await;
                                    let mut profile = store.profile(&device_id);
                                    profile.last_mode = *mode;
                                    store.save_profile(&device_id, profile);
                                }
                            }
                            Proto::T_PING => {
                                if let Ok(ping) = PingPong::decode(&body) {
                                    send(&tx, Frame { channel: Proto::CH_CONTROL, type_: Proto::T_PONG, body: ping.encode() });
                                }
                            }
                            Proto::T_STATS => {
                                eprintln!("[linka] stats ({} bytes body)", body.len());
                            }
                            Proto::T_CLIPBOARD => {
                                eprintln!("[linka] clipboard received ({} bytes body)", body.len());
                            }
                            Proto::T_BYE => break,
                            _ => {}
                        }
                    }
                    Proto::CH_INPUT => {
                        let count = input_counts.entry(frame.type_).or_default();
                        *count += 1;
                        if *count <= 3 {
                            eprintln!("[linka] input type={} len={}", frame.type_, body.len());
                        }
                    }
                    Proto::CH_VIDEO => {
                        // FRAME_ACK etc.: flow control lives with the capture helper.
                    }
                    _ => {}
                }
            }
        }
    }
    writer_task.abort();
    eprintln!("[linka] session closed (input counts: {input_counts:?})");
}

fn env_main_points() -> (f64, f64) {
    let w = std::env::var("LINKA_MAIN_W").ok().and_then(|v| v.parse().ok()).unwrap_or(1920.0);
    let h = std::env::var("LINKA_MAIN_H").ok().and_then(|v| v.parse().ok()).unwrap_or(1080.0);
    (w, h)
}

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().collect();
    let host_name = std::env::var("LINKA_HOST_NAME")
        .unwrap_or_else(|_| "Linka Host".into());
    let store = Arc::new(tokio::sync::Mutex::new(Store::load()));
    let shared = Arc::new(SessionShared { store });

    if let Some(pos) = args.iter().position(|a| a == "--connect") {
        let addr = args.get(pos + 1).cloned().unwrap_or_else(|| "127.0.0.1:37920".into());
        println!("[linka] connecting to {addr}…");
        match TcpStream::connect(&addr).await {
            Ok(stream) => run_session(stream, shared, host_name).await,
            Err(e) => eprintln!("[linka] connect failed: {e}"),
        }
        return;
    }

    let listener = TcpListener::bind(("0.0.0.0", Proto::PORT)).await.expect("bind 37920");
    println!("[linka] listening on :{} (QR flow: the phone dials here)", Proto::PORT);
    loop {
        match listener.accept().await {
            Ok((stream, peer)) => {
                println!("[linka] connection from {peer}");
                let shared = shared.clone();
                let host_name = host_name.clone();
                tokio::spawn(async move {
                    run_session(stream, shared, host_name).await;
                });
            }
            Err(e) => eprintln!("[linka] accept failed: {e}"),
        }
    }
}
