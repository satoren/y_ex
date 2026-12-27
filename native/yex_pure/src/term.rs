//! Building terms without a heap allocation for each.

use crate::atoms;
use rustler::sys::{enif_make_tuple_from_array, ErlNifTerm};
use rustler::{Encoder, Env, Term};

/// The widest tuple made here: the item record of `Yex.Pure.Item`.
const WIDTH: usize = crate::item::ARITY;

/// `rustler::types::tuple::make_tuple`, which collects the terms into a `Vec` first.
#[inline]
pub fn make_tuple<'a>(env: Env<'a>, terms: &[Term<'a>]) -> Term<'a> {
    let mut raw: [ErlNifTerm; WIDTH] = [atoms::nil().encode(env).as_c_arg(); WIDTH];
    // panics when wider than WIDTH
    let raw = &mut raw[..terms.len()];
    for (r, t) in raw.iter_mut().zip(terms) {
        *r = t.as_c_arg();
    }
    unsafe {
        Term::new(
            env,
            enif_make_tuple_from_array(env.as_c_arg(), raw.as_ptr(), raw.len() as u32),
        )
    }
}

/// `{a, ...rest}`.
#[inline]
pub fn tag<'a>(env: Env<'a>, a: rustler::Atom, rest: &[Term<'a>]) -> Term<'a> {
    let mut v = [a.encode(env); 4];
    v[1..=rest.len()].copy_from_slice(rest);
    make_tuple(env, &v[..=rest.len()])
}
