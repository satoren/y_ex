//! The JSON of ContentJSON / ContentEmbed / ContentFormat, mirroring
//! `Yex.Pure.Content.json_decode/1` (Elixir `JSON.decode!/1`) and `json_encode/1`
//! (`JSON.encode!/1` after `to_json_term/1`). Anything this module is not sure to
//! reproduce exactly (invalid input, big integers, floats on encode, large maps)
//! falls back to Elixir.

use crate::atoms;
use crate::budget::tick;
use crate::item::binary;
use crate::reader::MAX_DEPTH;
use crate::seen::Seen;
use crate::{Fallback, R};
use rustler::{Encoder, Env, OwnedBinary, Term, TermType};

// ------------------------------------------------------------------ decoding

pub fn decode<'a>(env: Env<'a>, s: &[u8]) -> R<Term<'a>> {
    let mut p = Parser { s, i: 0, env };
    p.ws();
    let v = p.value(0)?;
    p.ws();
    if p.i != s.len() {
        return Err(Fallback);
    }
    Ok(v)
}

struct Parser<'s, 'a> {
    s: &'s [u8],
    i: usize,
    env: Env<'a>,
}

impl<'s, 'a> Parser<'s, 'a> {
    fn ws(&mut self) {
        while let Some(&c) = self.s.get(self.i) {
            if c == b' ' || c == b'\t' || c == b'\n' || c == b'\r' {
                self.i += 1;
            } else {
                break;
            }
        }
    }

    fn peek(&self) -> R<u8> {
        self.s.get(self.i).copied().ok_or(Fallback)
    }

    fn lit(&mut self, word: &[u8]) -> R<()> {
        if self.s[self.i..].starts_with(word) {
            self.i += word.len();
            Ok(())
        } else {
            Err(Fallback)
        }
    }

    fn value(&mut self, depth: u32) -> R<Term<'a>> {
        tick(1)?;
        let env = self.env;
        let c = self.peek()?;
        if matches!(c, b'{' | b'[') && depth >= MAX_DEPTH {
            return Err(Fallback);
        }
        match c {
            b'{' => {
                self.i += 1;
                let mut seen: Seen<Vec<u8>> = Seen::default();
                let mut keys: Vec<Term<'a>> = Vec::new();
                let mut vals: Vec<Term<'a>> = Vec::new();
                self.ws();
                if self.peek()? == b'}' {
                    self.i += 1;
                } else {
                    loop {
                        self.ws();
                        if self.peek()? != b'"' {
                            return Err(Fallback);
                        }
                        let k = self.string_bytes()?;
                        self.ws();
                        if self.peek()? != b':' {
                            return Err(Fallback);
                        }
                        self.i += 1;
                        self.ws();
                        let v = self.value(depth + 1)?;
                        // the first occurrence of a key wins, as with JSON.decode!/1
                        if seen.insert(&k) {
                            keys.push(bytes_term(env, &k)?);
                            vals.push(v);
                        }
                        self.ws();
                        match self.peek()? {
                            b',' => self.i += 1,
                            b'}' => {
                                self.i += 1;
                                break;
                            }
                            _ => return Err(Fallback),
                        }
                    }
                }
                Term::map_from_term_arrays(env, &keys, &vals).map_err(|_| Fallback)
            }
            b'[' => {
                self.i += 1;
                let mut items: Vec<Term<'a>> = Vec::new();
                self.ws();
                if self.peek()? == b']' {
                    self.i += 1;
                } else {
                    loop {
                        self.ws();
                        items.push(self.value(depth + 1)?);
                        self.ws();
                        match self.peek()? {
                            b',' => self.i += 1,
                            b']' => {
                                self.i += 1;
                                break;
                            }
                            _ => return Err(Fallback),
                        }
                    }
                }
                Ok(items.encode(env))
            }
            b'"' => {
                let b = self.string_bytes()?;
                bytes_term(env, &b)
            }
            b't' => {
                self.lit(b"true")?;
                Ok(atoms::true_().encode(env))
            }
            b'f' => {
                self.lit(b"false")?;
                Ok(atoms::false_().encode(env))
            }
            b'n' => {
                self.lit(b"null")?;
                Ok(atoms::nil().encode(env))
            }
            b'-' | b'0'..=b'9' => self.number(),
            _ => Err(Fallback),
        }
    }

    fn digits(&mut self) -> usize {
        let start = self.i;
        while matches!(self.s.get(self.i), Some(b'0'..=b'9')) {
            self.i += 1;
        }
        self.i - start
    }

    fn number(&mut self) -> R<Term<'a>> {
        let start = self.i;
        if self.s[self.i] == b'-' {
            self.i += 1;
        }
        let int_start = self.i;
        let n = self.digits();
        if n == 0 || (n > 1 && self.s[int_start] == b'0') {
            return Err(Fallback);
        }
        let mut float = false;
        if self.s.get(self.i) == Some(&b'.') {
            self.i += 1;
            if self.digits() == 0 {
                return Err(Fallback);
            }
            float = true;
        }
        if matches!(self.s.get(self.i), Some(b'e') | Some(b'E')) {
            self.i += 1;
            if matches!(self.s.get(self.i), Some(b'+') | Some(b'-')) {
                self.i += 1;
            }
            if self.digits() == 0 {
                return Err(Fallback);
            }
            float = true;
        }
        let text = std::str::from_utf8(&self.s[start..self.i]).map_err(|_| Fallback)?;
        if float {
            let f: f64 = text.parse().map_err(|_| Fallback)?;
            if !f.is_finite() {
                return Err(Fallback);
            }
            Ok(f.encode(self.env))
        } else {
            let n: i64 = text.parse().map_err(|_| Fallback)?;
            Ok(n.encode(self.env))
        }
    }

    /// A JSON string (the cursor is on its opening quote), unescaped to UTF-8.
    fn string_bytes(&mut self) -> R<Vec<u8>> {
        self.i += 1;
        let mut out = Vec::new();
        loop {
            let c = self.peek()?;
            match c {
                b'"' => {
                    self.i += 1;
                    break;
                }
                b'\\' => {
                    self.i += 1;
                    let e = self.peek()?;
                    self.i += 1;
                    match e {
                        b'"' => out.push(b'"'),
                        b'\\' => out.push(b'\\'),
                        b'/' => out.push(b'/'),
                        b'b' => out.push(8),
                        b'f' => out.push(12),
                        b'n' => out.push(b'\n'),
                        b'r' => out.push(b'\r'),
                        b't' => out.push(b'\t'),
                        b'u' => {
                            let hi = self.hex4()?;
                            let cp = if (0xD800..0xDC00).contains(&hi) {
                                if !self.s[self.i..].starts_with(b"\\u") {
                                    return Err(Fallback);
                                }
                                self.i += 2;
                                let lo = self.hex4()?;
                                if !(0xDC00..0xE000).contains(&lo) {
                                    return Err(Fallback);
                                }
                                0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00)
                            } else if (0xDC00..0xE000).contains(&hi) {
                                return Err(Fallback);
                            } else {
                                hi
                            };
                            let ch = char::from_u32(cp).ok_or(Fallback)?;
                            let mut buf = [0u8; 4];
                            out.extend_from_slice(ch.encode_utf8(&mut buf).as_bytes());
                        }
                        _ => return Err(Fallback),
                    }
                }
                0..=0x1F => return Err(Fallback),
                _ => {
                    out.push(c);
                    self.i += 1;
                }
            }
        }
        if std::str::from_utf8(&out).is_err() {
            return Err(Fallback);
        }
        Ok(out)
    }

    fn hex4(&mut self) -> R<u32> {
        let h = self.s.get(self.i..self.i + 4).ok_or(Fallback)?;
        let h = std::str::from_utf8(h).map_err(|_| Fallback)?;
        if !h.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(Fallback);
        }
        self.i += 4;
        u32::from_str_radix(h, 16).map_err(|_| Fallback)
    }
}

pub fn bytes_term<'a>(env: Env<'a>, b: &[u8]) -> R<Term<'a>> {
    let mut ob = OwnedBinary::new(b.len());
    ob.as_mut_slice().copy_from_slice(b);
    Ok(ob.release(env).to_term(env))
}

// ------------------------------------------------------------------ encoding

/// `Content.embed_json/1`: only a ContentJSON may hold `undefined`, which is null here.
pub fn encode_value(out: &mut Vec<u8>, t: Term) -> R<()> {
    encode(out, t, 0)
}

/// `Content.json_encode/1`.
pub fn encode_top(out: &mut Vec<u8>, t: Term) -> R<()> {
    if t == atoms::undefined().encode(t.get_env()) {
        out.extend_from_slice(b"undefined");
        Ok(())
    } else {
        encode(out, t, 0)
    }
}

fn encode(out: &mut Vec<u8>, t: Term, depth: u32) -> R<()> {
    tick(1)?;
    if depth > MAX_DEPTH {
        return Err(Fallback);
    }
    let env = t.get_env();
    match t.get_type() {
        TermType::Atom => {
            // (JSON has none of the others)
            if atoms::nil() == t
                || atoms::undefined() == t
                || atoms::inf() == t
                || atoms::neg_inf() == t
                || atoms::nan() == t
            {
                out.extend_from_slice(b"null")
            } else if atoms::true_() == t {
                out.extend_from_slice(b"true")
            } else if atoms::false_() == t {
                out.extend_from_slice(b"false")
            } else {
                return Err(Fallback);
            }
        }
        TermType::Integer => {
            let n: i64 = t.decode().map_err(|_| Fallback)?;
            out.extend_from_slice(n.to_string().as_bytes());
        }
        TermType::Binary => {
            string(out, binary(t)?.as_slice())?;
        }
        TermType::List => {
            out.push(b'[');
            for (i, el) in t.into_list_iterator().map_err(|_| Fallback)?.enumerate() {
                if i > 0 {
                    out.push(b',');
                }
                encode(out, el, depth + 1)?;
            }
            out.push(b']');
        }
        TermType::Tuple => {
            let els = rustler::types::tuple::get_tuple(t).map_err(|_| Fallback)?;
            if els.len() == 2 && atoms::buffer() == els[0] {
                bytes_as_numbers(out, binary(els[1])?.as_slice())?;
            } else {
                return Err(Fallback);
            }
        }
        TermType::Map => {
            if t.map_get(atoms::struct_().encode(env)).is_ok() {
                return Err(Fallback);
            }
            let size = t.map_size().map_err(|_| Fallback)?;
            if size > 32 {
                return Err(Fallback);
            }
            let mut pairs: Vec<(Vec<u8>, Term)> = Vec::with_capacity(size);
            for (k, v) in rustler::types::map::MapIterator::new(t).ok_or(Fallback)? {
                pairs.push((key_bytes(k)?, v));
            }
            // to_json_term/1 rebuilds the map with string keys, which sorts them
            pairs.sort_by(|a, b| a.0.cmp(&b.0));
            if pairs.windows(2).any(|w| w[0].0 == w[1].0) {
                return Err(Fallback);
            }
            out.push(b'{');
            for (i, (k, v)) in pairs.iter().enumerate() {
                if i > 0 {
                    out.push(b',');
                }
                string(out, k)?;
                out.push(b':');
                encode(out, *v, depth + 1)?;
            }
            out.push(b'}');
        }
        // floats: JSON.encode!/1 prints the shortest round trip form, left to Elixir
        _ => return Err(Fallback),
    }
    Ok(())
}

fn key_bytes(k: Term) -> R<Vec<u8>> {
    match k.get_type() {
        TermType::Binary => Ok(binary(k)?.as_slice().to_vec()),
        TermType::Atom => {
            if k == atoms::nil().encode(k.get_env()) {
                Ok(Vec::new())
            } else {
                Ok(k.atom_to_string().map_err(|_| Fallback)?.into_bytes())
            }
        }
        TermType::Integer => Ok(k
            .decode::<i64>()
            .map_err(|_| Fallback)?
            .to_string()
            .into_bytes()),
        _ => Err(Fallback),
    }
}

/// Bytes have no form in JSON: a list of numbers.
fn bytes_as_numbers(out: &mut Vec<u8>, b: &[u8]) -> R<()> {
    out.push(b'[');
    for (i, chunk) in b.chunks(64).enumerate() {
        tick(1)?;
        for (j, &n) in chunk.iter().enumerate() {
            if i + j > 0 {
                out.push(b',');
            }
            if n >= 100 {
                out.push(b'0' + n / 100);
            }
            if n >= 10 {
                out.push(b'0' + n / 10 % 10);
            }
            out.push(b'0' + n % 10);
        }
    }
    out.push(b']');
    Ok(())
}

fn string(out: &mut Vec<u8>, s: &[u8]) -> R<()> {
    if std::str::from_utf8(s).is_err() {
        return Err(Fallback);
    }
    out.push(b'"');
    for &c in s {
        match c {
            b'"' => out.extend_from_slice(b"\\\""),
            b'\\' => out.extend_from_slice(b"\\\\"),
            b'\n' => out.extend_from_slice(b"\\n"),
            b'\r' => out.extend_from_slice(b"\\r"),
            b'\t' => out.extend_from_slice(b"\\t"),
            8 => out.extend_from_slice(b"\\b"),
            12 => out.extend_from_slice(b"\\f"),
            0..=0x1F => {
                const HEX: &[u8; 16] = b"0123456789ABCDEF";
                out.extend_from_slice(b"\\u00");
                out.push(HEX[(c >> 4) as usize]);
                out.push(HEX[(c & 0xF) as usize]);
            }
            _ => out.push(c),
        }
    }
    out.push(b'"');
    Ok(())
}
