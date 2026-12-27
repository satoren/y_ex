//! `Yex.Pure.Text.to_string/2` without the Elixir walk: concatenates the live string
//! contents of a text branch in list order.
//!
//! (A pass over the whole items map collecting the branch first was tried: map
//! iteration through the NIF API is slower than a lookup per struct.)

use crate::atoms;
use crate::budget::{self, tick};
use crate::decode::{timed, wrap};
use crate::item;
use crate::{Fallback, R};
use rustler::{Binary, Encoder, Env, OwnedBinary, Term};

#[rustler::nif]
fn text_string_nif<'a>(env: Env<'a>, items: Term<'a>, start: Term<'a>) -> Term<'a> {
    timed(env, || run(env, items, start))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn text_string_dirty<'a>(env: Env<'a>, items: Term<'a>, start: Term<'a>) -> Term<'a> {
    wrap(env, run(env, items, start))
}

fn run<'a>(env: Env<'a>, items: Term<'a>, start: Term<'a>) -> R<Term<'a>> {
    let mut out: Vec<u8> = Vec::new();
    chain(items, start, &mut out)?;
    let mut ob = OwnedBinary::new(out.len());
    ob.as_mut_slice().copy_from_slice(&out);
    Ok(ob.release(env).encode(env))
}

fn push_string(it: &item::Rec, out: &mut Vec<u8>) -> R<()> {
    if atoms::false_() == it.get(item::DELETED) {
        if let Some((c, n)) = item::small_tuple(it.get(item::CONTENT)) {
            if n == 2 && atoms::string() == c[0] {
                let s: Binary = c[1].decode().map_err(|_| Fallback)?;
                budget::bytes(s.len())?;
                out.extend_from_slice(s.as_slice());
            }
        }
    }
    Ok(())
}

/// Follows the `right` links with a lookup per struct.
fn chain<'a>(items: Term<'a>, start: Term<'a>, out: &mut Vec<u8>) -> R<()> {
    let mut cur = start;
    while atoms::nil() != cur {
        tick(1)?;
        let it = item::rec(items.map_get(cur).map_err(|_| Fallback)?)?;
        push_string(&it, out)?;
        cur = it.get(item::RIGHT);
    }
    Ok(())
}
