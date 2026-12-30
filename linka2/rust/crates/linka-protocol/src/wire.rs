//! Little-endian wire primitives and length-prefixed frames (PROTOCOL.md §1–3).

#[derive(Debug, Clone, PartialEq)]
pub struct Frame {
    pub channel: u8,
    pub type_: u8,
    pub body: Vec<u8>,
}

#[derive(Default)]
pub struct ByteWriter {
    pub data: Vec<u8>,
}

impl ByteWriter {
    pub fn new() -> Self {
        Self::default()
    }
    pub fn u8(&mut self, v: u8) {
        self.data.push(v);
    }
    pub fn u16(&mut self, v: u16) {
        self.data.extend_from_slice(&v.to_le_bytes());
    }
    pub fn i16(&mut self, v: i16) {
        self.u16(v as u16);
    }
    pub fn u32(&mut self, v: u32) {
        self.data.extend_from_slice(&v.to_le_bytes());
    }
    pub fn u64(&mut self, v: u64) {
        self.data.extend_from_slice(&v.to_le_bytes());
    }
    pub fn f32(&mut self, v: f32) {
        self.data.extend_from_slice(&v.to_le_bytes());
    }
    pub fn raw(&mut self, b: &[u8]) {
        self.data.extend_from_slice(b);
    }
    pub fn str(&mut self, s: &str) {
        self.u16(s.len() as u16);
        self.raw(s.as_bytes());
    }
    pub fn blob(&mut self, b: &[u8]) {
        self.u32(b.len() as u32);
        self.raw(b);
    }
}

#[derive(Debug)]
pub struct Truncated;

impl std::fmt::Display for Truncated {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("truncated frame body")
    }
}

impl std::error::Error for Truncated {}

pub struct ByteReader<'a> {
    data: &'a [u8],
    pos: usize,
}

impl<'a> ByteReader<'a> {
    pub fn new(data: &'a [u8]) -> Self {
        Self { data, pos: 0 }
    }
    pub fn remaining(&self) -> usize {
        self.data.len() - self.pos
    }
    pub fn is_at_end(&self) -> bool {
        self.remaining() == 0
    }
    pub fn u8(&mut self) -> Result<u8, Truncated> {
        if self.remaining() < 1 {
            return Err(Truncated);
        }
        let v = self.data[self.pos];
        self.pos += 1;
        Ok(v)
    }
    pub fn u16(&mut self) -> Result<u16, Truncated> {
        let b = self.raw(2)?;
        Ok(u16::from_le_bytes([b[0], b[1]]))
    }
    pub fn i16(&mut self) -> Result<i16, Truncated> {
        Ok(self.u16()? as i16)
    }
    pub fn u32(&mut self) -> Result<u32, Truncated> {
        let b = self.raw(4)?;
        Ok(u32::from_le_bytes([b[0], b[1], b[2], b[3]]))
    }
    pub fn u64(&mut self) -> Result<u64, Truncated> {
        let lo = self.u32()? as u64;
        let hi = self.u32()? as u64;
        Ok(lo | (hi << 32))
    }
    pub fn f32(&mut self) -> Result<f32, Truncated> {
        Ok(f32::from_bits(self.u32()?))
    }
    pub fn raw(&mut self, n: usize) -> Result<&'a [u8], Truncated> {
        if self.remaining() < n {
            return Err(Truncated);
        }
        let s = &self.data[self.pos..self.pos + n];
        self.pos += n;
        Ok(s)
    }
    pub fn str(&mut self) -> Result<String, Box<dyn std::error::Error>> {
        let n = self.u16()? as usize;
        let b = self.raw(n)?;
        Ok(String::from_utf8(b.to_vec())?)
    }
    pub fn blob(&mut self) -> Result<&'a [u8], Truncated> {
        let n = self.u32()? as usize;
        self.raw(n)
    }
}

pub const MAX_FRAME_LENGTH: u32 = 33_554_432;

pub fn encode_frame(frame: &Frame) -> Vec<u8> {
    let mut out = Vec::with_capacity(6 + frame.body.len());
    out.extend_from_slice(&((2 + frame.body.len()) as u32).to_le_bytes());
    out.push(frame.channel);
    out.push(frame.type_);
    out.extend_from_slice(&frame.body);
    out
}

/// Incremental frame splitter for a byte stream.
#[derive(Default)]
pub struct FrameSplitter {
    buffer: Vec<u8>,
}

impl FrameSplitter {
    pub fn new() -> Self {
        Self::default()
    }
    pub fn feed(&mut self, data: &[u8]) -> Result<Vec<Frame>, String> {
        self.buffer.extend_from_slice(data);
        let mut frames = Vec::new();
        while self.buffer.len() >= 4 {
            let len = u32::from_le_bytes([self.buffer[0], self.buffer[1], self.buffer[2], self.buffer[3]]);
            if !(2..=MAX_FRAME_LENGTH).contains(&len) {
                return Err(format!("bad frame length {len}"));
            }
            let total = 4 + len as usize;
            if self.buffer.len() < total {
                break;
            }
            let channel = self.buffer[4];
            let type_ = self.buffer[5];
            let body = self.buffer[6..total].to_vec();
            frames.push(Frame { channel, type_, body });
            self.buffer.drain(..total);
        }
        Ok(frames)
    }
}
