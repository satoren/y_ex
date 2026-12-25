//! Update v1 decoding into the terms `Yex.Pure.Update.decode/1` returns.

use crate::any::{self, sub};
use crate::atoms;
use crate::budget::{self, tick};
use crate::json;
use crate::reader::{clock_end, utf16_len, Reader};
use crate::{Fallback, R};
use rustler::schedule::consume_timeslice;
use rustler::types::tuple::make_tuple;
use rustler::{Binary, Encoder, Env, Term};
use std::collections::HashMap;
use std::time::Instant;

/// `known`: the receiver's own encoded delete set (or empty). A sender's delete set
/// that is byte for byte the same deletes nothing new, so it is skipped undecoded
/// and returned as an empty map.
#[rustler::nif]
fn decode_update_v1<'a>(env: Env<'a>, bin: Binary<'a>, known: Binary<'a>) -> Term<'a> {
    timed(env, || decode(env, &bin, known.as_slice()))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn decode_update_v1_dirty<'a>(env: Env<'a>, bin: Binary<'a>, known: Binary<'a>) -> Term<'a> {
    wrap(env, decode(env, &bin, known.as_slice()))
}

/// `wrap` for the variants on a normal scheduler, which also tells it how much of the
/// process's time slice (about 1 ms) the call took: otherwise a process calling several
/// in a row counts as having done next to nothing and holds the scheduler all along.
/// Returns `:dirty` when the time is up, see `budget`.
pub fn timed<'a>(env: Env<'a>, f: impl FnOnce() -> R<Term<'a>>) -> Term<'a> {
    let start = Instant::now();
    let r = match budget::limited(start, f) {
        Some(r) => wrap(env, r),
        None => atoms::dirty().encode(env),
    };
    let percent = start.elapsed().as_micros() / 10;
    if percent > 0 {
        consume_timeslice(env, percent.min(100) as i32);
    }
    r
}

pub fn wrap<'a>(env: Env<'a>, r: R<Term<'a>>) -> Term<'a> {
    match r {
        Ok(t) => make_tuple(env, &[atoms::ok().encode(env), t]),
        Err(Fallback) => atoms::fallback().encode(env),
    }
}

fn decode<'a>(env: Env<'a>, bin: &Binary<'a>, known: &[u8]) -> R<Term<'a>> {
    let mut r = Reader::new(bin.as_slice());
    let n = r.var_uint()?;
    let mut order: Vec<u64> = Vec::new();
    let mut by_client: HashMap<u64, Vec<Term<'a>>> = HashMap::new();
    for _ in 0..n {
        let num = r.var_uint()?;
        let client = r.var_uint()?;
        let mut clock = r.var_uint()?;
        let list = by_client.entry(client).or_insert_with(|| {
            order.push(client);
            Vec::new()
        });
        tick(1)?;
        for _ in 0..num {
            tick(1)?;
            let (st, len) = read_struct(env, bin, &mut r, client, clock)?;
            list.push(st);
            clock = clock_end(clock, len)?;
        }
    }
    let ckeys: Vec<Term<'a>> = order.iter().map(|c| c.encode(env)).collect();
    let cvals: Vec<Term<'a>> = order.iter().map(|c| by_client[c].encode(env)).collect();
    let clients = Term::map_from_term_arrays(env, &ckeys, &cvals).map_err(|_| Fallback)?;

    // the encoding is self-delimiting: a prefix equal to `known` is the whole delete set
    let ds = if !known.is_empty() && bin.as_slice()[r.pos..].starts_with(known) {
        r.pos += known.len();
        Term::map_new(env)
    } else {
        read_ds(env, &mut r)?
    };
    let pos = r.pos;
    let rest = sub(env, bin, pos, bin.len() - pos)?;
    Ok(make_tuple(env, &[clients, ds, rest]))
}

fn id_term<'a>(env: Env<'a>, c: u64, k: u64) -> Term<'a> {
    make_tuple(env, &[c.encode(env), k.encode(env)])
}

fn read_id<'a>(env: Env<'a>, r: &mut Reader) -> R<Term<'a>> {
    let c = r.var_uint()?;
    let k = r.var_uint()?;
    Ok(id_term(env, c, k))
}

fn read_struct<'a>(
    env: Env<'a>,
    bin: &Binary<'a>,
    r: &mut Reader,
    client: u64,
    clock: u64,
) -> R<(Term<'a>, u64)> {
    let info = r.u8()?;
    let id = id_term(env, client, clock);
    match info & 0x1F {
        0 | 10 => {
            let len = r.var_uint()?;
            let kind = if info & 0x1F == 0 {
                atoms::gc()
            } else {
                atoms::skip()
            };
            Ok((
                make_tuple(env, &[kind.encode(env), id, len.encode(env)]),
                len,
            ))
        }
        cref => {
            let nil = atoms::nil().encode(env);
            let origin = if info & 0x80 != 0 {
                read_id(env, r)?
            } else {
                nil
            };
            let right_origin = if info & 0x40 != 0 {
                read_id(env, r)?
            } else {
                nil
            };
            let cant_copy = info & 0xC0 == 0;
            let parent = if cant_copy {
                if r.var_uint()? == 1 {
                    let (o, l) = r.var_bytes()?;
                    make_tuple(env, &[atoms::root().encode(env), sub(env, bin, o, l)?])
                } else {
                    let pid = read_id(env, r)?;
                    make_tuple(env, &[atoms::id().encode(env), pid])
                }
            } else {
                nil
            };
            let parent_sub = if cant_copy && info & 0x20 != 0 {
                let (o, l) = r.var_bytes()?;
                sub(env, bin, o, l)?
            } else {
                nil
            };
            let (content, len) = read_content(env, bin, r, cref)?;
            // Elixir turns the tuple into the struct map (a map literal there
            // is much cheaper than building a map through the NIF API).
            let vals = [
                id,
                len.encode(env),
                origin,
                right_origin,
                parent,
                parent_sub,
                content,
            ];
            Ok((make_tuple(env, &vals), len))
        }
    }
}

fn tag<'a>(env: Env<'a>, a: rustler::Atom, rest: &[Term<'a>]) -> Term<'a> {
    let mut v = Vec::with_capacity(rest.len() + 1);
    v.push(a.encode(env));
    v.extend_from_slice(rest);
    make_tuple(env, &v)
}

fn json_or_undefined<'a>(env: Env<'a>, s: &[u8]) -> R<Term<'a>> {
    if s == b"undefined" {
        Ok(atoms::undefined().encode(env))
    } else {
        json::decode(env, s)
    }
}

fn read_content<'a>(
    env: Env<'a>,
    bin: &Binary<'a>,
    r: &mut Reader,
    cref: u8,
) -> R<(Term<'a>, u64)> {
    Ok(match cref {
        1 => {
            let l = r.var_uint()?;
            (tag(env, atoms::deleted(), &[]), l)
        }
        2 => {
            let n = r.var_uint()?;
            let mut items = Vec::with_capacity((n as usize).min(4096));
            for _ in 0..n {
                let (o, l) = r.var_bytes()?;
                items.push(json_or_undefined(env, &r.buf[o..o + l])?);
            }
            (tag(env, atoms::json(), &[items.encode(env)]), n)
        }
        3 => {
            let (o, l) = r.var_bytes()?;
            (tag(env, atoms::binary(), &[sub(env, bin, o, l)?]), 1)
        }
        4 => {
            let (o, l) = r.var_bytes()?;
            let s = &r.buf[o..o + l];
            // invalid UTF-8 is repaired by the Elixir decoder
            if std::str::from_utf8(s).is_err() {
                return Err(Fallback);
            }
            (
                tag(env, atoms::string(), &[sub(env, bin, o, l)?]),
                utf16_len(s),
            )
        }
        5 => {
            let (o, l) = r.var_bytes()?;
            let v = json::decode(env, &r.buf[o..o + l])?;
            (tag(env, atoms::embed(), &[v]), 1)
        }
        6 => {
            let (ko, kl) = r.var_bytes()?;
            let (vo, vl) = r.var_bytes()?;
            let v = json::decode(env, &r.buf[vo..vo + vl])?;
            (tag(env, atoms::format(), &[sub(env, bin, ko, kl)?, v]), 1)
        }
        7 => {
            let tref = r.var_uint()?;
            let nil = atoms::nil().encode(env);
            let t = match tref {
                0 => tag(env, atoms::type_(), &[atoms::array().encode(env), nil]),
                1 => tag(env, atoms::type_(), &[atoms::map().encode(env), nil]),
                2 => tag(env, atoms::type_(), &[atoms::text().encode(env), nil]),
                3 => {
                    let (o, l) = r.var_bytes()?;
                    let k = atoms::xml_element().encode(env);
                    tag(env, atoms::type_(), &[k, sub(env, bin, o, l)?])
                }
                4 => tag(
                    env,
                    atoms::type_(),
                    &[atoms::xml_fragment().encode(env), nil],
                ),
                5 => tag(env, atoms::type_(), &[atoms::xml_hook().encode(env), nil]),
                6 => tag(env, atoms::type_(), &[atoms::xml_text().encode(env), nil]),
                // weak links are validated by the Elixir decoder
                7 => return Err(Fallback),
                _ => tag(env, atoms::type_(), &[atoms::undefined().encode(env), nil]),
            };
            (t, 1)
        }
        8 => {
            let n = r.var_uint()?;
            let mut items = Vec::with_capacity((n as usize).min(4096));
            for _ in 0..n {
                items.push(any::read(env, bin, r)?);
            }
            (tag(env, atoms::any(), &[items.encode(env)]), n)
        }
        9 => {
            let (o, l) = r.var_bytes()?;
            let opts = any::read(env, bin, r)?;
            (tag(env, atoms::doc(), &[sub(env, bin, o, l)?, opts]), 1)
        }
        _ => return Err(Fallback),
    })
}

fn read_ds<'a>(env: Env<'a>, r: &mut Reader) -> R<Term<'a>> {
    let n = r.var_uint()?;
    let mut order: Vec<u64> = Vec::new();
    let mut by_client: HashMap<u64, Vec<Term<'a>>> = HashMap::new();
    for _ in 0..n {
        let client = r.var_uint()?;
        let m = r.var_uint()?;
        let mut ranges = Vec::new();
        for _ in 0..m {
            let k = r.var_uint()?;
            let l = r.var_uint()?;
            clock_end(k, l)?;
            if l > 0 {
                ranges.push(make_tuple(env, &[k.encode(env), l.encode(env)]));
            }
        }
        if !ranges.is_empty() {
            match by_client.get_mut(&client) {
                Some(v) => v.extend(ranges),
                None => {
                    order.push(client);
                    by_client.insert(client, ranges);
                }
            }
        }
    }
    let keys: Vec<Term<'a>> = order.iter().map(|c| c.encode(env)).collect();
    let vals: Vec<Term<'a>> = order.iter().map(|c| by_client[c].encode(env)).collect();
    Term::map_from_term_arrays(env, &keys, &vals).map_err(|_| Fallback)
}
