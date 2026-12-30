//! Linka Protocol v1 (shared/PROTOCOL.md), used by every Linka host.
//! The same spec + vectors are implemented by the Swift host and the Kotlin client.

pub mod crypto;
pub mod grants;
pub mod handshake;
pub mod messages;
pub mod wire;

pub use crypto::{FrameCipher, SessionKeys};
pub use grants::{grant, Grant, HostEnvironment};
pub use handshake::{ClientHandshake, HandshakeEvent, HostHandshake};
pub use messages::Proto;
pub use wire::{encode_frame, Frame, FrameSplitter};
