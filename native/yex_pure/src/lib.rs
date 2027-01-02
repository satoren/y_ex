//! Hot primitives of `Yex.LocalDoc`, the documents in Elixir (`Yex.Pure.*`). Nothing here
//! uses yrs. Called through `Yex.Pure.Native`.
//!
//! The document model stays in Elixir: these functions only translate between the
//! Yjs binary update format and the Elixir terms that `Yex.Pure.Update` uses. Each one
//! returns `{:ok, result}` or `:fallback`. `:fallback` means "let the Elixir code do
//! it": malformed input (so that Elixir raises the same errors as before) and the rare
//! shapes this crate does not handle (weak links, big integers, floats inside JSON...).

mod any;
mod atoms;
mod budget;
mod decode;
mod ds;
mod encode;
mod item;
mod json;
mod load;
mod reader;
mod seen;
mod term;
mod text;
mod v2;
mod writer;

/// Raised internally when the Elixir implementation should handle the input.
#[derive(Debug)]
pub struct Fallback;

pub type R<T> = Result<T, Fallback>;

/// Whether this library is there: Elixir answers `false` until it is loaded.
#[rustler::nif]
fn loaded() -> bool {
    true
}

rustler::init!("Elixir.Yex.Pure.Native");
