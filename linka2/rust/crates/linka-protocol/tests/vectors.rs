use linka_protocol::crypto::{
    derive_keys, sas_code, shared_secret_z, FrameCipher,
};
use linka_protocol::grants::{grant, HostEnvironment};
use linka_protocol::handshake::{ClientHandshake, HandshakeEvent, HostHandshake};
use linka_protocol::messages::{ConfigReq, DeviceInfo, HelloC, HelloH, Proto};
use linka_protocol::wire::{encode_frame, ByteReader, ByteWriter, Frame, FrameSplitter};
use p256::SecretKey;
use serde_json::Value;

fn vectors() -> Value {
    let path = format!(
        "{}/../../../shared/vectors.json",
        env!("CARGO_MANIFEST_DIR")
    );
    let text = std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("{path}: {e}"));
    serde_json::from_str(&text).unwrap()
}

fn hex(v: &Value, key: &str) -> Vec<u8> {
    let s = v[key].as_str().unwrap();
    (0..s.len() / 2)
        .map(|i| u8::from_str_radix(&s[i * 2..i * 2 + 2], 16).unwrap())
        .collect()
}

#[test]
fn wire_and_framing_round_trip() {
    let mut w = ByteWriter::new();
    w.u8(0xAB);
    w.u16(513);
    w.i16(-2);
    w.u32(70000);
    w.u64(1 << 40);
    w.f32(59.94);
    w.str("héllo");
    w.blob(&[1, 2, 3]);
    let mut r = ByteReader::new(&w.data);
    assert_eq!(r.u8().unwrap(), 0xAB);
    assert_eq!(r.u16().unwrap(), 513);
    assert_eq!(r.i16().unwrap(), -2);
    assert_eq!(r.u32().unwrap(), 70000);
    assert_eq!(r.u64().unwrap(), 1 << 40);
    assert!((r.f32().unwrap() - 59.94).abs() < 0.001);
    assert_eq!(r.str().unwrap(), "héllo");
    assert_eq!(r.blob().unwrap(), &[1, 2, 3]);

    let frame = Frame { channel: 1, type_: 0x20, body: vec![9, 9, 9] };
    let encoded = encode_frame(&frame);
    let mut splitter = FrameSplitter::new();
    assert!(splitter.feed(&encoded[..3]).unwrap().is_empty());
    assert_eq!(splitter.feed(&encoded[3..]).unwrap(), vec![frame]);
}

#[test]
fn crypto_vectors() {
    let v = vectors();
    let client_priv = SecretKey::from_slice(&hex(&v, "clientPrivHex")).unwrap();
    let host_priv = SecretKey::from_slice(&hex(&v, "hostPrivHex")).unwrap();
    assert_eq!(
        linka_protocol::crypto::public_bytes65(&client_priv),
        hex(&v, "clientPubHex")
    );
    assert_eq!(
        linka_protocol::crypto::public_bytes65(&host_priv),
        hex(&v, "hostPubHex")
    );

    let client_nonce = vec![0xAAu8; 32];
    let hello_c = HelloC {
        device_id: (0..16).collect(),
        device_name: "Pixel 8".into(),
        link: Proto::LINK_NETWORK,
        auth_required: true,
        client_pub: hex(&v, "clientPubHex"),
        client_commit: linka_protocol::crypto::sha256(&client_nonce).to_vec(),
    };
    assert_eq!(hello_c.encode(), hex(&v, "helloCBodyHex"));
    let hello_h = HelloH {
        host_id: (100..116).collect(),
        host_name: "MacBook".into(),
        host_os: "macOS 26".into(),
        auth_mode: Proto::AUTH_SAS,
        host_pub: hex(&v, "hostPubHex"),
        host_nonce: vec![0xBBu8; 32],
    };
    assert_eq!(hello_h.encode(), hex(&v, "helloHBodyHex"));

    let transcript =
        linka_protocol::crypto::transcript_of(&hello_c.encode(), &hello_h.encode(), &client_nonce);
    assert_eq!(transcript.to_vec(), hex(&v, "transcriptHex"));
    assert_eq!(sas_code(&transcript), v["sasCode"].as_str().unwrap());
    assert_eq!(sas_code(&transcript), "695936");

    let z = shared_secret_z(&client_priv, &hex(&v, "hostPubHex")).unwrap();
    assert_eq!(z.to_vec(), hex(&v, "sharedSecretHex"));
    let keys = derive_keys(&z, None, &transcript);
    assert_eq!(keys.host_to_client.to_vec(), hex(&v, "kH2CHex"));
    assert_eq!(keys.client_to_host.to_vec(), hex(&v, "kC2HHex"));
    assert_eq!(keys.confirm.to_vec(), hex(&v, "kConfirmHex"));
    assert_eq!(keys.mac_host(&transcript).to_vec(), hex(&v, "hostMacHex"));
    assert_eq!(keys.mac_client(&transcript).to_vec(), hex(&v, "clientMacHex"));

    let mut seal = FrameCipher::new(keys.host_to_client);
    let mut open = FrameCipher::new(keys.host_to_client);
    let sealed = seal.seal(1, 0x20, b"hola");
    assert_eq!(open.open(1, 0x20, &sealed).unwrap(), b"hola");
}

fn sent(events: &[HandshakeEvent], type_: Option<u8>) -> Option<Frame> {
    events.iter().find_map(|e| match e {
        HandshakeEvent::Send(f) if type_.map(|t| t == f.type_).unwrap_or(true) => Some(f.clone()),
        _ => None,
    })
}

fn sas(events: &[HandshakeEvent]) -> Option<String> {
    events.iter().find_map(|e| match e {
        HandshakeEvent::NeedSasConfirmation(c) => Some(c.clone()),
        _ => None,
    })
}

#[test]
fn handshake_sas_in_process() {
    let device_id: Vec<u8> = (0..16).collect();
    let host_id: Vec<u8> = (100..116).collect();
    let pair_secret = vec![7u8; 32];
    let mut client = ClientHandshake::new(
        device_id.clone(),
        "Pixel".into(),
        Proto::LINK_NETWORK,
        |_| None,
    );
    // Fixed pair secret via the test constructor path: rebuild with with_keypair.
    client = ClientHandshake::with_keypair(
        device_id.clone(),
        "Pixel".into(),
        Proto::LINK_NETWORK,
        linka_protocol::crypto::new_ephemeral_key(),
        vec![0xAAu8; 32],
        |_| None,
        move || pair_secret.clone(),
    );
    let mut host = HostHandshake::new(host_id.clone(), "MacBook".into(), "macOS".into(), |_| None);

    let hello_c = client.start();
    let hello_h = sent(&host.on_hello_c(&hello_c.body), None).unwrap();
    let client_events = client.on_hello_h(&hello_h.body);
    let reveal = sent(&client_events, None).unwrap();
    let client_code = sas(&client_events);
    let host_events = host.on_reveal(&reveal.body);
    assert_eq!(sas(&host_events), client_code);
    assert_eq!(client_code.as_ref().map(|c| c.len()), Some(6));

    let _ = client.user_confirmed(true);
    let auth_h = sent(&host.user_confirmed(true), Some(Proto::T_AUTH_H)).unwrap();
    let _ = host.on_sas_ok();
    let client_done = client.on_auth_h(&auth_h.body);
    let auth_c = sent(&client_done, Some(Proto::T_AUTH_C)).unwrap();

    let host_done = host.on_auth_c(&auth_c.body);
    let completed = host_done.iter().find_map(|e| match e {
        HandshakeEvent::Completed { keys, auth_mode, peer_id, .. } => {
            Some((keys.clone(), *auth_mode, peer_id.clone()))
        }
        _ => None,
    });
    let (host_keys, mode, peer) = completed.expect("host completes");
    assert_eq!(mode, Proto::AUTH_SAS);
    assert_eq!(peer, device_id);
    let client_keys = client.keys.clone().unwrap();
    assert_eq!(host_keys.host_to_client, client_keys.host_to_client);
    assert_eq!(host_keys.client_to_host, client_keys.client_to_host);
}

#[test]
fn handshake_paired_skips_sas() {
    let secret = vec![9u8; 32];
    let mut client = ClientHandshake::new(
        vec![1u8; 16],
        "Pixel".into(),
        Proto::LINK_NETWORK,
        move |_| Some(secret.clone()),
    );
    let mut host = HostHandshake::new(vec![2u8; 16], "Mac".into(), "macOS".into(), move |_| {
        Some(vec![9u8; 32])
    });
    let hello_h = sent(&host.on_hello_c(&client.start().body), None).unwrap();
    let client_events = client.on_hello_h(&hello_h.body);
    assert!(sas(&client_events).is_none());
    let reveal = sent(&client_events, None).unwrap();
    let host_events = host.on_reveal(&reveal.body);
    assert!(sas(&host_events).is_none());
    let auth_h = sent(&host_events, None).unwrap();
    let done = client.on_auth_h(&auth_h.body);
    assert!(done.iter().any(|e| matches!(e, HandshakeEvent::Completed { .. })));
}

fn req(app_mode: u8) -> ConfigReq {
    ConfigReq {
        width: if app_mode == Proto::APP_CONTROL { 640 } else { 0 },
        height: if app_mode == Proto::APP_CONTROL { 640 } else { 0 },
        refresh_hz: if app_mode == Proto::APP_CONTROL { 0 } else { 30 },
        codec: 1,
        bitrate_kbps: 0,
        quality: 50,
        flags: if app_mode == Proto::APP_EXTEND { Proto::FLAG_HIDPI } else { 0 },
        app_mode,
    }
}

#[test]
fn mode_grants() {
    let env = HostEnvironment { virtual_display_available: true, main_display_points: (1920.0, 1080.0) };
    let control = grant(&req(Proto::APP_CONTROL), None, &env);
    assert_eq!((control.width, control.height), (640, 360));
    assert_eq!(control.fps, 20);
    assert!(control.mirror);
    assert_eq!(control.flags & Proto::FLAG_CLIENT_CURSOR, Proto::FLAG_CLIENT_CURSOR);
    assert_eq!(control.host_caps & linka_protocol::messages::host_caps::TRACKPAD_INPUT, linka_protocol::messages::host_caps::TRACKPAD_INPUT);

    let extend = grant(&req(Proto::APP_EXTEND), None, &env);
    assert_eq!((extend.width, extend.height), (1920, 1080));
    assert_eq!(extend.fps, 30);
    assert!(extend.use_virtual_display);
    assert_eq!(extend.logical_w, 960);

    let no_virtual = HostEnvironment { virtual_display_available: false, main_display_points: (1920.0, 1080.0) };
    let fallback = grant(&req(Proto::APP_EXTEND), None, &no_virtual);
    assert!(fallback.mirror);
    assert!(fallback.notices.iter().any(|n| n.code == 3));

    let info = DeviceInfo {
        screen_w: 2560,
        screen_h: 1440,
        xdpi: 160.0,
        ydpi: 160.0,
        max_refresh: 60.0,
        codecs: 1,
        max_decode_w: 1920,
        max_decode_h: 1080,
        model: "Pixel".into(),
        os_version: "16".into(),
    };
    let clamped = grant(&req(Proto::APP_EXTEND), Some(&info), &env);
    assert_eq!((clamped.width, clamped.height), (1920, 1080));
    assert!(clamped.notices.iter().any(|n| n.code == 4));
}
