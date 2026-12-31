# Linka Protocol v1

Linka turns an Android phone into (a) a second extended display for a Mac
(**Mode 1 · Extender**) or (b) a low-resolution reference view whose touch surface
drives the Mac cursor like a trackpad (**Mode 2 · ControlView**). Same session,
toggle at runtime. Consumption comes first: one capture/encode pipeline at a time,
input never waits for video, static screens cost ~nothing.

Roles: **client** = Android device (connects, decodes, sends input);
**host** = Mac (listens, creates/captures displays, encodes, injects input).
Test vectors: `vectors.json` (fixed keys/nonces, SAS `695936`).

## 1. Encoding rules

Little-endian everywhere. `u8/u16/u32/u64`, `i16/i32`, `f32` fixed size.
`str` = `u16 byteLength` + UTF-8. `blob` = `u32 byteLength` + bytes.
`bytes[N]` raw. "rest" = remaining frame body.

## 2. Transport

- Mac listens on TCP 37920 with TCP_NODELAY. Only one phone at a time. The CLI also supports reverse connections.
- QR2 (Swift app and Android 0.3+) supplies the host address, port, host ID and a short-lived 32-byte secret. Append ASCII QR2 to HELLO_C for a fresh scan. Use the QR secret as the mode 2 PSK, then send encrypted PAIR with a new durable secret. Saved devices use mode 2 without the marker and with the durable secret. The desktop app rejects unauthenticated connections.

## 3. Framing

`frame := u32 length | u8 channel | u8 type | body`, `length` counts
`channel+type+body`, max 32 MiB. Channels: `0` control, `1` video,
`2` cursor, `3` input. Senders keep one queue per channel and drain
control/input/cursor before video, so input never waits behind a video frame.

### Encryption

After handshake, mode 0 = plain; modes 1/2 = every body replaced by
`AES-256-GCM(key_dir, nonce, body, aad=channel||type)` + 16B tag.
Nonce = `u64 seq` LE + 4 zero bytes; seq per direction from 0.
Keys: `k_h2c` host→client, `k_c2h` client→host.

## 4. Handshake (channel 0, never encrypted)

| type | name | dir | body |
|---|---|---|---|
| 0x01 | HELLO_C | C→H | `"LNKA"`, u16 major=1, u16 minor=0, bytes[16] device_id, str device_name, u8 link (0 loopback,1 net,2 usb), u8 auth_required, bytes[65] client_pub (P-256 uncompressed), bytes[32] client_commit = SHA256(client_nonce) |
| 0x02 | HELLO_H | H→C | `"LNKA"`, u16 1, u16 0, bytes[16] host_id, str host_name, str host_os, u8 auth_mode (0 none,1 SAS,2 paired), bytes[65] host_pub, bytes[32] host_nonce |
| 0x08 | REVEAL | C→H | bytes[32] client_nonce (must be the next frame) |
| 0x06 | SAS_OK | both | empty — sent only after the user confirms the 6-digit code matches |
| 0x03 | AUTH_H | H→C | bytes[32] HMAC(k_confirm, "host"\|\|transcript) |
| 0x04 | AUTH_C | C→H | bytes[32] HMAC(k_confirm, "client"\|\|transcript) |
| 0x05 | AUTH_FAIL | both | u8 reason: 1 bad_version, 2 auth_required, 3 unknown_host, 4 bad_mac, 5 user_rejected, 6 busy, 7 bad_commit |
| 0x07 | PAIR | C→H | bytes[32] pair_secret — first encrypted frame in mode 1; both sides persist it |

`transcript = SHA256(body(HELLO_C) || body(HELLO_H) || body(REVEAL))`.
`sas = u32le(SHA256("linka/2 sas" || transcript)[0..4]) mod 1_000_000` (6 digits, both screens).
Keys: `Z` = ECDH X-coordinate (32B); `psk` = pair_secret in mode 2 else empty;
`okm = HKDF-SHA256(salt=transcript, ikm=Z||psk, info="linka/2 keys", L=96)`;
`k_h2c=okm[0..32]`, `k_c2h=okm[32..64]`, `k_confirm=okm[64..96]`.
The CLI can also confirm SAS for unknown devices. The Mac app requires a valid QR or a saved pairing.

## 5. Session messages

After handshake the client sends `DEVICE_INFO`, then `CONFIG_REQ` whenever it
wants a (new) stream — toggling modes is just a new `CONFIG_REQ`, answered with a
new `CONFIG` + new `stream_id` + keyframe, same session.

### 5.1 Control (0)

| type | name | dir | body |
|---|---|---|---|
| 0x10 | DEVICE_INFO | C→H | u16 screen_w, u16 screen_h (px, current orientation), f32 xdpi, f32 ydpi, f32 max_refresh, u32 codecs (bit0 H.264), u16 max_decode_w, u16 max_decode_h, str model, str os_version |
| 0x11 | CONFIG_REQ | C→H | u16 width, u16 height (0,0 = device screen; in ControlView = bounding box, host fits main-display aspect inside), u16 refresh_hz, u8 codec (1=H.264), u32 bitrate_kbps (0=auto), u8 quality 1–100, u8 flags (bit0 hidpi, bit1 client draws cursor, bit2 mirror), u8 app_mode (0=Extend, 1=ControlView) |
| 0x12 | CONFIG | H→C | u32 stream_id, u16 width, u16 height, u16 refresh_hz, u8 codec, u32 bitrate_kbps, u8 flags (granted), u8 app_mode (granted), u16 logical_w, u16 logical_h (points), u32 host_caps (bit0 virtual display, bit1 clipboard, bit2 trackpad input, bit3 reserved, bit4 selected window, bit5 scoped pointer) |
| 0x13 | MODE_SET | both | u8 app_mode (0 Extend, 1 ControlView) — host may request a switch, client sends CONFIG_REQ |
| 0x14 | PING / 0x15 PONG | both | u32 seq, u64 sender_time_us (PONG echoes) — 1 s cadence, 10 s silence = BYE(error) |
| 0x16 | STATS | C→H | u32 frames_decoded, u32 frames_dropped, u32 avg_decode_us, u32 rtt_us, u32 bytes_received (per second) |
| 0x17 | KEYFRAME_REQ | C→H | empty |
| 0x18 | NOTICE | H→C | u16 code (1 software encoder, 2 capture permission missing, 3 extension blocked, 4 resolution clamped, 5 input permission status, 6 pairing saved, 7 guided Extend setup waiting), str message |
| 0x19 | CLIPBOARD | both | str mime (text/plain), blob data ≤16 MiB |
| 0x1A | BYE | both | u8 reason (0 user, 1 shutdown, 2 error) |
| 0x1B | BRIDGE_ITEM | both | bytes[16] id, u8 source (0 phone, 1 pc), u8 kind (0 text, 1 image, 2 file), u64 timestamp_ms, str filename, str mime, blob content ≤25 MiB |
| 0x1C | BRIDGE_CLEAR | both | empty — clears the shared Bridge feed |
| 0x1D | BRIDGE_SYNC_REQ | C→H | empty — client opened Bridge; host marks it attached and replies with every stored BRIDGE_ITEM (oldest first) |
| 0x1E | BRIDGE_REJECT | H→C | bytes[16] id, str message — a phone-sent BRIDGE_ITEM failed validation (e.g. too large) |
| 0x1F | BRIDGE_REMOVE | H→C | bytes[16] id — oldest item evicted to stay within the Bridge limits |
| 0x22 | BRIDGE_CAPTURE_REQ | C→H | u32 display_id (0 = Mac main display) — ask the host to screenshot a Mac monitor into the feed |
| 0x23 | BRIDGE_CAPTURE_DONE | H→C | empty — screenshot captured and added as a PC image |
| 0x24 | BRIDGE_CAPTURE_ERR | H→C | str message — screenshot failed (e.g. Screen Recording permission) |
| 0x25 | BRIDGE_MONITORS_REQ | C→H | empty |
| 0x26 | BRIDGE_MONITORS | H→C | u8 count (≤8), per display: u32 display_id, str label ("Monitor 1"…) |
| 0x27 | BRIDGE_RECEIPT | H→C | empty after initial sync, or bytes[16] id after successful storage of a phone item |

### 5.2 Video (1)

| type | name | dir | body |
|---|---|---|---|
| 0x20 | VIDEO_FRAME | H→C | u32 stream_id, u32 frame_id, u64 pts_us, u8 flags (bit0 keyframe), rest = Annex-B access unit |
| 0x21 | FRAME_ACK | C→H | u32 stream_id, u32 frame_id, u32 decode_us (cumulative) |

Keyframes carry SPS/PPS in-band; first frame of each `stream_id` is a keyframe.
Host keeps ≤3 frames unacknowledged and skips capturing while at the limit.
`pts_us` is synthetic: `frame_id * 1_000_000 / fps` of the granted stream.

### 5.3 Cursor (2)

Only when `clientCursor` (flag bit1) granted — i.e. ControlView. Positions are
stream pixels. `CURSOR_POS 0x30`: i16 x, i16 y, u8 visible.
`CURSOR_SHAPE 0x31`: reserved, not sent in v1 (cursor is in the video in Extend).

### 5.4 Input (3)

Coordinates normalized `0..65535` over the video image unless stated.
`SCROLL dx/dy` are stream-pixel deltas (positive = content right/down).

| type | name | dir | body |
|---|---|---|---|
| 0x50 | TOUCH | C→H | u8 count, per contact: u8 id, u8 action (0 down,1 move,2 up,3 cancel), u16 x, u16 y, u16 pressure, u16 size, followed after all contacts by u32 stream_id when host_caps bit 5 is set |
| 0x52 | KEY | C→H | u8 action (0 up,1 down), u16 hid_usage, u16 modifiers (bit0 ctrl, bit1 shift, bit2 alt, bit3 meta) |
| 0x53 | TEXT | C→H | str (committed IME text; host types it as Unicode) |
| 0x54 | SCROLL | C→H | u16 x, u16 y, i16 dx, i16 dy, u8 phase (0 begin,1 change,2 end,3 momentum) |
| 0x55 | MOUSE | C→H | u8 action (0 move,1 down,2 up), u8 button (0 left,1 right,2 middle), u16 x, u16 y |
| 0x56 | RELATIVE | C→H | u32 stream_id, u8 action and u8 button as in MOUSE, f32 dx, f32 dy |

**Extend** accepts direct TOUCH only on an isolated Linka desktop. Pinch and
two-finger pan are local. Android inverts the view transform before sending
a tap or drag. The host also accepts legacy unscoped TOUCH packets.

**ControlView** sends RELATIVE with host_caps bit 5. Movement uses fractions
of the main desktop width and height from the current Mac pointer. Clicks
ignore deltas. Legacy hosts receive MOUSE instead. Two fingers scroll.
Hosts discard scoped events from previous streams. KEY and TEXT target the
focused Mac window in both modes.

### 5.5 Bridge (temporary device-to-device transfer)

Bridge exchanges text, screenshots/images and arbitrary files between the paired
phone and Mac over the existing encrypted control channel. A Bridge-only
session sends no CONFIG_REQ, so opening Bridge never creates a virtual display
or starts capture.

- **Limits**: `content` ≤ **25 MiB** per item (validated after decryption; raw
  bytes, no base64/JSON inflation; 25 MiB + metadata + GCM tag fits the 32 MiB
  frame cap with ~7 MiB headroom). The shared feed keeps at most **30 items**
  and **64 MiB** of content; adding beyond that evicts the oldest items and the
  host announces each eviction with `BRIDGE_REMOVE`.
- **Authoritative store**: the Mac host keeps the feed in memory across
  sessions for the same phone. Clear, app quit or a different phone attaching resets this temporary feed. On `BRIDGE_SYNC_REQ` it sends every stored
  item, oldest first. The Mac app and the phone render the same feed.
- **Phone → host**: the phone adds its own item locally right after queueing
  `BRIDGE_ITEM` (id generated on the phone) and does not receive an echo. The
  host validates, rewrites `source=phone`, stores/broadcasts it to the Mac UI,
  and sends an ID-only receipt on success, or replies `BRIDGE_REJECT` with the item id on failure (phone removes it).
- **Host → phone**: items sent or captured on the Mac are stored and pushed
  only if the phone currently has Bridge open (host received `BRIDGE_SYNC_REQ`
  in this session); otherwise they wait in the store for the next sync.
- **Clear**: either side sends `BRIDGE_CLEAR`; the host clears the store and
  notifies both UIs.
- **Capture** (old Linka 1.0 Bridge parity): `BRIDGE_CAPTURE_REQ` asks the Mac
  to capture a monitor (default main display). The host needs Screen Recording
  permission; it replies `BRIDGE_CAPTURE_ERR` with a message on failure,
  otherwise stores a `source=pc, kind=image` PNG or JPEG item, pushes it to the phone
  (if attached) and replies `BRIDGE_CAPTURE_DONE`.
- **UX**: same sections as Linka 1.0 Bridge — Back, title Bridge, Capture +
  Monitor 1/2 selection + Clear, feed of cards (Phone/PC + type + time; text
  with Copy, image preview with Download, file name/size with Download), and a
  composer with text Send and Upload File (25MB max).

## 6. Mode grants (host logic)

- Extend (0) uses the independent virtual desktop at up to 30 fps and a 3840 px edge limit. An unavailable virtual desktop stops capture without automatic mirroring. A user-selected window sets host_caps bit 4. A change of phone orientation sends DEVICE_INFO and can trigger a new CONFIG on an owned virtual display in automatic mode. A change in macOS display settings overrides sensor rotation until automatic mode is selected again or the session ends.
- On a Mac whose main display is not on its default mode and has no compatible saved arrangement, the host may offer a one-time guided setup on the Mac. NOTICE code 7 reports progress/blocking instructions while the temporary Linka display is set up. Receivers must treat code 7 as a blocking wait: show its message, keep the session open, and do not rescan the QR or switch modes automatically. A later CONFIG resumes Extend; code 3 keeps its existing blocked/fallback behavior.
- ControlView (1) fits the main aspect inside 640 px at up to 15 fps, 420 kb/s by default, with a client cursor. A missing capture permission can leave the input session active.

## 7. Versioning

Major breaks compat. Minor only appends fields/message types; receivers ignore
unknown types and trailing bytes.
