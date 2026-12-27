//! Delete set encoding (v1 and v2 layouts), mirroring `Yex.Pure.Update.encode_ds/1`
//! and `Yex.Pure.UpdateV2.encode_ds/1`.

use crate::budget::tick;
use crate::decode::{timed, wrap};
use crate::writer;
use crate::{Fallback, R};
use rustler::types::map::MapIterator;
use rustler::{Encoder, Env, OwnedBinary, Term};

/// `ds`: `%{client => [{clock, len}]}`; `pend`: more ranges as `[{client, clock, len}]`
/// (the store's not yet folded deletions).
#[rustler::nif]
fn encode_ds_nif<'a>(env: Env<'a>, ds: Term<'a>, pend: Vec<(u64, u64, u64)>, v2: bool) -> Term<'a> {
    timed(env, || encode(env, ds, &pend, v2))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn encode_ds_dirty<'a>(
    env: Env<'a>,
    ds: Term<'a>,
    pend: Vec<(u64, u64, u64)>,
    v2: bool,
) -> Term<'a> {
    wrap(env, encode(env, ds, &pend, v2))
}

fn encode<'a>(env: Env<'a>, ds: Term<'a>, pend: &[(u64, u64, u64)], v2: bool) -> R<Term<'a>> {
    let mut by_client: std::collections::HashMap<u64, Vec<(u64, u64)>> =
        std::collections::HashMap::new();
    for (c, list) in MapIterator::new(ds).ok_or(Fallback)? {
        let c: u64 = c.decode().map_err(|_| Fallback)?;
        let r: Vec<(u64, u64)> = list.decode().map_err(|_| Fallback)?;
        by_client.entry(c).or_default().extend(r);
    }
    for &(c, k, l) in pend {
        by_client.entry(c).or_default().push((k, l));
    }
    let mut entries: Vec<(u64, Vec<(u64, u64)>)> = Vec::new();
    for (c, mut r) in by_client {
        r.sort_unstable();
        let mut m: Vec<(u64, u64)> = Vec::with_capacity(r.len());
        for (k, l) in r {
            match m.last_mut() {
                Some((pk, pl)) if k <= *pk + *pl => *pl = (*pl).max(k + l - *pk),
                _ => m.push((k, l)),
            }
        }
        if !m.is_empty() {
            entries.push((c, m));
        }
    }
    entries.sort_unstable_by_key(|e| std::cmp::Reverse(e.0));
    let mut out = Vec::with_capacity(16);
    writer::var_uint(&mut out, entries.len() as u64);
    for (c, ranges) in &entries {
        writer::var_uint(&mut out, *c);
        writer::var_uint(&mut out, ranges.len() as u64);
        let mut cur = 0u64;
        for &(k, l) in ranges {
            tick(1)?;
            if v2 {
                if l == 0 || k < cur {
                    return Err(Fallback);
                }
                writer::var_uint(&mut out, k - cur);
                writer::var_uint(&mut out, l - 1);
                cur = k + l;
            } else {
                writer::var_uint(&mut out, k);
                writer::var_uint(&mut out, l);
            }
        }
    }
    let mut ob = OwnedBinary::new(out.len());
    ob.as_mut_slice().copy_from_slice(&out);
    Ok(ob.release(env).encode(env))
}
