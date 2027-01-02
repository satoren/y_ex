//! Loading an update v1 into an empty document in one pass.
//!
//! Mirrors, for a store with no items, `Txn.begin |> Update.apply |> Txn.commit` of the
//! Elixir backend (integration with YATA conflict resolution, the update's delete set,
//! gc and merging at commit), and returns the resulting store fields as the same Elixir
//! terms. Anything outside the plain case falls back: missing dependencies (pending
//! structs), holes, deletions past the known state, sub documents, weak links, move
//! content and whatever the decoders already leave to Elixir.

use crate::any;
use crate::atoms;
use crate::budget::{self, tick};
use crate::decode::{timed, wrap, xml_kind};
use crate::encode::byte_at16;
use crate::json;
use crate::reader::{clock_end, utf16_len, Reader, MAX_DEPTH};
use crate::term::make_tuple;
use crate::{Fallback, R};
use rustler::types::binary::NewBinary;
use rustler::{Binary, Encoder, Env, Term};
use std::cell::Cell;
use std::cmp::Reverse;
use std::collections::hash_map::RandomState;
use std::collections::{BTreeMap, BinaryHeap, HashMap, HashSet, VecDeque};
use std::hash::{BuildHasher, Hasher};
use std::rc::Rc;
use std::sync::OnceLock;

/// Multiplicative hash for integer keys (client ids, indices), seeded: a peer chooses the
/// client ids, and must not be able to choose ones that collide.
struct IntHasher(u64);

impl Hasher for IntHasher {
    fn finish(&self) -> u64 {
        self.0
    }
    fn write(&mut self, bytes: &[u8]) {
        for &b in bytes {
            self.write_u64(b as u64);
        }
    }
    fn write_u64(&mut self, n: u64) {
        let wide = (self.0 ^ n) as u128 * 0x9E37_79B9_7F4A_7C15;
        self.0 = wide as u64 ^ (wide >> 64) as u64;
    }
    fn write_usize(&mut self, n: usize) {
        self.write_u64(n as u64)
    }
}

#[derive(Clone, Copy)]
struct Seeded(u64);

impl Default for Seeded {
    fn default() -> Self {
        static SEED: OnceLock<u64> = OnceLock::new();
        Seeded(*SEED.get_or_init(|| RandomState::new().hash_one(0)))
    }
}

impl BuildHasher for Seeded {
    type Hasher = IntHasher;
    fn build_hasher(&self) -> IntHasher {
        IntHasher(self.0)
    }
}

type FastMap<K, V> = HashMap<K, V, Seeded>;
type FastSet<K> = HashSet<K, Seeded>;

type Id = (u64, u64);

/// String bytes: a range of the update binary, or owned once split oddly or merged.
#[derive(Clone)]
enum S {
    Src(usize, usize),
    Own(Vec<u8>),
}

impl S {
    fn get<'s>(&'s self, src: &'s [u8]) -> &'s [u8] {
        match self {
            S::Src(o, l) => &src[*o..*o + *l],
            S::Own(v) => v,
        }
    }
    fn blen(&self) -> usize {
        match self {
            S::Src(_, l) => *l,
            S::Own(v) => v.len(),
        }
    }
}

#[derive(Clone)]
enum C<'a> {
    Gc,
    Deleted,
    Str(S),
    List(bool, Vec<Term<'a>>), // (is_any, values)
    Type(Term<'a>, Term<'a>),
    Format(Term<'a>),
    Other(Term<'a>),
}

impl<'a> C<'a> {
    fn countable(&self) -> bool {
        !matches!(self, C::Gc | C::Deleted | C::Format(_))
    }
    fn ulen(&self) -> Option<u64> {
        match self {
            C::Str(s) => Some(s.blen() as u64),
            _ => None,
        }
    }
    fn split(&self, off: u64, src: &[u8]) -> R<(C<'a>, C<'a>)> {
        Ok(match self {
            C::Str(st) => {
                let s = st.get(src);
                match byte_at16(s, off) {
                    (b, false) => {
                        let b = b.min(s.len());
                        match st {
                            S::Src(o, l) => (C::Str(S::Src(*o, b)), C::Str(S::Src(o + b, l - b))),
                            S::Own(v) => (
                                C::Str(S::Own(v[..b].to_vec())),
                                C::Str(S::Own(v[b..].to_vec())),
                            ),
                        }
                    }
                    (b, true) => {
                        let mut l = s[..b].to_vec();
                        l.extend_from_slice("\u{FFFD}".as_bytes());
                        let mut r = "\u{FFFD}".as_bytes().to_vec();
                        r.extend_from_slice(s.get(b + 4..).ok_or(Fallback)?);
                        (C::Str(S::Own(l)), C::Str(S::Own(r)))
                    }
                }
            }
            C::List(a, l) => {
                let o = (off as usize).min(l.len());
                (C::List(*a, l[..o].to_vec()), C::List(*a, l[o..].to_vec()))
            }
            C::Deleted => (C::Deleted, C::Deleted),
            C::Gc => (C::Gc, C::Gc),
            _ => return Err(Fallback),
        })
    }
    fn mergeable(&self, o: &C) -> bool {
        matches!(
            (self, o),
            (C::Str(_), C::Str(_)) | (C::Deleted, C::Deleted) | (C::Gc, C::Gc)
        ) || matches!((self, o), (C::List(a, _), C::List(b, _)) if a == b)
    }
    fn merge(&mut self, o: C<'a>, src: &[u8]) {
        match (self, o) {
            (C::Str(a), C::Str(b)) => {
                // adjacent ranges of the update stay a range
                if let (S::Src(ao, al), S::Src(bo, bl)) = (&*a, &b) {
                    if ao + al == *bo {
                        *a = S::Src(*ao, al + bl);
                        return;
                    }
                }
                if let S::Own(v) = a {
                    v.extend_from_slice(b.get(src));
                    return;
                }
                let mut v = a.get(src).to_vec();
                v.extend_from_slice(b.get(src));
                *a = S::Own(v);
            }
            (C::List(_, a), C::List(_, b)) => a.extend(b),
            _ => {}
        }
    }
}

#[derive(Clone, PartialEq, Eq, Hash)]
enum BKey {
    Root(Vec<u8>),
    Item(Id),
}

/// A list per client, in the order the clients came in.
struct ByClient<T> {
    lists: Vec<(u64, Vec<T>)>,
    at: FastMap<u64, usize>,
}

impl<T> ByClient<T> {
    fn new() -> Self {
        ByClient {
            lists: Vec::new(),
            at: FastMap::default(),
        }
    }

    fn list(&mut self, client: u64) -> &mut Vec<T> {
        let i = *self.at.entry(client).or_insert_with(|| {
            self.lists.push((client, Vec::new()));
            self.lists.len() - 1
        });
        &mut self.lists[i].1
    }
}

/// Structs by client (in update order) and the delete set ranges by client.
type Decoded<'a> = (Vec<(u64, Vec<DStruct<'a>>)>, Vec<(u64, Vec<(u64, u64)>)>);

enum DParent {
    None,
    Root(Vec<u8>),
    Id(Id),
}

enum DStruct<'a> {
    Gc(Id, u64),
    Item {
        id: Id,
        len: u64,
        origin: Option<Id>,
        ro: Option<Id>,
        parent: DParent,
        ps: Option<Rc<[u8]>>,
        content: C<'a>,
    },
}

impl DStruct<'_> {
    fn id(&self) -> Id {
        match self {
            DStruct::Gc(id, _) => *id,
            DStruct::Item { id, .. } => *id,
        }
    }
    fn len(&self) -> u64 {
        match self {
            DStruct::Gc(_, l) => *l,
            DStruct::Item { len, .. } => *len,
        }
    }
}

struct It<'a> {
    id: Id,
    len: u64,
    left: Option<usize>,
    right: Option<usize>,
    origin: Option<Id>,
    ro: Option<Id>,
    parent: Option<u32>,
    ps: Option<Rc<[u8]>>,
    content: C<'a>,
    ulen: Option<u64>,
    deleted: bool,
    alive: bool,
}

struct Br<'a> {
    key: BKey,
    alive: bool,
    start: Option<usize>,
    map: HashMap<Rc<[u8]>, usize>,
    // the first entries of keys with many (see St::first_entry)
    firsts: HashMap<Rc<[u8]>, usize>,
    len: u64,
    ilen: u64,
    kind: Term<'a>,
    tag: Term<'a>,
    // ever held a format (see Store.integrate_content/2)
    fmt: bool,
    item: Option<Id>,
    // shared types around this one
    depth: u32,
}

/// Clocks `load` accepts in an update: this many, and more for every byte of it.
const MAX_CLOCKS: u64 = 4_000_000;
const CLOCKS_PER_BYTE: u64 = 64;

/// Work (see `St::work`) that `load` puts into walks and splits before it gives up: this
/// much, and more for every struct. That is about a tenth of a second, far more than the
/// documents of users take.
const MAX_WORK: usize = 2_000_000;
const WORK_PER_STRUCT: usize = 16;

struct St<'a, 's> {
    src: &'s [u8],
    // what is left of the work
    work: Cell<usize>,
    items: Vec<It<'a>>,
    // client => item index + 1 owning each clock (0 = none)
    owner: FastMap<u64, Vec<u32>>,
    sv: FastMap<u64, u64>,
    branches: Vec<Br<'a>>,
    bkeys: HashMap<BKey, u32>,
    noted: Vec<(u64, u64, u64)>,
    tds: Vec<(u64, u64, u64)>,
    utf16: bool,
    undefined: Term<'a>,
    nil: Term<'a>,
}

// ------------------------------------------------------------------ decoding

fn read_id(r: &mut Reader) -> R<Id> {
    Ok((r.client()?, r.var_uint()?))
}

fn text(r: &mut Reader) -> R<Vec<u8>> {
    let (o, l) = r.text()?;
    Ok(r.buf[o..o + l].to_vec())
}

fn decode<'a>(env: Env<'a>, bin: &Binary<'a>) -> R<Decoded<'a>> {
    let mut r = Reader::new(bin.as_slice());
    let n = r.var_uint()?;
    let mut clients: ByClient<DStruct<'a>> = ByClient::new();
    for _ in 0..n {
        let num = r.var_uint()?;
        let client = r.client()?;
        let mut clock = r.var_uint()?;
        tick(1)?;
        let structs = clients.list(client);
        for _ in 0..num {
            tick(1)?;
            let info = r.u8()?;
            let st = match info & 0x1F {
                0 => DStruct::Gc((client, clock), r.var_uint()?),
                10 => return Err(Fallback),
                cref => {
                    let origin = if info & 0x80 != 0 {
                        Some(read_id(&mut r)?)
                    } else {
                        None
                    };
                    let ro = if info & 0x40 != 0 {
                        Some(read_id(&mut r)?)
                    } else {
                        None
                    };
                    let cant_copy = info & 0xC0 == 0;
                    let parent = if cant_copy {
                        if r.var_uint()? == 1 {
                            DParent::Root(text(&mut r)?)
                        } else {
                            DParent::Id(read_id(&mut r)?)
                        }
                    } else {
                        DParent::None
                    };
                    let ps = if cant_copy && info & 0x20 != 0 {
                        Some(Rc::from(text(&mut r)?))
                    } else {
                        None
                    };
                    let (content, len) = read_content(env, bin, &mut r, cref)?;
                    DStruct::Item {
                        id: (client, clock),
                        len,
                        origin,
                        ro,
                        parent,
                        ps,
                        content,
                    }
                }
            };
            clock = clock_end(clock, st.len())?;
            structs.push(st);
        }
    }
    let n = r.var_uint()?;
    let mut ds: ByClient<(u64, u64)> = ByClient::new();
    for _ in 0..n {
        let client = r.client()?;
        let m = r.var_uint()?;
        let mut ranges = Vec::new();
        tick(1)?;
        for _ in 0..m {
            tick(1)?;
            let k = r.var_uint()?;
            let l = r.var_uint()?;
            clock_end(k, l)?;
            if l > 0 {
                ranges.push((k, l));
            }
        }
        if !ranges.is_empty() {
            ds.list(client).extend(ranges);
        }
    }
    Ok((clients.lists, ds.lists))
}

/// Update v2 into the same structs, mirroring `Yex.Pure.UpdateV2.decode/1`.
fn decode_v2<'a>(env: Env<'a>, bin: &Binary<'a>) -> R<Decoded<'a>> {
    let mut d = crate::v2::Dec::new(env, bin)?;
    let buf = bin.as_slice();
    let n = d.rest.var_uint()?;
    let mut clients: ByClient<DStruct<'a>> = ByClient::new();
    for _ in 0..n {
        let num = d.rest.var_uint()?;
        let client = d.read_client()?;
        let mut clock = d.rest.var_uint()?;
        tick(1)?;
        let structs = clients.list(client);
        for _ in 0..num {
            d.consume(1)?;
            let info = d.info.read()? as u8;
            let st = match info & 0x1F {
                0 => DStruct::Gc((client, clock), d.len.read()?),
                10 => return Err(Fallback),
                cref => {
                    let origin = if info & 0x80 != 0 {
                        Some((d.read_client()?, d.left.read_u()?))
                    } else {
                        None
                    };
                    let ro = if info & 0x40 != 0 {
                        Some((d.read_client()?, d.right.read_u()?))
                    } else {
                        None
                    };
                    let cant_copy = info & 0xC0 == 0;
                    let parent = if cant_copy {
                        if d.parent.read()? == 1 {
                            let (o, l) = d.str_range()?;
                            DParent::Root(buf[o..o + l].to_vec())
                        } else {
                            DParent::Id((d.read_client()?, d.left.read_u()?))
                        }
                    } else {
                        DParent::None
                    };
                    let ps = if cant_copy && info & 0x20 != 0 {
                        let (o, l) = d.str_range()?;
                        Some(Rc::from(&buf[o..o + l]))
                    } else {
                        None
                    };
                    let nil = atoms::nil().encode(env);
                    let tag = |a: rustler::Atom, rest: &[Term<'a>]| {
                        let mut v = vec![a.encode(env)];
                        v.extend_from_slice(rest);
                        make_tuple(env, &v)
                    };
                    let (content, len) = match cref {
                        1 => (C::Deleted, d.len.read()?),
                        2 => {
                            let n = d.len.read()?;
                            d.consume(n)?;
                            let mut items = Vec::with_capacity((n as usize).min(4096));
                            for _ in 0..n {
                                let (o, l) = d.str_range()?;
                                let s = &buf[o..o + l];
                                items.push(if s == b"undefined" {
                                    atoms::undefined().encode(env)
                                } else {
                                    json::decode(env, s)?
                                });
                            }
                            (C::List(false, items), n)
                        }
                        3 => {
                            let (o, l) = d.rest.var_bytes()?;
                            (
                                C::Other(tag(atoms::binary(), &[any::sub(env, bin, o, l)?])),
                                1,
                            )
                        }
                        4 => {
                            let (o, l) = d.str_range()?;
                            (C::Str(S::Src(o, l)), utf16_len(&buf[o..o + l]))
                        }
                        5 => {
                            let v = any::read(env, bin, &mut d.rest)?;
                            (C::Other(tag(atoms::embed(), &[v])), 1)
                        }
                        6 => {
                            let k = d.key()?;
                            let v = any::read(env, bin, &mut d.rest)?;
                            (C::Format(tag(atoms::format(), &[k, v])), 1)
                        }
                        7 => {
                            let tref = d.type_ref.read()?;
                            let kind = match tref {
                                0 => atoms::array(),
                                1 => atoms::map(),
                                2 => atoms::text(),
                                3 | 5 => {
                                    let t = d.key()?;
                                    clock = clock_end(clock, 1)?;
                                    structs.push(DStruct::Item {
                                        id: (client, clock - 1),
                                        len: 1,
                                        origin,
                                        ro,
                                        parent,
                                        ps,
                                        content: C::Type(xml_kind(tref).encode(env), t),
                                    });
                                    continue;
                                }
                                4 => atoms::xml_fragment(),
                                6 => atoms::xml_text(),
                                // weak links, and what is unknown
                                _ => return Err(Fallback),
                            };
                            (C::Type(kind.encode(env), nil), 1)
                        }
                        8 => {
                            let n = d.len.read()?;
                            let mut items = Vec::with_capacity((n as usize).min(4096));
                            for _ in 0..n {
                                items.push(any::read(env, bin, &mut d.rest)?);
                            }
                            (C::List(true, items), n)
                        }
                        _ => return Err(Fallback),
                    };
                    DStruct::Item {
                        id: (client, clock),
                        len,
                        origin,
                        ro,
                        parent,
                        ps,
                        content,
                    }
                }
            };
            clock = clock_end(clock, st.len())?;
            structs.push(st);
        }
    }
    let r = &mut d.rest;
    let n = r.var_uint()?;
    let mut ds: ByClient<(u64, u64)> = ByClient::new();
    for _ in 0..n {
        let client = r.client()?;
        let m = r.var_uint()?;
        let mut cur: u64 = 0;
        let mut ranges = Vec::new();
        tick(1)?;
        for _ in 0..m {
            tick(1)?;
            let k = cur.checked_add(r.var_uint()?).ok_or(Fallback)?;
            let l = r.var_uint()?.checked_add(1).ok_or(Fallback)?;
            cur = clock_end(k, l)?;
            ranges.push((k, l));
        }
        ds.list(client).extend(ranges);
    }
    Ok((clients.lists, ds.lists))
}

fn read_content<'a>(env: Env<'a>, bin: &Binary<'a>, r: &mut Reader, cref: u8) -> R<(C<'a>, u64)> {
    let nil = atoms::nil().encode(env);
    let tag = |a: rustler::Atom, rest: &[Term<'a>]| {
        let mut v = vec![a.encode(env)];
        v.extend_from_slice(rest);
        make_tuple(env, &v)
    };
    Ok(match cref {
        1 => (C::Deleted, r.var_uint()?),
        2 => {
            let n = r.var_uint()?;
            let mut items = Vec::with_capacity((n as usize).min(4096));
            for _ in 0..n {
                let (o, l) = r.var_bytes()?;
                let s = &r.buf[o..o + l];
                items.push(if s == b"undefined" {
                    atoms::undefined().encode(env)
                } else {
                    json::decode(env, s)?
                });
            }
            (C::List(false, items), n)
        }
        3 => {
            let (o, l) = r.var_bytes()?;
            (
                C::Other(tag(atoms::binary(), &[any::sub(env, bin, o, l)?])),
                1,
            )
        }
        4 => {
            let (o, l) = r.text()?;
            (C::Str(S::Src(o, l)), utf16_len(&r.buf[o..o + l]))
        }
        5 => {
            let (o, l) = r.var_bytes()?;
            let v = json::decode(env, &r.buf[o..o + l])?;
            (C::Other(tag(atoms::embed(), &[v])), 1)
        }
        6 => {
            let (ko, kl) = r.text()?;
            let (vo, vl) = r.var_bytes()?;
            let v = json::decode(env, &r.buf[vo..vo + vl])?;
            (
                C::Format(tag(atoms::format(), &[any::sub(env, bin, ko, kl)?, v])),
                1,
            )
        }
        7 => {
            let tref = r.var_uint()?;
            let kind = match tref {
                0 => atoms::array(),
                1 => atoms::map(),
                2 => atoms::text(),
                3 | 5 => {
                    let (o, l) = r.text()?;
                    return Ok((
                        C::Type(xml_kind(tref).encode(env), any::sub(env, bin, o, l)?),
                        1,
                    ));
                }
                4 => atoms::xml_fragment(),
                6 => atoms::xml_text(),
                // weak links, and what is unknown
                _ => return Err(Fallback),
            };
            (C::Type(kind.encode(env), nil), 1)
        }
        8 => {
            let n = r.var_uint()?;
            let mut items = Vec::with_capacity((n as usize).min(4096));
            for _ in 0..n {
                items.push(any::read(env, bin, r)?);
            }
            (C::List(true, items), n)
        }
        // sub documents need the Elixir side (Subdocs)
        _ => return Err(Fallback),
    })
}

// ------------------------------------------------------------------ store operations

impl<'a, 's> St<'a, 's> {
    /// Counts work that can grow with the square of the update's size: walking past other
    /// structs, and splitting a long struct again and again. One is about a step of a walk.
    /// Elixir looks places up in a tree when there is a lot of it (see RowIndex), and
    /// splits long contents without copying them, so such updates are left to it.
    #[inline]
    fn work(&self, n: usize) -> R<()> {
        self.work
            .set(self.work.get().checked_sub(n).ok_or(Fallback)?);
        Ok(())
    }

    fn state(&self, c: u64) -> u64 {
        self.sv.get(&c).copied().unwrap_or(0)
    }

    #[inline]
    fn find_start(&self, (c, k): Id) -> Option<usize> {
        let o = self.owner.get(&c)?;
        match o.get(k as usize) {
            Some(&x) if x > 0 => Some(x as usize - 1),
            _ => None,
        }
    }

    #[inline]
    fn by_id(&self, id: Id) -> Option<usize> {
        self.find_start(id).filter(|&i| self.items[i].id == id)
    }

    fn set_owner(&mut self, c: u64, from: u64, to: u64, v: u32) {
        let o = self.owner.entry(c).or_default();
        if o.len() < to as usize {
            o.resize(to as usize, 0);
        }
        for x in &mut o[from as usize..to as usize] {
            *x = v;
        }
    }

    fn index_len_of(&self, it: &It) -> u64 {
        if self.utf16 {
            return it.len;
        }
        match &it.content {
            C::Str(s) => it.ulen.unwrap_or(s.blen() as u64),
            _ => it.len,
        }
    }

    fn push(&mut self, it: It<'a>) -> usize {
        let i = self.items.len();
        let (c, k) = it.id;
        let len = it.len;
        self.items.push(it);
        self.set_owner(c, k, k + len, i as u32 + 1);
        i
    }

    fn note(&mut self, c: u64, k: u64, l: u64) {
        if l > 0 {
            self.noted.push((c, k, l));
        }
    }

    /// Store.add_struct/2 for a new id.
    fn add_struct(&mut self, it: It<'a>) -> usize {
        let (c, k) = it.id;
        let stop = k + it.len;
        let e = self.sv.entry(c).or_insert(0);
        if *e < stop {
            *e = stop;
        }
        if it.deleted {
            self.note(c, k, it.len);
        }
        self.push(it)
    }

    /// A collected struct is in no list: its parts have no links.
    fn split_gc(&mut self, i: usize, diff: u64) -> usize {
        let whole = &mut self.items[i];
        let ((c, k), len) = (whole.id, whole.len - diff);
        whole.len = diff;
        self.push(It {
            id: (c, k + diff),
            len,
            left: None,
            right: None,
            origin: None,
            ro: None,
            parent: None,
            ps: None,
            content: C::Gc,
            ulen: None,
            deleted: true,
            alive: true,
        })
    }

    /// Store.split_item/3: returns the right part.
    fn split(&mut self, li: usize, diff: u64) -> R<usize> {
        // the entries in `owner`, and reading a string up to there or copying a list
        let whole = &self.items[li];
        let content = match &whole.content {
            C::Str(S::Src(..)) => diff as usize / 32,
            C::Str(S::Own(v)) => diff as usize / 32 + v.len() / 512,
            C::List(_, l) => l.len() / 8,
            _ => 0,
        };
        self.work(1 + (whole.len - diff) as usize / 256 + content)?;
        if matches!(self.items[li].content, C::Gc) {
            return Ok(self.split_gc(li, diff));
        }
        let (lc, rc) = self.items[li].content.split(diff, self.src)?;
        let lu = lc.ulen();
        let left = &self.items[li];
        // not what is left of the whole: two halves of a surrogate pair take more bytes
        let ru = rc.ulen();
        let (c, k) = left.id;
        // a character cut in two became two U+FFFD, which are longer in bytes
        if let (Some(whole), Some(l), Some(r), Some(p)) = (left.content.ulen(), lu, ru, left.parent)
        {
            let counts = !self.utf16 && !left.deleted && left.ps.is_none();
            let b = &mut self.branches[p as usize];
            if counts && b.alive {
                b.ilen += l + r - whole;
            }
        }
        let left = &self.items[li];
        let right = It {
            id: (c, k + diff),
            len: left.len - diff,
            left: Some(li),
            right: left.right,
            origin: Some((c, k + diff - 1)),
            ro: left.ro,
            parent: left.parent,
            ps: left.ps.clone(),
            content: rc,
            ulen: ru,
            deleted: left.deleted,
            alive: true,
        };
        let ri = self.push(right);
        {
            let l = &mut self.items[li];
            l.len = diff;
            l.right = Some(ri);
            l.content = lc;
            l.ulen = lu;
        }
        if let Some(rr) = self.items[ri].right {
            self.items[rr].left = Some(ri);
        }
        let r = &self.items[ri];
        if r.right.is_none() {
            if let (Some(ps), Some(p)) = (r.ps.clone(), r.parent) {
                let b = &mut self.branches[p as usize];
                if b.alive {
                    b.map.insert(ps, ri);
                }
            }
        }
        Ok(ri)
    }

    fn clean_start(&mut self, id: Id) -> R<usize> {
        let i = self.find_start(id).ok_or(Fallback)?;
        let sk = self.items[i].id.1;
        if sk == id.1 {
            Ok(i)
        } else {
            self.split(i, id.1 - sk)
        }
    }

    fn clean_end(&mut self, id: Id) -> R<usize> {
        let i = self.find_start(id).ok_or(Fallback)?;
        let it = &self.items[i];
        if id.1 != it.id.1 + it.len - 1 {
            let diff = id.1 - it.id.1 + 1;
            self.split(i, diff)?;
        }
        Ok(i)
    }

    fn add_branch(
        &mut self,
        key: BKey,
        kind: Term<'a>,
        tag: Term<'a>,
        item: Option<Id>,
        depth: u32,
    ) -> u32 {
        if let Some(&b) = self.bkeys.get(&key) {
            return b;
        }
        let b = self.branches.len() as u32;
        self.bkeys.insert(key.clone(), b);
        self.branches.push(Br {
            key,
            alive: true,
            start: None,
            map: HashMap::new(),
            firsts: HashMap::new(),
            len: 0,
            ilen: 0,
            kind,
            tag,
            fmt: false,
            item,
            depth,
        });
        b
    }

    fn live_branch(&self, key: &BKey) -> Option<u32> {
        self.bkeys
            .get(key)
            .copied()
            .filter(|&b| self.branches[b as usize].alive)
    }

    /// The first of all entries that a map key has had. The branch knows the last one, and
    /// from there it is a walk over all of them. An update can hold any number of entries
    /// that name no other, each of which needs the first: the branch keeps where a long walk
    /// ended, and the next one starts there. (Entries never leave the row while loading, so
    /// the first one is always to the left of any other.)
    fn first_entry(&mut self, branch: usize, key: &Rc<[u8]>) -> R<Option<usize>> {
        const LONG_WALK: usize = 16;
        let b = &self.branches[branch];
        let kept = b.firsts.get(key).copied();
        let Some(mut first) = kept.or_else(|| b.map.get(key).copied()) else {
            return Ok(None);
        };
        let mut steps = 0;
        while let Some(l) = self.items[first].left {
            tick(1)?;
            first = l;
            steps += 1;
        }
        if steps > LONG_WALK || (kept.is_some() && steps > 0) {
            self.branches[branch].firsts.insert(key.clone(), first);
        }
        Ok(Some(first))
    }

    fn integrate_struct(&mut self, st: DStruct<'a>) -> R<()> {
        let (id, len, origin, ro, dparent, dps, content) = match st {
            DStruct::Gc(id, len) => {
                self.add_struct(It {
                    id,
                    len,
                    left: None,
                    right: None,
                    origin: None,
                    ro: None,
                    parent: None,
                    ps: None,
                    content: C::Gc,
                    ulen: None,
                    deleted: true,
                    alive: true,
                });
                return Ok(());
            }
            DStruct::Item {
                id,
                len,
                origin,
                ro,
                parent,
                ps,
                content,
            } => (id, len, origin, ro, parent, ps, content),
        };
        let left = match origin {
            Some(o) => Some(self.clean_end(o)?),
            None => None,
        };
        let right = match ro {
            Some(r) => Some(self.clean_start(r)?),
            None => None,
        };
        let is_gc = |i: Option<usize>, s: &Self| {
            i.map(|i| matches!(s.items[i].content, C::Gc))
                .unwrap_or(false)
        };
        let (parent, ps) = if is_gc(left, self) || is_gc(right, self) {
            (None, None)
        } else {
            match dparent {
                DParent::None => {
                    if let Some(l) = left {
                        (self.items[l].parent, self.items[l].ps.clone())
                    } else if let Some(r) = right {
                        (self.items[r].parent, self.items[r].ps.clone())
                    } else {
                        (None, None)
                    }
                }
                DParent::Id(pid) => match self.find_start(pid) {
                    Some(pi) if matches!(self.items[pi].content, C::Type(..)) => {
                        match self.live_branch(&BKey::Item(self.items[pi].id)) {
                            Some(b) => (Some(b), dps),
                            None => (None, None),
                        }
                    }
                    _ => (None, None),
                },
                DParent::Root(name) => {
                    let (u, n) = (self.undefined, self.nil);
                    (Some(self.add_branch(BKey::Root(name), u, n, None, 0)), dps)
                }
            }
        };
        let ulen = content.ulen();
        let it = It {
            id,
            len,
            left,
            right,
            origin: left.and(origin),
            ro: right.map(|r| self.items[r].id),
            parent,
            ps,
            content,
            ulen,
            deleted: false,
            alive: true,
        };
        self.integrate(it)
    }

    fn integrate(&mut self, mut it: It<'a>) -> R<()> {
        let parent = match it.parent {
            None => {
                it.content = C::Gc;
                it.left = None;
                it.right = None;
                it.origin = None;
                it.ro = None;
                it.ps = None;
                it.deleted = true;
                self.add_struct(it);
                return Ok(());
            }
            Some(p) => p as usize,
        };
        let (bstart, bitem) = {
            let b = &self.branches[parent];
            if !b.alive {
                return Err(Fallback);
            }
            (b.start, b.item)
        };
        let needs_conflict = match it.left {
            None => match it.right {
                None => true,
                Some(r) => self.items[r].left.is_some(),
            },
            Some(l) => self.items[l].right != it.right,
        };
        if needs_conflict {
            let o = match (it.left, &it.ps) {
                (Some(l), _) => self.items[l].right,
                (None, Some(key)) => self.first_entry(parent, key)?,
                (None, None) => bstart,
            };
            it.left = self.resolve_conflicts(&it, o)?;
        }
        let new_idx = self.items.len();
        let mut new_start = false;
        match it.left {
            Some(l) => {
                it.right = self.items[l].right;
                self.items[l].right = Some(new_idx);
            }
            None => {
                if let Some(key) = &it.ps {
                    it.right = self.first_entry(parent, key)?;
                } else {
                    it.right = bstart;
                    new_start = true;
                }
            }
        }
        let mut delete_left = false;
        let mut new_map_head = false;
        if let Some(r) = it.right {
            self.items[r].left = Some(new_idx);
        } else if it.ps.is_some() {
            new_map_head = true;
            delete_left = it.left.is_some();
        }
        let counts = it.ps.is_none() && it.content.countable() && !it.deleted;
        let ilen = self.index_len_of(&it);
        let ps = it.ps.clone();
        let has_right = it.right.is_some();
        let content_type = match &it.content {
            C::Type(k, t) => Some((*k, *t)),
            _ => None,
        };
        let is_deleted_content = matches!(it.content, C::Deleted);
        let is_format = matches!(it.content, C::Format(_));
        let it_left = it.left;
        let (c, k) = it.id;
        let len = it.len;
        let i = self.add_struct(it);
        {
            let b = &mut self.branches[parent];
            b.fmt |= is_format;
            if new_start {
                b.start = Some(i);
            }
            if new_map_head {
                b.map.insert(ps.clone().unwrap(), i);
            }
            if counts {
                b.len += len;
                b.ilen += ilen;
            }
        }
        if delete_left {
            self.delete(it_left.unwrap())?;
        }
        if let Some((kind, tag)) = content_type {
            // delete/1 and gc_item/2 recurse into nested types: deep ones are left to Elixir
            let depth = match self.items[i].parent {
                Some(p) => self.branches[p as usize].depth + 1,
                None => 0,
            };
            if depth > MAX_DEPTH {
                return Err(Fallback);
            }
            self.add_branch(BKey::Item((c, k)), kind, tag, Some((c, k)), depth);
        } else if is_deleted_content {
            self.tds.push((c, k, len));
            self.note(c, k, len);
            self.items[i].deleted = true;
        }
        let parent_deleted = match bitem {
            Some(pid) => self
                .by_id(pid)
                .map(|p| self.items[p].deleted)
                .unwrap_or(false),
            None => false,
        };
        if parent_deleted || (ps.is_some() && has_right) {
            self.delete(i)?;
        }
        Ok(())
    }

    fn resolve_conflicts(&self, it: &It<'a>, mut o: Option<usize>) -> R<Option<usize>> {
        let mut left = it.left;
        let mut conflicting: FastSet<usize> = FastSet::default();
        let mut before_origin: FastSet<usize> = FastSet::default();
        let c = it.id.0;
        loop {
            tick(1)?;
            self.work(1)?;
            let oi_idx = match o {
                None => return Ok(left),
                Some(x) if Some(x) == it.right => return Ok(left),
                Some(x) => x,
            };
            let oi = &self.items[oi_idx];
            before_origin.insert(oi_idx);
            conflicting.insert(oi_idx);
            if it.origin == oi.origin {
                if oi.id.0 < c {
                    left = Some(oi_idx);
                    conflicting.clear();
                } else if it.ro == oi.ro {
                    return Ok(left);
                }
                o = oi.right;
            } else if let Some(oo) = oi.origin.and_then(|x| self.find_start(x)) {
                if before_origin.contains(&oo) {
                    if !conflicting.contains(&oo) {
                        left = Some(oi_idx);
                        conflicting.clear();
                    }
                    o = oi.right;
                } else {
                    return Ok(left);
                }
            } else {
                return Ok(left);
            }
        }
    }

    fn delete(&mut self, i: usize) -> R<()> {
        if self.items[i].deleted {
            return Ok(());
        }
        let it = &self.items[i];
        if it.content.countable() && it.ps.is_none() {
            if let Some(p) = it.parent {
                let il = self.index_len_of(it);
                let len = it.len;
                let b = &mut self.branches[p as usize];
                if b.alive {
                    b.len -= len;
                    b.ilen -= il;
                }
            }
        }
        let (c, k) = self.items[i].id;
        let len = self.items[i].len;
        self.note(c, k, len);
        self.items[i].deleted = true;
        self.tds.push((c, k, len));
        if matches!(self.items[i].content, C::Type(..)) {
            if let Some(b) = self.live_branch(&BKey::Item((c, k))) {
                let mut cur = self.branches[b as usize].start;
                while let Some(x) = cur {
                    if !self.items[x].deleted {
                        self.delete(x)?;
                    }
                    cur = self.items[x].right;
                }
                let entries: Vec<usize> = self.branches[b as usize].map.values().copied().collect();
                for e in entries {
                    if !self.items[e].deleted {
                        self.delete(e)?;
                    }
                }
            }
        }
        Ok(())
    }

    // ------------------------------------------------------------ commit: gc and merge

    fn gc_item(&mut self, i: usize, parent_gcd: bool) {
        if matches!(self.items[i].content, C::Type(..)) {
            if let Some(b) = self.live_branch(&BKey::Item(self.items[i].id)) {
                let br = &mut self.branches[b as usize];
                br.alive = false;
                let start = br.start;
                let heads: Vec<usize> = br.map.values().copied().collect();
                self.gc_chain(start, true);
                for e in heads {
                    self.gc_chain(Some(e), false);
                }
            }
        }
        if parent_gcd {
            self.forget_entry(i);
        }
        let it = &mut self.items[i];
        if parent_gcd {
            it.content = C::Gc;
            it.parent = None;
            it.ps = None;
            it.left = None;
            it.right = None;
            it.origin = None;
            it.ro = None;
        } else {
            it.content = C::Deleted;
        }
    }

    /// A malformed update can put an entry of one map into the list of another type. When
    /// that type is collected, the map must not name the entry any more.
    fn forget_entry(&mut self, i: usize) {
        let it = &self.items[i];
        if let (Some(key), Some(p)) = (&it.ps, it.parent) {
            let map = &mut self.branches[p as usize].map;
            if map.get(key) == Some(&i) {
                map.remove(key);
            }
        }
    }

    fn gc_chain(&mut self, mut cur: Option<usize>, rightwards: bool) {
        while let Some(x) = cur {
            if !self.items[x].alive {
                return;
            }
            let next = if rightwards {
                self.items[x].right
            } else {
                self.items[x].left
            };
            if matches!(self.items[x].content, C::Gc) {
            } else if self.items[x].deleted {
                self.gc_item(x, true);
            } else {
                let (c, k) = self.items[x].id;
                let len = self.items[x].len;
                self.note(c, k, len);
                self.items[x].deleted = true;
                self.gc_item(x, true);
            }
            cur = next;
        }
    }

    fn gc_range(&mut self, c: u64, mut clock: u64, end: u64) {
        loop {
            let i = match self.find_start((c, clock)) {
                None => return,
                Some(i) => i,
            };
            let k = self.items[i].id.1;
            if k >= end {
                return;
            }
            if self.items[i].deleted && !matches!(self.items[i].content, C::Gc) {
                self.gc_item(i, false);
            }
            let next = k + self.items[i].len;
            if next < end {
                clock = next;
            } else {
                return;
            }
        }
    }

    fn mergeable(&self, l: usize, r: usize) -> bool {
        let (a, b) = (&self.items[l], &self.items[r]);
        match (&a.content, &b.content) {
            (C::Gc, C::Gc) => return true,
            (C::Gc, _) | (_, C::Gc) => return false,
            _ => {}
        }
        b.origin == Some((a.id.0, a.id.1 + a.len - 1))
            && a.right == Some(r)
            && a.ro == b.ro
            && a.deleted == b.deleted
            && a.parent == b.parent
            && a.ps == b.ps
            && a.content.mergeable(&b.content)
    }

    /// Merges the struct with the ones before it as long as they fit. `owner` keeps the
    /// merged structs: nothing looks their clocks up afterwards.
    fn try_merge_left(&mut self, i: usize) {
        // contents of the merged structs, last one first: appended at the end, as adding
        // each to the one before would copy all that follow it every time
        let mut tail: Vec<C<'a>> = Vec::new();
        let first = self.merge_chain(i, &mut tail);
        let src = self.src;
        let content = &mut self.items[first].content;
        for c in tail.into_iter().rev() {
            content.merge(c, src);
        }
    }

    /// The first struct of the chain ending in `i`, with the others folded into it except
    /// for their contents.
    fn merge_chain(&mut self, mut i: usize, tail: &mut Vec<C<'a>>) -> usize {
        loop {
            if !self.items[i].alive {
                return i;
            }
            let (c, k) = self.items[i].id;
            if !matches!(self.items[i].content, C::Gc)
                && self.items[i].origin != k.checked_sub(1).map(|p| (c, p))
            {
                return i;
            }
            if k == 0 {
                return i;
            }
            let li = match self.find_start((c, k - 1)) {
                None => return i,
                Some(l) => l,
            };
            if !self.mergeable(li, i) {
                return i;
            }
            tail.push(std::mem::replace(&mut self.items[i].content, C::Gc));
            let (rlen, rulen, rright, rps, rparent) = {
                let r = &self.items[i];
                (r.len, r.ulen, r.right, r.ps.clone(), r.parent)
            };
            {
                let l = &mut self.items[li];
                l.len += rlen;
                l.ulen = match (l.ulen, rulen) {
                    (Some(a), Some(b)) => Some(a + b),
                    _ => None,
                };
                l.right = rright;
            }
            self.items[i].alive = false;
            if let Some(rr) = rright {
                if !matches!(self.items[li].content, C::Gc) {
                    self.items[rr].left = Some(li);
                }
            }
            if let (Some(ps), Some(p)) = (rps, rparent) {
                let b = &mut self.branches[p as usize];
                if b.alive && b.map.get(&ps) == Some(&i) {
                    b.map.insert(ps, li);
                }
            }
            i = li;
        }
    }
}

fn merge_ranges(mut r: Vec<(u64, u64)>) -> Vec<(u64, u64)> {
    r.sort_unstable();
    let mut out: Vec<(u64, u64)> = Vec::with_capacity(r.len());
    for (k, l) in r {
        if let Some((pk, pl)) = out.last_mut() {
            if k <= *pk + *pl {
                *pl = (*pl).max(k + l - *pk);
                continue;
            }
        }
        out.push((k, l));
    }
    out
}

fn by_client(v: &[(u64, u64, u64)]) -> FastMap<u64, Vec<(u64, u64)>> {
    let mut m: FastMap<u64, Vec<(u64, u64)>> = FastMap::default();
    for &(c, k, l) in v {
        m.entry(c).or_default().push((k, l));
    }
    m.into_iter().map(|(c, r)| (c, merge_ranges(r))).collect()
}

fn subtract(rs: &[(u64, u64)], known: &[(u64, u64)]) -> Vec<(u64, u64)> {
    let mut out = Vec::new();
    let mut ki = 0;
    for &(k0, l0) in rs {
        let (mut k, mut l) = (k0, l0);
        loop {
            if l == 0 {
                break;
            }
            match known.get(ki) {
                None => {
                    out.push((k, l));
                    break;
                }
                Some(&(kk, kl)) => {
                    if kk + kl <= k {
                        ki += 1;
                    } else if k + l <= kk {
                        out.push((k, l));
                        break;
                    } else if k < kk {
                        out.push((k, kk - k));
                        l = k + l - kk;
                        k = kk;
                    } else if k + l <= kk + kl {
                        break;
                    } else {
                        l = k + l - kk - kl;
                        k = kk + kl;
                        ki += 1;
                    }
                }
            }
        }
    }
    out
}

// ------------------------------------------------------------------ the NIF

/// `roots`: `[{name, kind, tag}]` of the store's (empty) root branches.
#[rustler::nif]
fn load_update_v1<'a>(
    env: Env<'a>,
    bin: Binary<'a>,
    roots: Vec<(Binary<'a>, Term<'a>, Term<'a>)>,
    utf16: bool,
    skip_gc: bool,
) -> Term<'a> {
    timed(env, || {
        decode(env, &bin).and_then(|d| load(env, &bin, d, &roots, utf16, skip_gc))
    })
}

#[rustler::nif(schedule = "DirtyCpu")]
fn load_update_v1_dirty<'a>(
    env: Env<'a>,
    bin: Binary<'a>,
    roots: Vec<(Binary<'a>, Term<'a>, Term<'a>)>,
    utf16: bool,
    skip_gc: bool,
) -> Term<'a> {
    wrap(
        env,
        decode(env, &bin).and_then(|d| load(env, &bin, d, &roots, utf16, skip_gc)),
    )
}

#[rustler::nif]
fn load_update_v2<'a>(
    env: Env<'a>,
    bin: Binary<'a>,
    roots: Vec<(Binary<'a>, Term<'a>, Term<'a>)>,
    utf16: bool,
    skip_gc: bool,
) -> Term<'a> {
    timed(env, || {
        decode_v2(env, &bin).and_then(|d| load(env, &bin, d, &roots, utf16, skip_gc))
    })
}

#[rustler::nif(schedule = "DirtyCpu")]
fn load_update_v2_dirty<'a>(
    env: Env<'a>,
    bin: Binary<'a>,
    roots: Vec<(Binary<'a>, Term<'a>, Term<'a>)>,
    utf16: bool,
    skip_gc: bool,
) -> Term<'a> {
    wrap(
        env,
        decode_v2(env, &bin).and_then(|d| load(env, &bin, d, &roots, utf16, skip_gc)),
    )
}

fn load<'a>(
    env: Env<'a>,
    bin: &Binary<'a>,
    decoded: Decoded<'a>,
    roots: &[(Binary<'a>, Term<'a>, Term<'a>)],
    utf16: bool,
    skip_gc: bool,
) -> R<Term<'a>> {
    let (clients, ds) = decoded;
    // `St::owner` holds an entry per clock, but a GC or deleted struct covers any number of
    // clocks in a few bytes: leave updates with implausibly many of them to Elixir
    let clocks = clients.iter().flat_map(|(_, q)| q).map(|st| st.len());
    if clocks.fold(0u64, u64::saturating_add) > MAX_CLOCKS + CLOCKS_PER_BYTE * bin.len() as u64 {
        return Err(Fallback);
    }
    let structs: usize = clients.iter().map(|(_, q)| q.len()).sum();
    let mut s = St {
        src: bin.as_slice(),
        work: Cell::new(MAX_WORK + WORK_PER_STRUCT * structs),
        items: Vec::new(),
        owner: FastMap::default(),
        sv: FastMap::default(),
        branches: Vec::new(),
        bkeys: HashMap::new(),
        noted: Vec::new(),
        tds: Vec::new(),
        utf16,
        undefined: atoms::undefined().encode(env),
        nil: atoms::nil().encode(env),
    };
    for (name, kind, tag) in roots {
        s.add_branch(BKey::Root(name.as_slice().to_vec()), *kind, *tag, None, 0);
    }

    integrate_all(&mut s, clients)?;

    // Update.apply_ds
    let known = by_client(&s.noted);
    for (client, ranges) in ds {
        let state = s.state(client);
        let ranges = subtract(
            &merge_ranges(ranges),
            known.get(&client).map(|v| v.as_slice()).unwrap_or(&[]),
        );
        for (clock, len) in ranges {
            let end = clock + len;
            if clock >= state || state < end {
                return Err(Fallback);
            }
            if s.find_start((client, clock)).is_none() {
                continue;
            }
            let mut sid = s.clean_start((client, clock))?;
            loop {
                tick(1)?;
                let k = s.items[sid].id.1;
                if k >= end {
                    break;
                }
                if k + s.items[sid].len > end {
                    s.split(sid, end - k)?;
                }
                let it = &s.items[sid];
                if !(it.deleted || matches!(it.content, C::Gc) || it.parent.is_none()) {
                    s.delete(sid)?;
                }
                let next = (client, k + s.items[sid].len);
                match s.by_id(next) {
                    Some(n) => sid = n,
                    None => break,
                }
            }
        }
    }

    // Txn.commit: gc, then merge everything (every struct is new)
    if !skip_gc {
        for (c, ranges) in by_client(&s.tds) {
            for (k, l) in ranges {
                s.gc_range(c, k, k + l);
            }
        }
    }
    let mut cs: Vec<u64> = s.owner.keys().copied().collect();
    cs.sort_unstable();
    for c in cs {
        let mut k = s.state(c);
        while k > 0 {
            tick(1)?;
            match s.find_start((c, k - 1)) {
                Some(i) => {
                    let start = s.items[i].id.1;
                    s.try_merge_left(i);
                    k = start;
                }
                None => k -= 1,
            }
        }
    }
    output(env, bin, &s)
}

/// Update.apply, in the same order, which decides where the structs of malformed updates go:
/// each client in turn, the highest first, as far as it goes. Then those with structs left
/// again. One whose next struct refers to one that is not there yet waits for that one, and
/// goes on once it is: going round all clients until nothing moves takes quadratic time when
/// they depend on each other in a chain.
fn integrate_all<'a>(s: &mut St<'a, '_>, clients: Vec<(u64, Vec<DStruct<'a>>)>) -> R<()> {
    let mut queues: Vec<Queue<'a>> = clients.into_iter().map(|(c, v)| (c, v.into())).collect();
    queues.sort_by_key(|(c, _)| *c);
    for (_, q) in &queues {
        let clocks = || q.iter().map(|st| st.id().1);
        if clocks().zip(clocks().skip(1)).any(|(a, b)| b <= a) {
            return Err(Fallback);
        }
    }
    // the next one is the last
    let mut ready: Vec<usize> = Vec::new();
    for (i, queue) in queues.iter_mut().enumerate().rev() {
        if integrate_queue(s, queue)?.is_some() {
            ready.push(i);
        }
    }
    ready.reverse();
    // client => (clock waited for, queue waiting), the lowest clock first
    let mut waiting: FastMap<u64, BinaryHeap<Reverse<(u64, usize)>>> = FastMap::default();
    while let Some(i) = ready.pop() {
        if let Some((dc, dk)) = integrate_queue(s, &mut queues[i])? {
            waiting.entry(dc).or_default().push(Reverse((dk, i)));
        }
        let client = queues[i].0;
        if let Some(w) = waiting.get_mut(&client) {
            let state = s.state(client);
            while w.peek().is_some_and(|Reverse((k, _))| *k < state) {
                ready.push(w.pop().unwrap().0 .1);
            }
        }
    }
    if queues.iter().any(|(_, q)| !q.is_empty()) {
        return Err(Fallback);
    }
    Ok(())
}

/// A client and its structs that are not in yet.
type Queue<'a> = (u64, VecDeque<DStruct<'a>>);

/// Integrates the structs of a client up to the first one that refers to one that is not
/// there, whose id it gives.
fn integrate_queue<'a>(s: &mut St<'a, '_>, (client, queue): &mut Queue<'a>) -> R<Option<Id>> {
    while let Some(st) = queue.front() {
        tick(1)?;
        let (clock, len) = (st.id().1, st.len());
        let state = s.state(*client);
        if clock + len <= state {
            queue.pop_front();
            continue;
        }
        if let Some(id) = missing(s, st) {
            return Ok(Some(id));
        }
        if clock != state {
            // a hole before it, or a partial overlap
            return Err(Fallback);
        }
        // its clocks in `owner`
        budget::bytes(4 * len as usize)?;
        let st = queue.pop_front().unwrap();
        s.integrate_struct(st)?;
    }
    Ok(None)
}

/// The first struct `st` refers to that is not there.
fn missing(s: &St, st: &DStruct) -> Option<Id> {
    match st {
        DStruct::Gc(..) => None,
        DStruct::Item {
            origin, ro, parent, ..
        } => {
            let parent = match parent {
                DParent::Id(id) => Some(*id),
                _ => None,
            };
            [*origin, *ro, parent]
                .into_iter()
                .flatten()
                .find(|&(c, k)| k >= s.state(c))
        }
    }
}

// ------------------------------------------------------------------ terms

#[inline]
fn bin_term<'a>(env: Env<'a>, b: &[u8]) -> Term<'a> {
    Term::from(NewBinary::from_slice(env, b))
}

#[inline]
fn id_term<'a>(env: Env<'a>, (c, k): Id) -> Term<'a> {
    make_tuple(env, &[c.encode(env), k.encode(env)])
}

fn output<'a>(env: Env<'a>, bin: &Binary<'a>, s: &St<'a, '_>) -> R<Term<'a>> {
    let nil = s.nil;
    let opt_id = |i: Option<Id>| i.map(|x| id_term(env, x)).unwrap_or(nil);
    // one term per struct id, shared by the structs that name it
    let ids: Vec<Option<Term<'a>>> = s
        .items
        .iter()
        .map(|it| it.alive.then(|| id_term(env, it.id)))
        .collect();
    let idx_id = |i: Option<usize>| match i {
        Some(x) => ids[x].unwrap_or_else(|| id_term(env, s.items[x].id)),
        None => nil,
    };
    // an origin that is the neighbour: same id
    let near_id = |id: Option<Id>, near: Option<usize>| match near {
        Some(x) if id == Some(s.items[x].id) => idx_id(near),
        _ => opt_id(id),
    };
    let root = atoms::root().encode(env);
    let item_a = atoms::item().encode(env);
    let bkey_terms: Vec<Term<'a>> = s
        .branches
        .iter()
        .map(|b| match &b.key {
            BKey::Root(n) => make_tuple(env, &[root, bin_term(env, n)]),
            BKey::Item(id) => make_tuple(env, &[item_a, id_term(env, *id)]),
        })
        .collect();
    let f = atoms::false_().encode(env);
    let t = true.encode(env);
    let gc_t = make_tuple(env, &[atoms::gc().encode(env)]);
    let del_t = make_tuple(env, &[atoms::deleted().encode(env)]);
    let string_a = atoms::string().encode(env);

    let mut keys = Vec::with_capacity(s.items.len());
    let mut vals = Vec::with_capacity(s.items.len());
    let mut buckets: FastMap<u64, BTreeMap<u64, Vec<u64>>> = FastMap::default();
    for (it, id) in s.items.iter().zip(&ids) {
        let Some(id) = *id else { continue };
        tick(1)?;
        let content = match &it.content {
            C::Gc => gc_t,
            C::Deleted => del_t,
            C::Str(S::Src(o, l)) => make_tuple(env, &[string_a, any::sub(env, bin, *o, *l)?]),
            C::Str(S::Own(b)) => make_tuple(env, &[string_a, bin_term(env, b)]),
            C::List(a, l) => make_tuple(
                env,
                &[
                    if *a { atoms::any() } else { atoms::json() }.encode(env),
                    l.encode(env),
                ],
            ),
            C::Type(k, tg) => make_tuple(env, &[atoms::type_().encode(env), *k, *tg]),
            C::Format(x) | C::Other(x) => *x,
        };
        // the item record of Yex.Pure.Item (field order shared with item.rs)
        let v = [
            item_a,
            id,
            it.len.encode(env),
            idx_id(it.left),
            idx_id(it.right),
            near_id(it.origin, it.left),
            near_id(it.ro, it.right),
            it.parent.map(|p| bkey_terms[p as usize]).unwrap_or(nil),
            it.ps.as_ref().map(|p| bin_term(env, p)).unwrap_or(nil),
            content,
            it.ulen.map(|u| u.encode(env)).unwrap_or(nil),
            if it.deleted { t } else { f },
            f,
            nil,
        ];
        keys.push(id);
        vals.push(make_tuple(env, &v));
        buckets
            .entry(it.id.0)
            .or_default()
            .entry(it.id.1 >> 6)
            .or_default()
            .push(it.id.1);
    }
    let items = Term::map_from_term_arrays(env, &keys, &vals).map_err(|_| Fallback)?;

    let index: Vec<Term<'a>> = buckets
        .into_iter()
        .map(|(c, bs)| {
            let (bk, bv): (Vec<Term<'a>>, Vec<Term<'a>>) = bs
                .into_iter()
                .map(|(b, mut ks)| {
                    ks.sort_unstable_by(|a, b| b.cmp(a));
                    (b.encode(env), ks.encode(env))
                })
                .unzip();
            let m = Term::map_from_term_arrays(env, &bk, &bv).unwrap();
            make_tuple(env, &[c.encode(env), m])
        })
        .collect();

    let (svk, svv): (Vec<Term<'a>>, Vec<Term<'a>>) =
        s.sv.iter()
            .map(|(c, k)| (c.encode(env), k.encode(env)))
            .unzip();
    let sv = Term::map_from_term_arrays(env, &svk, &svv).map_err(|_| Fallback)?;

    let bkeys_atoms: Vec<Term<'a>> = [
        atoms::ilen(),
        atoms::item(),
        atoms::kind(),
        atoms::len(),
        atoms::map(),
        atoms::start(),
        atoms::tag(),
        atoms::fmt(),
    ]
    .iter()
    .map(|a| a.encode(env))
    .collect();
    let mut bk = Vec::new();
    let mut bv = Vec::new();
    for (bi, b) in s.branches.iter().enumerate().filter(|(_, b)| b.alive) {
        let (mk, mv): (Vec<Term<'a>>, Vec<Term<'a>>) = b
            .map
            .iter()
            .map(|(ps, i)| (bin_term(env, ps), id_term(env, s.items[*i].id)))
            .unzip();
        let v = [
            b.ilen.encode(env),
            opt_id(b.item),
            b.kind,
            b.len.encode(env),
            Term::map_from_term_arrays(env, &mk, &mv).map_err(|_| Fallback)?,
            idx_id(b.start),
            b.tag,
            true.encode(env),
        ];
        // only branches with formats have the last key
        let n = if b.fmt { v.len() } else { v.len() - 1 };
        bk.push(bkey_terms[bi]);
        bv.push(Term::map_from_term_arrays(env, &bkeys_atoms[..n], &v[..n]).map_err(|_| Fallback)?);
    }
    let branches = Term::map_from_term_arrays(env, &bk, &bv).map_err(|_| Fallback)?;

    let (dk, dv): (Vec<Term<'a>>, Vec<Term<'a>>) = by_client(&s.noted)
        .into_iter()
        .map(|(c, r)| {
            let l: Vec<Term<'a>> = r
                .iter()
                .map(|(k, l)| make_tuple(env, &[k.encode(env), l.encode(env)]))
                .collect();
            (c.encode(env), l.encode(env))
        })
        .unzip();
    let dsx = Term::map_from_term_arrays(env, &dk, &dv).map_err(|_| Fallback)?;

    Ok(make_tuple(
        env,
        &[items, index.encode(env), sv, branches, dsx],
    ))
}
