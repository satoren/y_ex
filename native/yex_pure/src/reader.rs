use crate::{Fallback, R};

/// lib0 decoder over a byte slice. Every failure is a `Fallback`, so that the Elixir
/// decoder reports malformed input exactly as it always did.
pub struct Reader<'b> {
    pub buf: &'b [u8],
    pub pos: usize,
}

impl<'b> Reader<'b> {
    pub fn new(buf: &'b [u8]) -> Self {
        Reader { buf, pos: 0 }
    }

    #[inline]
    pub fn u8(&mut self) -> R<u8> {
        match self.buf.get(self.pos) {
            Some(b) => {
                self.pos += 1;
                Ok(*b)
            }
            None => Err(Fallback),
        }
    }

    #[inline]
    pub fn var_uint(&mut self) -> R<u64> {
        let mut acc: u64 = 0;
        let mut shift = 0u32;
        loop {
            let b = self.u8()?;
            let v = (b & 0x7F) as u64;
            if shift >= 64 || (shift > 0 && v >> (64 - shift) != 0) {
                return Err(Fallback);
            }
            acc |= v << shift;
            if b & 0x80 == 0 {
                return Ok(acc);
            }
            shift += 7;
        }
    }

    /// A client id. Larger ones are an error (`Lib0.read_client/1`).
    #[inline]
    pub fn client(&mut self) -> R<u64> {
        safe(self.var_uint()?)
    }

    /// Signed lib0 integer. Magnitudes past i64 fall back.
    pub fn var_int(&mut self) -> R<i64> {
        let b = self.u8()?;
        let sign = b & 0x40 != 0;
        let mut n = (b & 0x3F) as u64;
        if b & 0x80 != 0 {
            let more = self.var_uint()?;
            if more > (u64::MAX >> 6) {
                return Err(Fallback);
            }
            n |= more << 6;
        }
        if n > i64::MAX as u64 {
            return Err(Fallback);
        }
        Ok(if sign { -(n as i64) } else { n as i64 })
    }

    /// A length prefixed byte string, as (offset, length) into the buffer.
    #[inline]
    /// Like `var_bytes` for what must be UTF-8 (`Lib0.read_text/1`).
    pub fn text(&mut self) -> R<(usize, usize)> {
        let (o, l) = self.var_bytes()?;
        match std::str::from_utf8(&self.buf[o..o + l]) {
            Ok(_) => Ok((o, l)),
            Err(_) => Err(Fallback),
        }
    }

    pub fn var_bytes(&mut self) -> R<(usize, usize)> {
        let len = self.var_uint()?;
        let len = usize::try_from(len).map_err(|_| Fallback)?;
        let start = self.pos;
        let end = start.checked_add(len).ok_or(Fallback)?;
        if end > self.buf.len() {
            return Err(Fallback);
        }
        self.pos = end;
        Ok((start, len))
    }

    pub fn take(&mut self, n: usize) -> R<&'b [u8]> {
        let end = self.pos.checked_add(n).ok_or(Fallback)?;
        if end > self.buf.len() {
            return Err(Fallback);
        }
        let s = &self.buf[self.pos..end];
        self.pos = end;
        Ok(s)
    }
}

/// What JavaScript counts exactly: the limit of client ids, and of integers in an `Any`.
#[inline]
pub fn safe(n: u64) -> R<u64> {
    if n <= 9_007_199_254_740_991 {
        Ok(n)
    } else {
        Err(Fallback)
    }
}

/// Clocks are u32 in yrs: a struct or delete range must not reach past that.
#[inline]
pub fn clock_end(clock: u64, len: u64) -> R<u64> {
    match clock.checked_add(len) {
        Some(end) if end <= u32::MAX as u64 => Ok(end),
        _ => Err(Fallback),
    }
}

/// Arrays and maps may nest this deep in `Any` and JSON values. The code reading and
/// writing them is recursive, and overflowing the stack of a NIF kills the whole VM.
pub const MAX_DEPTH: u32 = 512;

/// UTF-16 length of valid UTF-8.
#[inline]
pub fn utf16_len(s: &[u8]) -> u64 {
    let mut n = 0u64;
    for &b in s {
        if b & 0xC0 != 0x80 {
            n += 1;
        }
        if b >= 0xF0 {
            n += 1;
        }
    }
    n
}
