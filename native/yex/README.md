# yex NIF

The Rust NIF behind [y_ex](https://github.com/satoren/y_ex). It wraps
[yrs](https://github.com/y-crdt/y-crdt) with [Rustler](https://github.com/rusterlium/rustler)
and is loaded by `Yex.Nif` (`lib/nif.ex`).

## Precompiled and local builds

Releases ship precompiled NIFs through
[rustler_precompiled](https://github.com/philss/rustler_precompiled), so users of the
Hex package do not need Rust. To build the NIF from source instead, add `:rustler` to
your dependencies and set:

```elixir
config :rustler_precompiled, :force_build, y_ex: true
```

or set the environment variable `RUSTLER_PRECOMPILATION_YEX_BUILD=true`. This repository
itself always builds from source (see `config/config.exs`). The Rust version used by CI
and releases is pinned in `.tool-versions`.

## Version

The crate version in `Cargo.toml` is not used for releases: the precompiled NIFs are
published under the version in `mix.exs`.

## Tests

```sh
cargo test
cargo clippy -- -D warnings
cargo fmt --check
```
