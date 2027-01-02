//! Update v2, mirroring `Yex.Pure.UpdateV2`: `decode/1`, `encode_state_as_update/2` and
//! `encode_decoded/3` (sorted structs). Same fallback rules as the v1 code.

use crate::any::{self, sub};
use crate::atoms;
use crate::budget::tick;
use crate::decode::{timed, wrap, xml_kind};
use crate::encode::{byte_at16, client_structs, content_ref, ranges};
use crate::item;
use crate::json;
use crate::reader::{clock_end, safe, utf16_len, Reader};
use crate::term::{make_tuple, tag};
use crate::writer;
use crate::{Fallback, R};
use rustler::{Binary, Encoder, Env, OwnedBinary, Term};
use std::collections::HashMap;

// ================================================================== column decoders

pub(crate) struct Rle<'b> {
    r: Reader<'b>,
    s: u64,
    count: i64,
}

impl<'b> Rle<'b> {
    pub(crate) fn read(&mut self) -> R<u64> {
        if self.count == 0 {
            let v = self.r.u8()? as u64;
            let count = if self.r.pos >= self.r.buf.len() {
                -1
            } else {
                self.r.var_uint()? as i64 + 1
            };
            self.s = v;
            self.count = count - 1;
            Ok(v)
        } else {
            self.count -= 1;
            Ok(self.s)
        }
    }
}

/// lib0 signed var int as (abs, negative).
fn read_signed(r: &mut Reader) -> R<(u64, bool)> {
    let b = r.u8()?;
    let mut abs = (b & 63) as u64;
    let neg = b & 0x40 != 0;
    if b & 0x80 != 0 {
        let more = r.var_uint()?;
        if more > (u64::MAX >> 6) {
            return Err(Fallback);
        }
        abs |= more << 6;
    }
    Ok((abs, neg))
}

pub(crate) struct UintRle<'b> {
    r: Reader<'b>,
    s: u64,
    count: u64,
}

impl<'b> UintRle<'b> {
    pub(crate) fn read(&mut self) -> R<u64> {
        if self.count == 0 {
            let (abs, neg) = read_signed(&mut self.r)?;
            let count = if neg {
                self.r.var_uint()?.checked_add(2).ok_or(Fallback)?
            } else {
                1
            };
            self.s = abs;
            self.count = count - 1;
            Ok(abs)
        } else {
            self.count -= 1;
            Ok(self.s)
        }
    }
}

pub(crate) struct DiffRle<'b> {
    r: Reader<'b>,
    s: i64,
    count: u64,
    diff: i64,
}

impl<'b> DiffRle<'b> {
    pub(crate) fn read(&mut self) -> R<i64> {
        if self.count == 0 {
            let (abs, neg) = read_signed(&mut self.r)?;
            if abs > i64::MAX as u64 {
                return Err(Fallback);
            }
            let v = if neg { -(abs as i64) } else { abs as i64 };
            let has_count = v & 1 == 1;
            let diff = v.div_euclid(2);
            let count = if has_count {
                self.r.var_uint()?.checked_add(2).ok_or(Fallback)?
            } else {
                1
            };
            self.s = self.s.checked_add(diff).ok_or(Fallback)?;
            self.diff = diff;
            self.count = count - 1;
        } else {
            self.s = self.s.checked_add(self.diff).ok_or(Fallback)?;
            self.count -= 1;
        }
        Ok(self.s)
    }

    pub(crate) fn read_u(&mut self) -> R<u64> {
        let v = self.read()?;
        u64::try_from(v).map_err(|_| Fallback)
    }
}

/// The columns are run-length encoded, so a few bytes can describe billions of structs.
/// A payload may decode to this many elements (structs and JSON values), as in
/// `Yex.Pure.UpdateV2`.
const ELEMENT_LIMIT: u64 = 100_000;
const ELEMENTS_PER_BYTE: u64 = 16;

pub(crate) struct Dec<'a, 'b> {
    env: Env<'a>,
    bin: &'b Binary<'a>,
    pub(crate) key_clock: DiffRle<'b>,
    pub(crate) client: UintRle<'b>,
    pub(crate) left: DiffRle<'b>,
    pub(crate) right: DiffRle<'b>,
    pub(crate) info: Rle<'b>,
    // joined strings: absolute byte position and end in `bin`
    pub(crate) str_pos: usize,
    pub(crate) str_end: usize,
    pub(crate) str_lens: UintRle<'b>,
    pub(crate) parent: Rle<'b>,
    pub(crate) type_ref: UintRle<'b>,
    pub(crate) len: UintRle<'b>,
    pub(crate) rest: Reader<'b>,
    pub(crate) keys: Vec<Term<'a>>,
    elements: u64,
}

fn column<'b>(buf: &'b [u8], r: &mut Reader) -> R<Reader<'b>> {
    let (o, l) = r.var_bytes()?;
    Ok(Reader {
        buf: &buf[..o + l],
        pos: o,
    })
}

impl<'a, 'b> Dec<'a, 'b> {
    pub(crate) fn new(env: Env<'a>, bin: &'b Binary<'a>) -> R<Self> {
        let buf = bin.as_slice();
        let mut r = Reader::new(buf);
        r.var_uint()?;
        let kc = column(buf, &mut r)?;
        let cl = column(buf, &mut r)?;
        let lc = column(buf, &mut r)?;
        let rc = column(buf, &mut r)?;
        let inf = column(buf, &mut r)?;
        let mut st = column(buf, &mut r)?;
        let pi = column(buf, &mut r)?;
        let tr = column(buf, &mut r)?;
        let ln = column(buf, &mut r)?;
        let (so, sl) = st.var_bytes()?;
        if std::str::from_utf8(&buf[so..so + sl]).is_err() {
            return Err(Fallback);
        }
        Ok(Dec {
            env,
            bin,
            key_clock: DiffRle {
                r: kc,
                s: 0,
                count: 0,
                diff: 0,
            },
            client: UintRle {
                r: cl,
                s: 0,
                count: 0,
            },
            left: DiffRle {
                r: lc,
                s: 0,
                count: 0,
                diff: 0,
            },
            right: DiffRle {
                r: rc,
                s: 0,
                count: 0,
                diff: 0,
            },
            info: Rle {
                r: inf,
                s: 0,
                count: 0,
            },
            str_pos: so,
            str_end: so + sl,
            str_lens: UintRle {
                r: st,
                s: 0,
                count: 0,
            },
            parent: Rle {
                r: pi,
                s: 0,
                count: 0,
            },
            type_ref: UintRle {
                r: tr,
                s: 0,
                count: 0,
            },
            len: UintRle {
                r: ln,
                s: 0,
                count: 0,
            },
            rest: r,
            keys: Vec::new(),
            elements: ELEMENT_LIMIT + ELEMENTS_PER_BYTE * buf.len() as u64,
        })
    }

    /// Takes `n` elements off the budget.
    pub(crate) fn consume(&mut self, n: u64) -> R<()> {
        self.elements = self.elements.checked_sub(n).ok_or(Fallback)?;
        tick(1)
    }

    /// Next string off the string column as (offset, byte length) in `bin`.
    pub(crate) fn str_range(&mut self) -> R<(usize, usize)> {
        let n = self.str_lens.read()?;
        let remaining = &self.bin.as_slice()[self.str_pos..self.str_end];
        let (b, mid) = byte_at16(remaining, n);
        if mid {
            return Err(Fallback);
        }
        let b = b.min(remaining.len());
        let o = self.str_pos;
        self.str_pos += b;
        Ok((o, b))
    }

    /// Next string off the string column (its length is in UTF-16 units), as a
    /// sub-binary, with its bytes.
    fn str(&mut self) -> R<(Term<'a>, &'b [u8])> {
        let n = self.str_lens.read()?;
        let all: &'b [u8] = self.bin.as_slice();
        let remaining = &all[self.str_pos..self.str_end];
        let (b, mid) = byte_at16(remaining, n);
        if mid {
            return Err(Fallback);
        }
        let b = b.min(remaining.len());
        let o = self.str_pos;
        self.str_pos += b;
        Ok((sub(self.env, self.bin, o, b)?, &all[o..o + b]))
    }

    /// A client id. Larger ones are an error (`Lib0.check_client!/1`).
    pub(crate) fn read_client(&mut self) -> R<u64> {
        safe(self.client.read()?)
    }

    fn left_id(&mut self) -> R<Term<'a>> {
        let c = self.read_client()?;
        let k = self.left.read_u()?;
        Ok(make_tuple(
            self.env,
            &[c.encode(self.env), k.encode(self.env)],
        ))
    }

    fn right_id(&mut self) -> R<Term<'a>> {
        let c = self.read_client()?;
        let k = self.right.read_u()?;
        Ok(make_tuple(
            self.env,
            &[c.encode(self.env), k.encode(self.env)],
        ))
    }

    pub(crate) fn key(&mut self) -> R<Term<'a>> {
        let kc = self.key_clock.read()?;
        if kc >= 0 && (kc as usize) < self.keys.len() {
            return Ok(self.keys[kc as usize]);
        }
        let (k, _) = self.str()?;
        self.keys.push(k);
        Ok(k)
    }
}

/// `known`: as for decode_update_v1, the receiver's own encoded (v2) delete set.
#[rustler::nif]
fn decode_update_v2<'a>(env: Env<'a>, bin: Binary<'a>, known: Binary<'a>) -> Term<'a> {
    timed(env, || decode(env, &bin, known.as_slice()))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn decode_update_v2_dirty<'a>(env: Env<'a>, bin: Binary<'a>, known: Binary<'a>) -> Term<'a> {
    wrap(env, decode(env, &bin, known.as_slice()))
}

fn decode<'a>(env: Env<'a>, bin: &Binary<'a>, known: &[u8]) -> R<Term<'a>> {
    let mut d = Dec::new(env, bin)?;
    let nil = atoms::nil().encode(env);

    let n = d.rest.var_uint()?;
    let mut order: Vec<u64> = Vec::new();
    let mut by_client: HashMap<u64, Vec<Term<'a>>> = HashMap::new();
    for _ in 0..n {
        let num = d.rest.var_uint()?;
        let client = d.read_client()?;
        let mut clock = d.rest.var_uint()?;
        tick(1)?;
        by_client.entry(client).or_insert_with(|| {
            order.push(client);
            Vec::new()
        });
        for _ in 0..num {
            d.consume(1)?;
            let info = d.info.read()? as u8;
            let id = make_tuple(env, &[client.encode(env), clock.encode(env)]);
            let (st, len) = match info & 0x1F {
                0 | 10 => {
                    let (len, kind) = if info & 0x1F == 0 {
                        (d.len.read()?, atoms::gc())
                    } else {
                        (d.rest.var_uint()?, atoms::skip())
                    };
                    (
                        make_tuple(env, &[kind.encode(env), id, len.encode(env)]),
                        len,
                    )
                }
                cref => {
                    let origin = if info & 0x80 != 0 { d.left_id()? } else { nil };
                    let right_origin = if info & 0x40 != 0 { d.right_id()? } else { nil };
                    let cant_copy = info & 0xC0 == 0;
                    let parent = if cant_copy {
                        if d.parent.read()? == 1 {
                            let (name, _) = d.str()?;
                            make_tuple(env, &[atoms::root().encode(env), name])
                        } else {
                            let pid = d.left_id()?;
                            make_tuple(env, &[atoms::id().encode(env), pid])
                        }
                    } else {
                        nil
                    };
                    let parent_sub = if cant_copy && info & 0x20 != 0 {
                        d.str()?.0
                    } else {
                        nil
                    };
                    let (content, len) = read_content(&mut d, cref)?;
                    let vals = [
                        id,
                        len.encode(env),
                        origin,
                        right_origin,
                        parent,
                        parent_sub,
                        content,
                    ];
                    (make_tuple(env, &vals), len)
                }
            };
            by_client.get_mut(&client).unwrap().push(st);
            clock = clock_end(clock, len)?;
        }
    }
    let ckeys: Vec<Term<'a>> = order.iter().map(|c| c.encode(env)).collect();
    let cvals: Vec<Term<'a>> = order.iter().map(|c| by_client[c].encode(env)).collect();
    let clients = Term::map_from_term_arrays(env, &ckeys, &cvals).map_err(|_| Fallback)?;

    // delete set (skipped when it is the receiver's own, see decode_update_v1)
    if !known.is_empty() && d.rest.buf[d.rest.pos..].starts_with(known) {
        d.rest.pos += known.len();
        let pos = d.rest.pos;
        let rest = sub(env, bin, pos, bin.len() - pos)?;
        return Ok(make_tuple(env, &[clients, Term::map_new(env), rest]));
    }
    let r = &mut d.rest;
    let n = r.var_uint()?;
    let mut order: Vec<u64> = Vec::new();
    let mut ds: HashMap<u64, Vec<Term<'a>>> = HashMap::new();
    for _ in 0..n {
        let client = r.client()?;
        let m = r.var_uint()?;
        let mut cur: u64 = 0;
        let list = ds.entry(client).or_insert_with(|| {
            order.push(client);
            Vec::new()
        });
        for _ in 0..m {
            tick(1)?;
            let diff = r.var_uint()?;
            let len1 = r.var_uint()?;
            let k = cur.checked_add(diff).ok_or(Fallback)?;
            let len = len1.checked_add(1).ok_or(Fallback)?;
            list.push(make_tuple(env, &[k.encode(env), len.encode(env)]));
            cur = clock_end(k, len)?;
        }
    }
    let dkeys: Vec<Term<'a>> = order.iter().map(|c| c.encode(env)).collect();
    let dvals: Vec<Term<'a>> = order.iter().map(|c| ds[c].encode(env)).collect();
    let ds = Term::map_from_term_arrays(env, &dkeys, &dvals).map_err(|_| Fallback)?;

    let pos = d.rest.pos;
    let rest = sub(env, bin, pos, bin.len() - pos)?;
    Ok(make_tuple(env, &[clients, ds, rest]))
}

fn read_content<'a>(d: &mut Dec<'a, '_>, cref: u8) -> R<(Term<'a>, u64)> {
    let env = d.env;
    let nil = atoms::nil().encode(env);
    Ok(match cref {
        1 => {
            let l = d.len.read()?;
            (tag(env, atoms::deleted(), &[]), l)
        }
        2 => {
            let n = d.len.read()?;
            d.consume(n)?;
            let mut items = Vec::with_capacity((n as usize).min(4096));
            for _ in 0..n {
                tick(1)?;
                let (_, s) = d.str()?;
                items.push(if s == b"undefined" {
                    atoms::undefined().encode(env)
                } else {
                    json::decode(env, s)?
                });
            }
            (tag(env, atoms::json(), &[items.encode(env)]), n)
        }
        3 => {
            let (o, l) = d.rest.var_bytes()?;
            (tag(env, atoms::binary(), &[sub(env, d.bin, o, l)?]), 1)
        }
        4 => {
            let (t, s) = d.str()?;
            (tag(env, atoms::string(), &[t]), utf16_len(s))
        }
        5 => {
            let v = any::read(env, d.bin, &mut d.rest)?;
            (tag(env, atoms::embed(), &[v]), 1)
        }
        6 => {
            let k = d.key()?;
            let v = any::read(env, d.bin, &mut d.rest)?;
            (tag(env, atoms::format(), &[k, v]), 1)
        }
        7 => {
            let tref = d.type_ref.read()?;
            let kind = match tref {
                0 => atoms::array(),
                1 => atoms::map(),
                2 => atoms::text(),
                3 | 5 => {
                    let t = d.key()?;
                    return Ok((
                        tag(env, atoms::type_(), &[xml_kind(tref).encode(env), t]),
                        1,
                    ));
                }
                4 => atoms::xml_fragment(),
                6 => atoms::xml_text(),
                // weak links, and what is unknown
                _ => return Err(Fallback),
            };
            (tag(env, atoms::type_(), &[kind.encode(env), nil]), 1)
        }
        8 => {
            let n = d.len.read()?;
            let mut items = Vec::with_capacity((n as usize).min(4096));
            for _ in 0..n {
                items.push(any::read(env, d.bin, &mut d.rest)?);
            }
            (tag(env, atoms::any(), &[items.encode(env)]), n)
        }
        9 => {
            let (g, _) = d.str()?;
            let opts = any::read(env, d.bin, &mut d.rest)?;
            (tag(env, atoms::doc(), &[g, opts]), 1)
        }
        _ => return Err(Fallback),
    })
}

// ================================================================== column encoders

fn signed(out: &mut Vec<u8>, abs: u64, neg: bool) {
    out.push(if abs > 63 { 0x80 } else { 0 } | if neg { 0x40 } else { 0 } | (abs & 63) as u8);
    let mut n = abs >> 6;
    while n > 127 {
        out.push(0x80 | (n & 127) as u8);
        n >>= 7;
    }
    if n > 0 {
        out.push(n as u8);
    }
}

fn int(out: &mut Vec<u8>, v: i64) {
    signed(out, v.unsigned_abs(), v < 0)
}

fn enc_rle(values: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    let mut last = 0u8;
    let mut count = 0u64;
    for &v in values {
        if count > 0 && v == last {
            count += 1;
        } else {
            if count > 0 {
                writer::var_uint(&mut out, count - 1);
            }
            out.push(v);
            last = v;
            count = 1;
        }
    }
    out
}

fn enc_uint(values: &[u64]) -> Vec<u8> {
    let mut out = Vec::new();
    let (mut s, mut count) = (0u64, 0u64);
    let flush = |out: &mut Vec<u8>, s: u64, count: u64| match count {
        0 => {}
        1 => signed(out, s, false),
        _ => {
            signed(out, s, true);
            writer::var_uint(out, count - 2);
        }
    };
    for &v in values {
        if v == s {
            count += 1;
        } else {
            flush(&mut out, s, count);
            s = v;
            count = 1;
        }
    }
    flush(&mut out, s, count);
    out
}

fn enc_diff(values: &[i64]) -> Vec<u8> {
    let mut out = Vec::new();
    let (mut s, mut count, mut diff) = (0i64, 0u64, 0i64);
    let flush = |out: &mut Vec<u8>, count: u64, diff: i64| match count {
        0 => {}
        1 => int(out, diff * 2),
        _ => {
            int(out, diff * 2 + 1);
            writer::var_uint(out, count - 2);
        }
    };
    for &v in values {
        if count > 0 && diff == v - s {
            s = v;
            count += 1;
        } else {
            flush(&mut out, count, diff);
            diff = v - s;
            s = v;
            count = 1;
        }
    }
    flush(&mut out, count, diff);
    out
}

#[derive(Default)]
struct Enc {
    key_clock: Vec<i64>,
    client: Vec<u64>,
    left: Vec<i64>,
    right: Vec<i64>,
    info: Vec<u8>,
    strs: Vec<u8>,
    str_lens: Vec<u64>,
    parent: Vec<u8>,
    type_ref: Vec<u64>,
    len: Vec<u64>,
    rest: Vec<u8>,
    keys: i64,
}

impl Enc {
    fn str(&mut self, s: &[u8]) {
        self.strs.extend_from_slice(s);
        self.str_lens.push(utf16_len(s));
    }

    fn key(&mut self, s: &[u8]) {
        self.key_clock.push(self.keys);
        self.keys += 1;
        self.str(s);
    }

    fn left_id(&mut self, t: Term) -> R<()> {
        let (c, k) = written_id(t)?;
        self.client.push(c);
        self.left.push(k);
        Ok(())
    }

    fn finish(self, head: &[u8], ds: &[u8]) -> Vec<u8> {
        let mut out = vec![0u8];
        let mut strings = Vec::new();
        writer::var_bytes(&mut strings, &self.strs);
        strings.extend_from_slice(&enc_uint(&self.str_lens));
        for col in [
            enc_diff(&self.key_clock),
            enc_uint(&self.client),
            enc_diff(&self.left),
            enc_diff(&self.right),
            enc_rle(&self.info),
            strings,
            enc_rle(&self.parent),
            enc_uint(&self.type_ref),
            enc_uint(&self.len),
        ] {
            writer::var_bytes(&mut out, &col);
        }
        out.extend_from_slice(head);
        out.extend_from_slice(&self.rest);
        out.extend_from_slice(ds);
        out
    }
}

/// An id for the columns, which hold twice the difference between two clocks.
fn written_id(t: Term) -> R<(u64, i64)> {
    let (c, k): (u64, i64) = t.decode().map_err(|_| Fallback)?;
    if k > i64::MAX / 4 {
        return Err(Fallback);
    }
    Ok((c, k))
}

struct Cx<'a> {
    env: Env<'a>,
}

fn get<'a>(m: Term<'a>, k: rustler::Atom) -> R<Term<'a>> {
    m.map_get(k.encode(m.get_env())).map_err(|_| Fallback)
}

/// A struct to write: a store item record or a decoded struct map.
#[derive(Clone, Copy)]
enum Src<'a> {
    Rec(item::Rec<'a>),
    Map(Term<'a>),
}

impl<'a> Src<'a> {
    #[inline]
    fn get(&self, i: usize, k: rustler::Atom) -> R<Term<'a>> {
        match self {
            Src::Rec(r) => Ok(r.get(i)),
            Src::Map(m) => get(*m, k),
        }
    }
}

/// Writes one struct: a store item (gc when its content is `{:gc}`) or a decoded
/// struct map (`kind` :gc / :skip / :item), from `offset` on.
fn write_struct<'a>(
    cx: &Cx<'a>,
    e: &mut Enc,
    st: Src<'a>,
    client: u64,
    clock: u64,
    len: u64,
    offset: u64,
) -> R<()> {
    tick(1)?;
    let env = cx.env;
    let kind = match st {
        Src::Map(m) => m.map_get(atoms::kind().encode(env)).ok(),
        Src::Rec(_) => None,
    };
    if let Some(kind) = kind {
        if atoms::skip() == kind {
            e.info.push(10);
            writer::var_uint(&mut e.rest, len - offset);
            return Ok(());
        }
        if atoms::gc() == kind {
            e.info.push(0);
            e.len.push(len - offset);
            return Ok(());
        }
    }
    let content = st.get(item::CONTENT, atoms::content())?;
    let (ca, cn) = item::small_tuple(content).ok_or(Fallback)?;
    let c = &ca[..cn];
    if c.is_empty() {
        return Err(Fallback);
    }
    let ctag = c[0];
    if atoms::gc() == ctag {
        e.info.push(0);
        e.len.push(len - offset);
        return Ok(());
    }

    let origin = st.get(item::ORIGIN, atoms::origin())?;
    let right_origin = st.get(item::RIGHT_ORIGIN, atoms::right_origin())?;
    let parent_sub = st.get(item::PARENT_SUB, atoms::parent_sub())?;
    let has_origin = offset > 0 || atoms::nil() != origin;
    let has_ro = atoms::nil() != right_origin;
    let has_ps = atoms::nil() != parent_sub;
    let cref = content_ref(env, ctag)?;
    if cref == 11 {
        return Err(Fallback);
    }
    e.info.push(
        cref | if has_origin { 0x80 } else { 0 }
            | if has_ro { 0x40 } else { 0 }
            | if has_ps { 0x20 } else { 0 },
    );

    if offset > 0 {
        e.client.push(client);
        e.left.push((clock + offset - 1) as i64);
    } else if has_origin {
        e.left_id(origin)?;
    }
    if has_ro {
        let (rc, rk) = written_id(right_origin)?;
        e.client.push(rc);
        e.right.push(rk);
    }
    if !has_origin && !has_ro {
        let parent = st.get(item::PARENT, atoms::parent())?;
        if atoms::nil() == parent {
            e.parent.push(1);
            e.str(b"");
        } else {
            let (p, 2) = item::small_tuple(parent).ok_or(Fallback)? else {
                return Err(Fallback);
            };
            if atoms::root() == p[0] {
                let name = item::binary(p[1])?;
                e.parent.push(1);
                e.str(name.as_slice());
            } else if atoms::id() == p[0] || atoms::item() == p[0] {
                e.parent.push(0);
                e.left_id(p[1])?;
            } else {
                return Err(Fallback);
            }
        }
        if has_ps {
            let ps = item::binary(parent_sub)?;
            e.str(ps.as_slice());
        }
    }
    write_content(cx, e, ctag, c, len, offset)
}

fn write_content<'a>(
    _cx: &Cx<'a>,
    e: &mut Enc,
    ctag: Term<'a>,
    c: &[Term<'a>],
    len: u64,
    offset: u64,
) -> R<()> {
    let arity = c.len();
    if atoms::deleted() == ctag {
        e.len.push(len - offset);
    } else if atoms::string() == ctag && arity == 2 {
        let s = item::binary(c[1])?;
        let s = s.as_slice();
        if offset == 0 {
            e.str(s);
        } else {
            match byte_at16(s, offset) {
                (b, false) => e.str(&s[b.min(s.len())..]),
                (b, true) => {
                    let rest = s.get(b + 4..).ok_or(Fallback)?;
                    let mut v = "\u{FFFD}".as_bytes().to_vec();
                    v.extend_from_slice(rest);
                    e.str(&v);
                }
            }
        }
    } else if (atoms::any() == ctag || atoms::json() == ctag) && arity == 2 {
        let n = c[1].list_length().map_err(|_| Fallback)? as u64;
        let skip = offset.min(n);
        e.len.push(n - skip);
        let is_any = atoms::any() == ctag;
        for el in c[1]
            .into_list_iterator()
            .map_err(|_| Fallback)?
            .skip(skip as usize)
        {
            if is_any {
                any::write(&mut e.rest, el)?;
            } else {
                let mut j = Vec::new();
                json::encode_top(&mut j, el)?;
                e.str(&j);
            }
        }
    } else if (atoms::any_chunks() == ctag || atoms::json_chunks() == ctag) && arity == 3 {
        let is_any = atoms::any_chunks() == ctag;
        let vals = any::chunk_values(c[1])?;
        let skip = (offset as usize).min(vals.len());
        e.len.push((vals.len() - skip) as u64);
        for el in &vals[skip..] {
            if is_any {
                any::write(&mut e.rest, *el)?;
            } else {
                let mut j = Vec::new();
                json::encode_top(&mut j, *el)?;
                e.str(&j);
            }
        }
    } else if offset > 0 {
        return Err(Fallback);
    } else if atoms::binary() == ctag && arity == 2 {
        let b = item::binary(c[1])?;
        writer::var_bytes(&mut e.rest, b.as_slice());
    } else if atoms::embed() == ctag && arity == 2 {
        any::write(&mut e.rest, c[1])?;
    } else if atoms::format() == ctag && arity == 3 {
        let k = item::binary(c[1])?;
        e.key(k.as_slice());
        any::write(&mut e.rest, c[2])?;
    } else if atoms::type_() == ctag && arity == 3 {
        let (kind, t) = (c[1], c[2]);
        if atoms::xml_element() == kind || atoms::xml_hook() == kind {
            let tb = item::binary(t)?;
            e.type_ref
                .push(if atoms::xml_element() == kind { 3 } else { 5 });
            e.key(tb.as_slice());
        } else if atoms::weak_link() == kind {
            let tb = item::binary(t)?;
            e.type_ref.push(7);
            e.rest.extend_from_slice(tb.as_slice());
        } else {
            let r = if atoms::array() == kind {
                0
            } else if atoms::map() == kind {
                1
            } else if atoms::text() == kind {
                2
            } else if atoms::xml_fragment() == kind {
                4
            } else if atoms::xml_text() == kind {
                6
            } else {
                15
            };
            e.type_ref.push(r);
        }
    } else if atoms::doc() == ctag && arity == 3 {
        let g = item::binary(c[1])?;
        e.str(g.as_slice());
        any::write(&mut e.rest, c[2])?;
    } else {
        return Err(Fallback);
    }
    Ok(())
}

fn to_binary<'a>(env: Env<'a>, v: &[u8]) -> Term<'a> {
    let mut ob = OwnedBinary::new(v.len());
    ob.as_mut_slice().copy_from_slice(v);
    ob.release(env).to_term(env)
}

/// `UpdateV2.encode_state_as_update/2` from the store. `clients` as for v1;
/// `ds` is the delete set already encoded by `UpdateV2.encode_ds/1`.
#[rustler::nif]
fn encode_store_v2_nif<'a>(
    env: Env<'a>,
    items: Term<'a>,
    index: Term<'a>,
    clients: Term<'a>,
    ds: Binary<'a>,
    most: bool,
) -> Term<'a> {
    timed(env, || {
        encode_store(env, items, index, clients, ds.as_slice(), most)
    })
}

#[rustler::nif(schedule = "DirtyCpu")]
fn encode_store_v2_dirty<'a>(
    env: Env<'a>,
    items: Term<'a>,
    index: Term<'a>,
    clients: Term<'a>,
    ds: Binary<'a>,
    most: bool,
) -> Term<'a> {
    wrap(
        env,
        encode_store(env, items, index, clients, ds.as_slice(), most),
    )
}

fn encode_store<'a>(
    env: Env<'a>,
    items: Term<'a>,
    index: Term<'a>,
    clients: Term<'a>,
    ds: &[u8],
    most: bool,
) -> R<Term<'a>> {
    let clients = &ranges(clients)?[..];
    let cx = Cx { env };
    let mut e = Enc::default();
    let mut ncl = 0u64;
    let structs = client_structs(env, items, index, clients, most)?;
    for (&(client, clock, _), list) in clients.iter().zip(structs) {
        // (start, item, offset) or a skip of the given length
        let mut entries: Vec<(u64, Option<item::Rec<'a>>, u64, u64)> = Vec::new();
        let mut pos = clock;
        for (k, it) in list {
            let it = item::rec(it)?;
            let len = it.len()?;
            if k + len <= pos {
                continue;
            }
            if k > pos {
                entries.push((pos, None, k - pos, 0));
                entries.push((k, Some(it), len, 0));
            } else {
                entries.push((k, Some(it), len, pos - k));
            }
            pos = k + len;
        }
        if entries.is_empty() {
            continue;
        }
        ncl += 1;
        writer::var_uint(&mut e.rest, entries.len() as u64);
        e.client.push(client);
        writer::var_uint(&mut e.rest, clock);
        for (k, it, len, off) in entries {
            match it {
                None => {
                    e.info.push(10);
                    writer::var_uint(&mut e.rest, len);
                }
                Some(it) => write_struct(&cx, &mut e, Src::Rec(it), client, k, len, off)?,
            }
        }
    }
    let mut head = Vec::new();
    writer::var_uint(&mut head, ncl);
    Ok(to_binary(env, &e.finish(&head, ds)))
}

/// `UpdateV2.encode_decoded/3` for `[{client, sorted_structs}]` (non-empty, in output
/// order) and the delete set encoded by `UpdateV2.encode_ds/1`.
#[rustler::nif]
fn encode_decoded_v2_nif<'a>(env: Env<'a>, clients: Term<'a>, ds: Binary<'a>) -> Term<'a> {
    timed(env, || encode_decoded(env, clients, ds.as_slice()))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn encode_decoded_v2_dirty<'a>(env: Env<'a>, clients: Term<'a>, ds: Binary<'a>) -> Term<'a> {
    wrap(env, encode_decoded(env, clients, ds.as_slice()))
}

fn encode_decoded<'a>(env: Env<'a>, clients: Term<'a>, ds: &[u8]) -> R<Term<'a>> {
    let clients: Vec<(u64, Vec<Term<'a>>)> = clients.decode().map_err(|_| Fallback)?;
    let cx = Cx { env };
    let mut e = Enc::default();
    for (client, structs) in &clients {
        let first = structs.first().ok_or(Fallback)?;
        let (_, k0): (u64, u64) = get(*first, atoms::id())?.decode().map_err(|_| Fallback)?;
        writer::var_uint(&mut e.rest, structs.len() as u64);
        e.client.push(*client);
        writer::var_uint(&mut e.rest, k0);
        for st in structs {
            let (_, k): (u64, u64) = get(*st, atoms::id())?.decode().map_err(|_| Fallback)?;
            let len: u64 = get(*st, atoms::len())?.decode().map_err(|_| Fallback)?;
            write_struct(&cx, &mut e, Src::Map(*st), *client, k, len, 0)?;
        }
    }
    let mut head = Vec::new();
    writer::var_uint(&mut head, clients.len() as u64);
    Ok(to_binary(env, &e.finish(&head, ds)))
}
