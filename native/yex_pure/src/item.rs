//! Zero-copy reads of the store's item records (`Yex.Pure.Item`):
//! `{:item, id, len, left, right, origin, right_origin, parent, parent_sub,
//!   content, ulen, deleted, keep, redone}`.

#![allow(dead_code)]
use crate::budget;
use crate::{Fallback, R};
use rustler::sys::{c_int, enif_get_tuple, ErlNifTerm};
use rustler::{Binary, Env, Term};
use std::mem::MaybeUninit;

pub const ARITY: usize = 14;
pub const ID: usize = 1;
pub const LEN: usize = 2;
pub const LEFT: usize = 3;
pub const RIGHT: usize = 4;
pub const ORIGIN: usize = 5;
pub const RIGHT_ORIGIN: usize = 6;
pub const PARENT: usize = 7;
pub const PARENT_SUB: usize = 8;
pub const CONTENT: usize = 9;
pub const ULEN: usize = 10;
pub const DELETED: usize = 11;
pub const KEEP: usize = 12;
pub const REDONE: usize = 13;

#[derive(Clone, Copy)]
pub struct Rec<'a> {
    env: Env<'a>,
    fields: &'a [ErlNifTerm],
}

impl<'a> Rec<'a> {
    #[inline]
    pub fn get(&self, i: usize) -> Term<'a> {
        unsafe { Term::new(self.env, self.fields[i]) }
    }

    #[inline]
    pub fn len(&self) -> R<u64> {
        self.get(LEN).decode().map_err(|_| Fallback)
    }
}

/// The fields of a tuple, without copying (None if `t` is not a tuple).
#[inline]
pub fn tuple<'a>(t: Term<'a>) -> Option<&'a [ErlNifTerm]> {
    let env = t.get_env();
    let mut arity: c_int = 0;
    let mut ptr = MaybeUninit::uninit();
    unsafe {
        if enif_get_tuple(env.as_c_arg(), t.as_c_arg(), &mut arity, ptr.as_mut_ptr()) != 1 {
            return None;
        }
        Some(std::slice::from_raw_parts(
            ptr.assume_init(),
            arity as usize,
        ))
    }
}

/// Reads `t` as an item record.
#[inline]
pub fn rec<'a>(t: Term<'a>) -> R<Rec<'a>> {
    match tuple(t) {
        Some(fields) if fields.len() == ARITY => Ok(Rec {
            env: t.get_env(),
            fields,
        }),
        _ => Err(Fallback),
    }
}

/// A tuple of at most 4 elements as an array, without allocating (None otherwise).
#[inline]
pub fn small_tuple<'a>(t: Term<'a>) -> Option<([Term<'a>; 4], usize)> {
    let f = tuple(t)?;
    if f.len() > 4 {
        return None;
    }
    let mut a = [t; 4];
    for (i, x) in f.iter().enumerate() {
        a[i] = unsafe { Term::new(t.get_env(), *x) };
    }
    Some((a, f.len()))
}

/// A binary about to be written: see `budget::bytes`.
#[inline]
pub fn binary<'a>(t: Term<'a>) -> R<Binary<'a>> {
    let b: Binary = t.decode().map_err(|_| Fallback)?;
    budget::bytes(b.len())?;
    Ok(b)
}
