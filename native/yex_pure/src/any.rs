//! lib0 `Any` values, mirroring `Yex.Pure.Lib0.read_any/1` and `Lib0.any/1`.

use crate::atoms;
use crate::budget::{self, tick};
use crate::item::binary;
use crate::reader::{safe, Reader, MAX_DEPTH};
use crate::seen::Seen;
use crate::term::make_tuple;
use crate::writer;
use crate::{Fallback, R};
use rustler::{Binary, Encoder, Env, Term, TermType};

/// Decodes one value. Strings and buffers are sub-binaries of `bin`.
pub fn read<'a>(env: Env<'a>, bin: &Binary<'a>, r: &mut Reader) -> R<Term<'a>> {
    read_nested(env, bin, r, 0)
}

fn read_nested<'a>(env: Env<'a>, bin: &Binary<'a>, r: &mut Reader, depth: u32) -> R<Term<'a>> {
    tick(1)?;
    let tag = r.u8()?;
    if matches!(tag, 117 | 118) && depth >= MAX_DEPTH {
        return Err(Fallback);
    }
    Ok(match tag {
        127 => atoms::undefined().encode(env),
        126 => atoms::nil().encode(env),
        125 => {
            let n = r.var_int()?;
            safe(n.unsigned_abs())?;
            n.encode(env)
        }
        124 => {
            let b = r.take(4)?;
            let f = f32::from_be_bytes([b[0], b[1], b[2], b[3]]);
            float(env, f as f64)
        }
        123 => {
            let b = r.take(8)?;
            let f = f64::from_be_bytes(b.try_into().unwrap());
            float(env, f)
        }
        122 => {
            let b = r.take(8)?;
            i64::from_be_bytes(b.try_into().unwrap()).encode(env)
        }
        121 => atoms::false_().encode(env),
        120 => atoms::true_().encode(env),
        119 => {
            let (o, l) = r.text()?;
            sub(env, bin, o, l)?
        }
        118 => {
            let n = r.var_uint()? as usize;
            let mut keys: Vec<Term<'a>> = Vec::with_capacity(n.min(1024));
            let mut seen: Seen<&[u8]> = Seen::default();
            let mut vals: Vec<Term<'a>> = Vec::with_capacity(n.min(1024));
            for _ in 0..n {
                let (o, l) = r.text()?;
                let v = read_nested(env, bin, r, depth + 1)?;
                if !seen.insert(&&r.buf[o..o + l]) {
                    continue;
                }
                keys.push(sub(env, bin, o, l)?);
                vals.push(v);
            }
            Term::map_from_term_arrays(env, &keys, &vals).map_err(|_| Fallback)?
        }
        117 => {
            let n = r.var_uint()? as usize;
            let mut items: Vec<Term<'a>> = Vec::with_capacity(n.min(4096));
            for _ in 0..n {
                items.push(read_nested(env, bin, r, depth + 1)?);
            }
            items.encode(env)
        }
        116 => {
            let (o, l) = r.var_bytes()?;
            make_tuple(env, &[atoms::buffer().encode(env), sub(env, bin, o, l)?])
        }
        _ => return Err(Fallback),
    })
}

/// Erlang has no float for these three.
fn float(env: Env, f: f64) -> Term {
    if f.is_finite() {
        f.encode(env)
    } else if f.is_nan() {
        atoms::nan().encode(env)
    } else if f > 0.0 {
        atoms::inf().encode(env)
    } else {
        atoms::neg_inf().encode(env)
    }
}

#[inline]
pub fn sub<'a>(env: Env<'a>, bin: &Binary<'a>, o: usize, l: usize) -> R<Term<'a>> {
    Ok(bin.make_subbinary(o, l).map_err(|_| Fallback)?.to_term(env))
}

// ------------------------------------------------------------------ encoding

pub fn write(out: &mut Vec<u8>, t: Term) -> R<()> {
    write_nested(out, t, 0)
}

/// Deeper values can only come from local edits; Elixir encodes those.
fn write_nested(out: &mut Vec<u8>, t: Term, depth: u32) -> R<()> {
    tick(1)?;
    if depth > MAX_DEPTH {
        return Err(Fallback);
    }
    match t.get_type() {
        TermType::Atom => {
            if t == atoms::nil().encode(t.get_env()) {
                out.push(126)
            } else if t == atoms::undefined().encode(t.get_env()) {
                out.push(127)
            } else if t == atoms::true_().encode(t.get_env()) {
                out.push(120)
            } else if t == atoms::false_().encode(t.get_env()) {
                out.push(121)
            } else if atoms::inf() == t {
                out.push(124);
                out.extend_from_slice(&0x7F80_0000u32.to_be_bytes());
            } else if atoms::neg_inf() == t {
                out.push(124);
                out.extend_from_slice(&0xFF80_0000u32.to_be_bytes());
            } else if atoms::nan() == t {
                out.push(123);
                out.extend_from_slice(&0x7FF8_0000_0000_0000u64.to_be_bytes());
            } else {
                return Err(Fallback);
            }
        }
        TermType::Integer => {
            let n: i64 = t.decode().map_err(|_| Fallback)?;
            write_int(out, n);
        }
        TermType::Float => {
            let f: f64 = t.decode().map_err(|_| Fallback)?;
            write_float(out, f);
        }
        TermType::Binary => {
            let b = binary(t)?;
            if std::str::from_utf8(b.as_slice()).is_ok() {
                out.push(119);
            } else {
                out.push(116);
            }
            writer::var_bytes(out, b.as_slice());
        }
        TermType::Tuple => {
            let els = rustler::types::tuple::get_tuple(t).map_err(|_| Fallback)?;
            if els.len() == 2 && els[0] == atoms::buffer().encode(t.get_env()) {
                let b = binary(els[1])?;
                out.push(116);
                writer::var_bytes(out, b.as_slice());
            } else {
                return Err(Fallback);
            }
        }
        TermType::List => {
            let n = t.list_length().map_err(|_| Fallback)?;
            out.push(117);
            writer::var_uint(out, n as u64);
            for el in t.into_list_iterator().map_err(|_| Fallback)? {
                write_nested(out, el, depth + 1)?;
            }
        }
        TermType::Map => {
            let env = t.get_env();
            if let Ok(s) = t.map_get(atoms::struct_().encode(env)) {
                if atoms::yex_buffer() == s {
                    let b: Binary = t
                        .map_get(atoms::data().encode(env))
                        .and_then(|d| d.decode())
                        .map_err(|_| Fallback)?;
                    budget::bytes(b.len())?;
                    out.push(116);
                    writer::var_bytes(out, b.as_slice());
                    return Ok(());
                }
                return Err(Fallback);
            }
            let size = t.map_size().map_err(|_| Fallback)?;
            // past 32 keys the iteration order is a hash order; leave that to Elixir
            if size > 32 {
                return Err(Fallback);
            }
            out.push(118);
            writer::var_uint(out, size as u64);
            for (k, v) in rustler::types::map::MapIterator::new(t).ok_or(Fallback)? {
                key_string(out, k)?;
                write_nested(out, v, depth + 1)?;
            }
        }
        _ => return Err(Fallback),
    }
    Ok(())
}

/// `Lib0.var_string(to_string(key))` for the key types `to_string/1` handles plainly.
fn key_string(out: &mut Vec<u8>, k: Term) -> R<()> {
    match k.get_type() {
        TermType::Binary => {
            writer::var_bytes(out, binary(k)?.as_slice());
        }
        TermType::Atom => {
            if k == atoms::nil().encode(k.get_env()) {
                writer::var_bytes(out, b"");
            } else {
                let s = k.atom_to_string().map_err(|_| Fallback)?;
                writer::var_bytes(out, s.as_bytes());
            }
        }
        TermType::Integer => {
            let n: i64 = k.decode().map_err(|_| Fallback)?;
            writer::var_bytes(out, n.to_string().as_bytes());
        }
        _ => return Err(Fallback),
    }
    Ok(())
}

pub fn write_int(out: &mut Vec<u8>, n: i64) {
    if (-0x7FFF_FFFF..=0x7FFF_FFFF).contains(&n) {
        out.push(125);
        writer::var_int(out, n);
        return;
    }
    let f = n as f64;
    let float_exact = n.unsigned_abs() < (1u64 << 53) || (f as i128) == n as i128;
    if float_exact && f32_exact(f) {
        out.push(124);
        out.extend_from_slice(&(f as f32).to_be_bytes());
    } else if float_exact {
        out.push(123);
        out.extend_from_slice(&f.to_be_bytes());
    } else {
        out.push(122);
        out.extend_from_slice(&n.to_be_bytes());
    }
}

pub fn write_float(out: &mut Vec<u8>, f: f64) {
    if f32_exact(f) {
        out.push(124);
        out.extend_from_slice(&(f as f32).to_be_bytes());
    } else {
        out.push(123);
        out.extend_from_slice(&f.to_be_bytes());
    }
}

#[inline]
fn f32_exact(f: f64) -> bool {
    let g = f as f32;
    g.is_finite() && (g as f64) == f
}

/// The values of `{:any_chunks | :json_chunks, chunks, n}` in order (`chunks` holds
/// `{length, list}`, the last one first).
pub fn chunk_values<'a>(chunks: Term<'a>) -> R<Vec<Term<'a>>> {
    let lists: Vec<(Term<'a>, Term<'a>)> = chunks.decode().map_err(|_| Fallback)?;
    let mut out = Vec::new();
    for (_, l) in lists.into_iter().rev() {
        for v in l.into_list_iterator().map_err(|_| Fallback)? {
            tick(1)?;
            out.push(v);
        }
    }
    Ok(out)
}
