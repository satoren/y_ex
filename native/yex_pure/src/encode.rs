//! Update v1 struct encoding straight from the store's terms, mirroring
//! `Yex.Pure.Update.encode_structs/2` and `write_item/3`.

use crate::any;
use crate::atoms;
use crate::decode::wrap;
use crate::json;
use crate::writer;
use crate::{Fallback, R};
use rustler::types::tuple::{get_tuple, make_tuple};
use rustler::{Binary, Encoder, Env, OwnedBinary, Term};

/// `items`: the store's `%{id => item}`. `index`: `%{client => ClockIndex}`.
/// `clients`: `[{client, clock, lo}]` in output order, where `clock` is the first clock
/// to send and `lo` the start of the struct holding it (or `clock` inside a hole).
#[rustler::nif]
fn encode_structs_v1<'a>(
    env: Env<'a>,
    items: Term<'a>,
    index: Term<'a>,
    clients: Vec<(u64, u64, u64)>,
) -> Term<'a> {
    wrap(env, encode(env, items, index, &clients))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn encode_structs_v1_dirty<'a>(
    env: Env<'a>,
    items: Term<'a>,
    index: Term<'a>,
    clients: Vec<(u64, u64, u64)>,
) -> Term<'a> {
    wrap(env, encode(env, items, index, &clients))
}

struct Ctx<'a> {
    env: Env<'a>,
    nil: Term<'a>,
    k_len: Term<'a>,
    k_origin: Term<'a>,
    k_right_origin: Term<'a>,
    k_parent: Term<'a>,
    k_parent_sub: Term<'a>,
    k_content: Term<'a>,
}

fn encode<'a>(
    env: Env<'a>,
    items: Term<'a>,
    index: Term<'a>,
    clients: &[(u64, u64, u64)],
) -> R<Term<'a>> {
    let cx = Ctx {
        env,
        nil: atoms::nil().encode(env),
        k_len: atoms::len().encode(env),
        k_origin: atoms::origin().encode(env),
        k_right_origin: atoms::right_origin().encode(env),
        k_parent: atoms::parent().encode(env),
        k_parent_sub: atoms::parent_sub().encode(env),
        k_content: atoms::content().encode(env),
    };
    let mut out: Vec<u8> = Vec::with_capacity(1024);
    writer::var_uint(&mut out, clients.len() as u64);
    let mut body: Vec<u8> = Vec::with_capacity(1024);
    let structs = client_structs(env, items, index, clients)?;
    for (&(client, clock, _), list) in clients.iter().zip(structs) {
        body.clear();
        let mut count: u64 = 0;
        let mut pos = clock;
        for (k, it) in list {
            let len: u64 = it
                .map_get(cx.k_len)
                .and_then(|l| l.decode())
                .map_err(|_| Fallback)?;
            if k + len <= pos {
                continue;
            }
            if k > pos {
                body.push(10);
                writer::var_uint(&mut body, k - pos);
                write_item(&cx, &mut body, it, client, k, len, 0)?;
                count += 2;
            } else {
                write_item(&cx, &mut body, it, client, k, len, pos - k)?;
                count += 1;
            }
            pos = k + len;
        }
        writer::var_uint(&mut out, count);
        writer::var_uint(&mut out, client);
        writer::var_uint(&mut out, clock);
        out.extend_from_slice(&body);
    }
    let mut ob = OwnedBinary::new(out.len());
    ob.as_mut_slice().copy_from_slice(&out);
    Ok(ob.release(env).to_term(env))
}

/// For each requested `{client, clock, lo}` (in order): its structs with start >= `lo`,
/// ascending. When most of the store is wanted, one pass over the items map is much
/// cheaper than a hashed lookup per struct.
pub fn client_structs<'a>(
    env: Env<'a>,
    items: Term<'a>,
    index: Term<'a>,
    clients: &[(u64, u64, u64)],
) -> R<Vec<Vec<(u64, Term<'a>)>>> {
    let counts: Vec<usize> = clients
        .iter()
        .map(|&(c, _, lo)| count_from(env, index, c, lo))
        .collect::<R<_>>()?;
    let total: usize = counts.iter().sum();
    let size = items.map_size().map_err(|_| Fallback)?;
    if total < 256 || total * 2 < size {
        return clients
            .iter()
            .map(|&(c, _, lo)| {
                starts_from(env, index, c, lo)?
                    .into_iter()
                    .map(|k| {
                        let it = items
                            .map_get(make_tuple(env, &[c.encode(env), k.encode(env)]))
                            .map_err(|_| Fallback)?;
                        Ok((k, it))
                    })
                    .collect()
            })
            .collect();
    }
    let mut out: Vec<Vec<(u64, Term<'a>)>> =
        counts.iter().map(|&n| Vec::with_capacity(n)).collect();
    for (key, it) in rustler::types::map::MapIterator::new(items).ok_or(Fallback)? {
        let (c, k): (u64, u64) = key.decode().map_err(|_| Fallback)?;
        // few clients: a linear scan beats hashing
        if let Some(i) = clients.iter().position(|e| e.0 == c) {
            if k >= clients[i].2 {
                out[i].push((k, it));
            }
        }
    }
    for (v, &n) in out.iter_mut().zip(&counts) {
        if v.len() != n {
            return Err(Fallback);
        }
        v.sort_unstable_by_key(|e| e.0);
    }
    Ok(out)
}

/// Number of struct starts >= `lo` of `client` in its ClockIndex.
fn count_from<'a>(env: Env<'a>, index: Term<'a>, client: u64, lo: u64) -> R<usize> {
    let idx = match index.map_get(client.encode(env)) {
        Ok(i) => i,
        Err(_) => return Ok(0),
    };
    let parts = get_tuple(idx).map_err(|_| Fallback)?;
    if parts.len() != 2 {
        return Err(Fallback);
    }
    let lo_bucket = lo >> 6;
    let mut n = 0;
    for (b, list) in rustler::types::map::MapIterator::new(parts[1]).ok_or(Fallback)? {
        let b: u64 = b.decode().map_err(|_| Fallback)?;
        if b < lo_bucket {
            continue;
        }
        if b > lo_bucket {
            n += list.list_length().map_err(|_| Fallback)?;
            continue;
        }
        for k in list.into_list_iterator().map_err(|_| Fallback)? {
            let k: u64 = k.decode().map_err(|_| Fallback)?;
            if k >= lo {
                n += 1;
            }
        }
    }
    Ok(n)
}

/// Ascending struct starts >= `lo` of `client`, read from its ClockIndex
/// (`{gb_tree, %{bucket => [start, ...] descending}}`, buckets of 64 clocks).
pub fn starts_from<'a>(env: Env<'a>, index: Term<'a>, client: u64, lo: u64) -> R<Vec<u64>> {
    let idx = match index.map_get(client.encode(env)) {
        Ok(i) => i,
        Err(_) => return Ok(Vec::new()),
    };
    let parts = get_tuple(idx).map_err(|_| Fallback)?;
    if parts.len() != 2 {
        return Err(Fallback);
    }
    let buckets = parts[1];
    let lo_bucket = lo >> 6;
    let mut starts: Vec<u64> = Vec::new();
    for (b, list) in rustler::types::map::MapIterator::new(buckets).ok_or(Fallback)? {
        let b: u64 = b.decode().map_err(|_| Fallback)?;
        if b < lo_bucket {
            continue;
        }
        for k in list.into_list_iterator().map_err(|_| Fallback)? {
            let k: u64 = k.decode().map_err(|_| Fallback)?;
            if k >= lo {
                starts.push(k);
            }
        }
    }
    starts.sort_unstable();
    Ok(starts)
}

fn write_id(out: &mut Vec<u8>, t: Term) -> R<()> {
    let (c, k): (u64, u64) = t.decode().map_err(|_| Fallback)?;
    writer::var_uint(out, c);
    writer::var_uint(out, k);
    Ok(())
}

fn write_item<'a>(
    cx: &Ctx<'a>,
    out: &mut Vec<u8>,
    it: Term<'a>,
    client: u64,
    clock: u64,
    len: u64,
    offset: u64,
) -> R<()> {
    let env = cx.env;
    let get = |k: Term<'a>| it.map_get(k).map_err(|_| Fallback);
    let content = get(cx.k_content)?;
    let c = get_tuple(content).map_err(|_| Fallback)?;
    if c.is_empty() {
        return Err(Fallback);
    }
    let ctag = c[0];

    if ctag == atoms::gc().encode(env) {
        out.push(0);
        writer::var_uint(out, len - offset);
        return Ok(());
    }

    let origin = get(cx.k_origin)?;
    let right_origin = get(cx.k_right_origin)?;
    let parent_sub = get(cx.k_parent_sub)?;
    let has_origin = offset > 0 || origin != cx.nil;
    let has_ro = right_origin != cx.nil;
    let has_ps = parent_sub != cx.nil;

    let cref = content_ref(env, ctag)?;
    let info = cref
        | if has_origin { 0x80 } else { 0 }
        | if has_ro { 0x40 } else { 0 }
        | if has_ps { 0x20 } else { 0 };
    out.push(info);

    if offset > 0 {
        writer::var_uint(out, client);
        writer::var_uint(out, clock + offset - 1);
    } else if has_origin {
        write_id(out, origin)?;
    }
    if has_ro {
        write_id(out, right_origin)?;
    }

    if !has_origin && !has_ro {
        let parent = get(cx.k_parent)?;
        if parent == cx.nil {
            // parent lost (e.g. through gc), but the item is still referenced
            writer::var_uint(out, 1);
            writer::var_bytes(out, b"");
        } else {
            let p = get_tuple(parent).map_err(|_| Fallback)?;
            if p.len() != 2 {
                return Err(Fallback);
            }
            if p[0] == atoms::root().encode(env) {
                let name: Binary = p[1].decode().map_err(|_| Fallback)?;
                writer::var_uint(out, 1);
                writer::var_bytes(out, name.as_slice());
            } else if p[0] == atoms::item().encode(env) || p[0] == atoms::id().encode(env) {
                writer::var_uint(out, 0);
                write_id(out, p[1])?;
            } else {
                return Err(Fallback);
            }
        }
        if has_ps {
            let ps: Binary = parent_sub.decode().map_err(|_| Fallback)?;
            writer::var_bytes(out, ps.as_slice());
        }
    }

    write_content(env, out, ctag, &c, len, offset)
}

pub fn content_ref<'a>(env: Env<'a>, t: Term<'a>) -> R<u8> {
    Ok(if t == atoms::string().encode(env) {
        4
    } else if t == atoms::any().encode(env) {
        8
    } else if t == atoms::deleted().encode(env) {
        1
    } else if t == atoms::type_().encode(env) {
        7
    } else if t == atoms::format().encode(env) {
        6
    } else if t == atoms::json().encode(env) {
        2
    } else if t == atoms::binary().encode(env) {
        3
    } else if t == atoms::embed().encode(env) {
        5
    } else if t == atoms::doc().encode(env) {
        9
    } else if t == atoms::move_().encode(env) {
        11
    } else {
        return Err(Fallback);
    })
}

fn write_content<'a>(
    env: Env<'a>,
    out: &mut Vec<u8>,
    ctag: Term<'a>,
    c: &[Term<'a>],
    len: u64,
    offset: u64,
) -> R<()> {
    let arity = c.len();
    if ctag == atoms::deleted().encode(env) {
        writer::var_uint(out, len - offset);
    } else if ctag == atoms::string().encode(env) && arity == 2 {
        let s: Binary = c[1].decode().map_err(|_| Fallback)?;
        let s = s.as_slice();
        if offset == 0 {
            writer::var_bytes(out, s);
        } else {
            match byte_at16(s, offset) {
                (b, false) => writer::var_bytes(out, &s[b.min(s.len())..]),
                (b, true) => {
                    // the offset splits a surrogate pair: that half becomes U+FFFD
                    let rest = s.get(b + 4..).ok_or(Fallback)?;
                    writer::var_uint(out, (rest.len() + 3) as u64);
                    out.extend_from_slice("\u{FFFD}".as_bytes());
                    out.extend_from_slice(rest);
                }
            }
        }
    } else if (ctag == atoms::any().encode(env) || ctag == atoms::json().encode(env)) && arity == 2
    {
        let n = c[1].list_length().map_err(|_| Fallback)? as u64;
        let skip = offset.min(n);
        writer::var_uint(out, n - skip);
        let is_any = ctag == atoms::any().encode(env);
        for el in c[1]
            .into_list_iterator()
            .map_err(|_| Fallback)?
            .skip(skip as usize)
        {
            if is_any {
                any::write(out, el)?;
            } else {
                let mut j = Vec::new();
                json::encode_top(&mut j, el)?;
                writer::var_bytes(out, &j);
            }
        }
    } else if offset > 0 {
        return Err(Fallback);
    } else if ctag == atoms::type_().encode(env) && arity == 3 {
        write_type(env, out, c[1], c[2])?;
    } else if ctag == atoms::format().encode(env) && arity == 3 {
        let k: Binary = c[1].decode().map_err(|_| Fallback)?;
        writer::var_bytes(out, k.as_slice());
        let mut j = Vec::new();
        json::encode_top(&mut j, c[2])?;
        writer::var_bytes(out, &j);
    } else if ctag == atoms::binary().encode(env) && arity == 2 {
        let b: Binary = c[1].decode().map_err(|_| Fallback)?;
        writer::var_bytes(out, b.as_slice());
    } else if ctag == atoms::embed().encode(env) && arity == 2 {
        let mut j = Vec::new();
        json::encode_top(&mut j, c[1])?;
        writer::var_bytes(out, &j);
    } else if ctag == atoms::doc().encode(env) && arity == 3 {
        let g: Binary = c[1].decode().map_err(|_| Fallback)?;
        writer::var_bytes(out, g.as_slice());
        any::write(out, c[2])?;
    } else if ctag == atoms::move_().encode(env) && arity == 2 {
        let b: Binary = c[1].decode().map_err(|_| Fallback)?;
        out.extend_from_slice(b.as_slice());
    } else {
        return Err(Fallback);
    }
    Ok(())
}

fn write_type<'a>(env: Env<'a>, out: &mut Vec<u8>, kind: Term<'a>, tag: Term<'a>) -> R<()> {
    let nil = atoms::nil().encode(env);
    if kind == atoms::xml_hook().encode(env) && tag == nil {
        writer::var_uint(out, 5);
    } else if kind == atoms::xml_element().encode(env) || kind == atoms::xml_hook().encode(env) {
        let t: Binary = tag.decode().map_err(|_| Fallback)?;
        writer::var_uint(
            out,
            if kind == atoms::xml_element().encode(env) {
                3
            } else {
                5
            },
        );
        writer::var_bytes(out, t.as_slice());
    } else if kind == atoms::weak_link().encode(env) {
        let t: Binary = tag.decode().map_err(|_| Fallback)?;
        writer::var_uint(out, 7);
        out.extend_from_slice(t.as_slice());
    } else {
        let r = if kind == atoms::array().encode(env) {
            0
        } else if kind == atoms::map().encode(env) {
            1
        } else if kind == atoms::text().encode(env) {
            2
        } else if kind == atoms::xml_fragment().encode(env) {
            4
        } else if kind == atoms::xml_text().encode(env) {
            6
        } else {
            15
        };
        writer::var_uint(out, r);
    }
    Ok(())
}

/// Byte offset of UTF-16 offset `n` in UTF-8 `s`, and whether `n` falls inside an
/// astral character (then the offset is that character's first byte).
pub fn byte_at16(s: &[u8], mut n: u64) -> (usize, bool) {
    let mut b = 0usize;
    while n > 0 && b < s.len() {
        let c = s[b];
        if c < 0x80 {
            b += 1;
            n -= 1;
        } else if c < 0xE0 {
            b += 2;
            n -= 1;
        } else if c < 0xF0 {
            b += 3;
            n -= 1;
        } else if n == 1 {
            return (b, true);
        } else {
            b += 4;
            n -= 2;
        }
    }
    (b, false)
}
