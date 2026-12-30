//! Handshake state machines (PROTOCOL.md §4), host and client sides.

use crate::crypto::{constant_time_equal, derive_keys, new_ephemeral_key, public_bytes65, sas_code, SessionKeys};
use crate::messages::{fail_reason, HelloC, HelloH, Proto};
use crate::wire::Frame;
use p256::SecretKey;

#[derive(Debug, Clone)]
pub enum HandshakeEvent {
    Send(Frame),
    NeedSasConfirmation(String),
    Completed {
        keys: SessionKeys,
        auth_mode: u8,
        peer_id: Vec<u8>,
        peer_name: String,
        pair_secret_to_send: Option<Vec<u8>>,
    },
    Failed(u8),
}

fn control_frame(type_: u8, body: Vec<u8>) -> Frame {
    Frame { channel: Proto::CH_CONTROL, type_, body }
}

fn auth_fail(reason: u8) -> Vec<HandshakeEvent> {
    vec![
        HandshakeEvent::Send(control_frame(Proto::T_AUTH_FAIL, vec![reason])),
        HandshakeEvent::Failed(reason),
    ]
}

/// Host side. Construct with the persistent host id + a pair-secret lookup,
/// feed frames, answer SAS prompts with `user_confirmed`.
#[derive(PartialEq, Clone, Copy)]
pub enum HostState {
    AwaitingHelloC,
    AwaitingReveal,
    AwaitingUser,
    AwaitingSasOk,
    AwaitingAuthC,
    Done,
    Failed,
}

pub struct HostHandshake {
    pub state: HostState,
    pub auth_mode: u8,
    pub device_id: Vec<u8>,
    pub device_name: String,
    pub keys: Option<SessionKeys>,
    host_id: Vec<u8>,
    host_name: String,
    host_os: String,
    private_key: SecretKey,
    host_nonce: Vec<u8>,
    pair_secret_lookup: Box<dyn Fn(&[u8]) -> Option<Vec<u8>> + Send + Sync>,
    hello_c: Option<HelloC>,
    hello_c_body: Vec<u8>,
    transcript: [u8; 32],
    pending_auth_h: Vec<u8>,
}

impl HostHandshake {
    pub fn new(
        host_id: Vec<u8>,
        host_name: String,
        host_os: String,
        pair_secret_lookup: impl Fn(&[u8]) -> Option<Vec<u8>> + Send + Sync + 'static,
    ) -> Self {
        Self {
            state: HostState::AwaitingHelloC,
            auth_mode: Proto::AUTH_SAS,
            device_id: Vec::new(),
            device_name: String::new(),
            keys: None,
            host_id,
            host_name,
            host_os,
            private_key: new_ephemeral_key(),
            host_nonce: crate::crypto::random_bytes(32),
            pair_secret_lookup: Box::new(pair_secret_lookup),
            hello_c: None,
            hello_c_body: Vec::new(),
            transcript: [0u8; 32],
            pending_auth_h: Vec::new(),
        }
    }

    /// Test constructor with fixed key/nonce.
    pub fn with_keypair(
        host_id: Vec<u8>,
        host_name: String,
        host_os: String,
        private_key: SecretKey,
        host_nonce: Vec<u8>,
        pair_secret_lookup: impl Fn(&[u8]) -> Option<Vec<u8>> + Send + Sync + 'static,
    ) -> Self {
        let mut hs = Self::new(host_id, host_name, host_os, pair_secret_lookup);
        hs.private_key = private_key;
        hs.host_nonce = host_nonce;
        hs
    }

    pub fn on_hello_c(&mut self, body: &[u8]) -> Vec<HandshakeEvent> {
        if self.state != HostState::AwaitingHelloC {
            return auth_fail(fail_reason::BAD_VERSION);
        }
        let hello = match HelloC::decode(body) {
            Ok(h) => h,
            Err(_) => {
                self.state = HostState::Failed;
                return auth_fail(fail_reason::BAD_VERSION);
            }
        };
        self.device_id = hello.device_id.clone();
        self.device_name = hello.device_name.clone();
        self.auth_mode = if let Some(secret) = (self.pair_secret_lookup)(&hello.device_id) {
            if secret.len() == 32 {
                Proto::AUTH_PAIRED
            } else if !hello.auth_required {
                Proto::AUTH_NONE
            } else {
                Proto::AUTH_SAS
            }
        } else if !hello.auth_required {
            Proto::AUTH_NONE
        } else {
            Proto::AUTH_SAS
        };
        self.hello_c_body = body.to_vec();
        let hello_h = HelloH {
            host_id: self.host_id.clone(),
            host_name: self.host_name.clone(),
            host_os: self.host_os.clone(),
            auth_mode: self.auth_mode,
            host_pub: public_bytes65(&self.private_key),
            host_nonce: self.host_nonce.clone(),
        };
        let hello_h_body = hello_h.encode();
        self.hello_c = Some(hello);
        self.hello_c_body = { let mut b = self.hello_c_body.clone(); b.clear(); b.extend_from_slice(body); b };
        self.transcript = crate::crypto::transcript_of(body, &hello_h_body, &[]);
        self.state = HostState::AwaitingReveal;
        vec![HandshakeEvent::Send(control_frame(Proto::T_HELLO_H, hello_h_body))]
    }

    pub fn on_reveal(&mut self, body: &[u8]) -> Vec<HandshakeEvent> {
        if self.state != HostState::AwaitingReveal {
            return auth_fail(fail_reason::BAD_COMMIT);
        }
        let hello = match &self.hello_c {
            Some(h) => h.clone(),
            None => return auth_fail(fail_reason::BAD_COMMIT),
        };
        if !constant_time_equal(&crate::crypto::sha256(body), &hello.client_commit) {
            self.state = HostState::Failed;
            return auth_fail(fail_reason::BAD_COMMIT);
        }
        // Rebuild HELLO_H body to compute the transcript over the exact bytes sent.
        let hello_h_body = HelloH {
            host_id: self.host_id.clone(),
            host_name: self.host_name.clone(),
            host_os: self.host_os.clone(),
            auth_mode: self.auth_mode,
            host_pub: public_bytes65(&self.private_key),
            host_nonce: self.host_nonce.clone(),
        }
        .encode();
        let transcript = crate::crypto::transcript_of(&self.hello_c_body, &hello_h_body, body);
        self.transcript = transcript;
        let z = match crate::crypto::shared_secret_z(&self.private_key, &hello.client_pub) {
            Ok(z) => z,
            Err(_) => {
                self.state = HostState::Failed;
                return auth_fail(fail_reason::BAD_VERSION);
            }
        };
        let psk = if self.auth_mode == Proto::AUTH_PAIRED {
            (self.pair_secret_lookup)(&hello.device_id)
        } else {
            None
        };
        let keys = derive_keys(&z, psk.as_deref(), &transcript);
        self.pending_auth_h = keys.mac_host(&transcript).to_vec();
        self.keys = Some(keys);
        if self.auth_mode == Proto::AUTH_SAS {
            self.state = HostState::AwaitingUser;
            vec![HandshakeEvent::NeedSasConfirmation(sas_code(&transcript))]
        } else {
            self.state = HostState::AwaitingAuthC;
            vec![HandshakeEvent::Send(control_frame(Proto::T_AUTH_H, self.pending_auth_h.clone()))]
        }
    }

    pub fn user_confirmed(&mut self, ok: bool) -> Vec<HandshakeEvent> {
        if self.state != HostState::AwaitingUser {
            return Vec::new();
        }
        if !ok {
            self.state = HostState::Failed;
            return auth_fail(fail_reason::USER_REJECTED);
        }
        self.state = HostState::AwaitingSasOk;
        vec![
            HandshakeEvent::Send(control_frame(Proto::T_SAS_OK, Vec::new())),
            HandshakeEvent::Send(control_frame(Proto::T_AUTH_H, self.pending_auth_h.clone())),
        ]
    }

    pub fn on_sas_ok(&mut self) -> Vec<HandshakeEvent> {
        if self.state == HostState::AwaitingSasOk {
            self.state = HostState::AwaitingAuthC;
        }
        Vec::new()
    }

    pub fn on_auth_c(&mut self, body: &[u8]) -> Vec<HandshakeEvent> {
        if self.state != HostState::AwaitingAuthC && self.state != HostState::AwaitingSasOk {
            return auth_fail(fail_reason::BAD_MAC);
        }
        let (keys, hello) = match (&self.keys, &self.hello_c) {
            (Some(k), Some(h)) => (k.clone(), h.clone()),
            _ => return auth_fail(fail_reason::BAD_MAC),
        };
        if !constant_time_equal(&keys.mac_client(&self.transcript), body) {
            self.state = HostState::Failed;
            return auth_fail(fail_reason::BAD_MAC);
        }
        self.state = HostState::Done;
        vec![HandshakeEvent::Completed {
            keys,
            auth_mode: self.auth_mode,
            peer_id: hello.device_id.clone(),
            peer_name: hello.device_name.clone(),
            pair_secret_to_send: None,
        }]
    }

    pub fn accept_pair(body: &[u8]) -> Option<Vec<u8>> {
        if body.len() == 32 {
            Some(body.to_vec())
        } else {
            None
        }
    }
}

/// Client side of the handshake.
#[derive(PartialEq, Clone, Copy)]
pub enum ClientState {
    Idle,
    AwaitingHelloH,
    AwaitingUser,
    AwaitingAuthH,
    Done,
    Failed,
}

pub struct ClientHandshake {
    pub state: ClientState,
    pub auth_mode: u8,
    pub keys: Option<SessionKeys>,
    pub host_id: Vec<u8>,
    pub host_name: String,
    device_id: Vec<u8>,
    device_name: String,
    link: u8,
    private_key: SecretKey,
    client_nonce: Vec<u8>,
    pair_secret_for_host: Box<dyn Fn(&[u8]) -> Option<Vec<u8>> + Send + Sync>,
    make_pair_secret: Box<dyn Fn() -> Vec<u8> + Send + Sync>,
    hello_c_body: Vec<u8>,
    transcript: [u8; 32],
}

impl ClientHandshake {
    pub fn new(
        device_id: Vec<u8>,
        device_name: String,
        link: u8,
        pair_secret_for_host: impl Fn(&[u8]) -> Option<Vec<u8>> + Send + Sync + 'static,
    ) -> Self {
        Self {
            state: ClientState::Idle,
            auth_mode: Proto::AUTH_SAS,
            keys: None,
            host_id: Vec::new(),
            host_name: String::new(),
            device_id,
            device_name,
            link,
            private_key: new_ephemeral_key(),
            client_nonce: crate::crypto::random_bytes(32),
            pair_secret_for_host: Box::new(pair_secret_for_host),
            make_pair_secret: Box::new(|| crate::crypto::random_bytes(32)),
            hello_c_body: Vec::new(),
            transcript: [0u8; 32],
        }
    }

    pub fn with_keypair(
        device_id: Vec<u8>,
        device_name: String,
        link: u8,
        private_key: SecretKey,
        client_nonce: Vec<u8>,
        pair_secret_for_host: impl Fn(&[u8]) -> Option<Vec<u8>> + Send + Sync + 'static,
        make_pair_secret: impl Fn() -> Vec<u8> + Send + Sync + 'static,
    ) -> Self {
        let mut c = Self::new(device_id, device_name, link, pair_secret_for_host);
        c.private_key = private_key;
        c.client_nonce = client_nonce;
        c.make_pair_secret = Box::new(make_pair_secret);
        c
    }

    pub fn auth_required(&self) -> bool {
        self.link == Proto::LINK_NETWORK
    }

    pub fn start(&mut self) -> Frame {
        let hello = HelloC {
            device_id: self.device_id.clone(),
            device_name: self.device_name.clone(),
            link: self.link,
            auth_required: self.auth_required(),
            client_pub: public_bytes65(&self.private_key),
            client_commit: crate::crypto::sha256(&self.client_nonce).to_vec(),
        };
        self.hello_c_body = hello.encode();
        self.state = ClientState::AwaitingHelloH;
        control_frame(Proto::T_HELLO_C, self.hello_c_body.clone())
    }

    pub fn on_hello_h(&mut self, body: &[u8]) -> Vec<HandshakeEvent> {
        if self.state != ClientState::AwaitingHelloH {
            return auth_fail(fail_reason::BAD_VERSION);
        }
        let hello = match HelloH::decode(body) {
            Ok(h) => h,
            Err(_) => {
                self.state = ClientState::Failed;
                return auth_fail(fail_reason::BAD_VERSION);
            }
        };
        if hello.auth_mode == Proto::AUTH_NONE && self.auth_required() {
            self.state = ClientState::Failed;
            return auth_fail(fail_reason::AUTH_REQUIRED);
        }
        let host_secret = (self.pair_secret_for_host)(&hello.host_id);
        if hello.auth_mode == Proto::AUTH_PAIRED && host_secret.is_none() {
            self.state = ClientState::Failed;
            return auth_fail(fail_reason::UNKNOWN_HOST);
        }
        self.host_id = hello.host_id.clone();
        self.host_name = hello.host_name.clone();
        self.auth_mode = hello.auth_mode;
        self.transcript = crate::crypto::transcript_of(&self.hello_c_body, body, &self.client_nonce);
        let z = match crate::crypto::shared_secret_z(&self.private_key, &hello.host_pub) {
            Ok(z) => z,
            Err(_) => {
                self.state = ClientState::Failed;
                return auth_fail(fail_reason::BAD_VERSION);
            }
        };
        let psk = if self.auth_mode == Proto::AUTH_PAIRED {
            host_secret.as_deref()
        } else {
            None
        };
        self.keys = Some(derive_keys(&z, psk, &self.transcript));
        let reveal = HandshakeEvent::Send(control_frame(Proto::T_REVEAL, self.client_nonce.clone()));
        if self.auth_mode == Proto::AUTH_SAS {
            self.state = ClientState::AwaitingUser;
            vec![reveal, HandshakeEvent::NeedSasConfirmation(sas_code(&self.transcript))]
        } else {
            self.state = ClientState::AwaitingAuthH;
            vec![reveal]
        }
    }

    pub fn user_confirmed(&mut self, ok: bool) -> Vec<HandshakeEvent> {
        if self.state != ClientState::AwaitingUser {
            return Vec::new();
        }
        if !ok {
            self.state = ClientState::Failed;
            return auth_fail(fail_reason::USER_REJECTED);
        }
        self.state = ClientState::AwaitingAuthH;
        vec![HandshakeEvent::Send(control_frame(Proto::T_SAS_OK, Vec::new()))]
    }

    pub fn on_sas_ok(&mut self) -> Vec<HandshakeEvent> {
        Vec::new()
    }

    pub fn on_auth_h(&mut self, body: &[u8]) -> Vec<HandshakeEvent> {
        if self.state != ClientState::AwaitingAuthH {
            return Vec::new();
        }
        let keys = match &self.keys {
            Some(k) => k.clone(),
            None => return Vec::new(),
        };
        if !constant_time_equal(&keys.mac_host(&self.transcript), body) {
            self.state = ClientState::Failed;
            return auth_fail(fail_reason::BAD_MAC);
        }
        self.state = ClientState::Done;
        let pair_to_send = if self.auth_mode == Proto::AUTH_SAS {
            Some((self.make_pair_secret)())
        } else {
            None
        };
        vec![
            HandshakeEvent::Send(control_frame(Proto::T_AUTH_C, keys.mac_client(&self.transcript).to_vec())),
            HandshakeEvent::Completed {
                keys,
                auth_mode: self.auth_mode,
                peer_id: self.host_id.clone(),
                peer_name: self.host_name.clone(),
                pair_secret_to_send: pair_to_send,
            },
        ]
    }
}
