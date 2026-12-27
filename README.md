# Yex

[![CI](https://github.com/satoren/y_ex/actions/workflows/elixir.yml/badge.svg)](https://github.com/satoren/y_ex/actions/workflows/elixir.yml)
[![Coverage Status](https://coveralls.io/repos/github/satoren/y_ex/badge.svg?branch=main)](https://coveralls.io/github/satoren/y_ex?branch=main)
[![hex.pm version](https://img.shields.io/hexpm/v/y_ex.svg)](https://hex.pm/packages/y_ex)
[![hex.pm downloads](https://img.shields.io/hexpm/dt/y_ex.svg)](https://hex.pm/packages/y_ex)
[![hex.pm license](https://img.shields.io/hexpm/l/y_ex.svg)](https://github.com/satoren/y_ex/blob/main/LICENSE)
[![Last Updated](https://img.shields.io/github/last-commit/satoren/y_ex.svg)](https://github.com/satoren/y_ex/commits/main)

[Yjs](https://yjs.dev/) port for Elixir, written in Elixir

Documents, updates (v1 and v2) and awareness messages are exchangeable with Yjs and
[yrs](https://github.com/y-crdt/y-crdt).


A demo using the phoenix framework can be found [here](https://github.com/satoren/y-phoenix-channel).

## Installation

```elixir
def deps do
  [
    {:y_ex, "~> 0.15.0"}
  ]
end
```


No Rust is needed. With Rust 1.91 or later at hand and `{:rustler, "~> 0.38"}` among the
dependencies, a small native library is built that notices at once when a document is garbage
collected; without it that takes up to about a second. `config :y_ex, native_guard: false`
leaves it out.

## Feature parity


|                                         |                  yjs <br/>(13.6)                  |               yrs<br/>(0.28)               |                y_ex<br/>(0.15)               | 
|-----------------------------------------|:-------------------------------------------------:|:------------------------------------------:|:------------------------------------------:|
| YText: insert/delete                    |                     &#x2705;                      |                  &#x2705;                  |                  &#x2705;                  |
| YText: formatting attributes and deltas |                     &#x2705;                      |                  &#x2705;                  |                  &#x2705;                  |
| YText: embedded elements                |                     &#x2705;                      |                  &#x2705;                  |                  &#x2705;                  |
| YMap: update/delete                     |                     &#x2705;                      |                  &#x2705;                  |                  &#x2705;                  |
| YMap: weak links                        | &#x2705; <br/> <small>(weak-links branch)</small> |                  &#x2705;                  | &#x2705;<br/> <small>(experimental)</small>|
| YArray: insert/delete                   |                     &#x2705;                      |                  &#x2705;                  |                  &#x2705;                  |
| YArray & YText quotations               | &#x2705; <br/> <small>(weak links branch)</small> |                  &#x2705;                  | &#x2705;<br/> <small>(experimental)</small>|
| XML Element, Fragment and Text          |                     &#x2705;                      |                  &#x2705;                  |                  &#x2705;                  |
| Sub-documents                           |                     &#x2705;                      |                  &#x2705;                  | &#x2705;<br/> <small>(experimental)</small>|
| Binary values (Uint8Array)              |                     &#x2705;                      |                  &#x2705;                  |     &#x2705; <br/> <small>(Yex.Buffer)</small>     |
| Shared collections: observers           |                     &#x2705;                      |                  &#x2705;                  |                  &#x2705;                  |
| Shared collections: recursive nesting   |                     &#x2705;                      |                  &#x2705;                  |                  &#x2705;                  |
| Document observers                      |                     &#x2705;                      |                  &#x2705;                  |                  &#x2705;                  |
| Transaction: origins                    |                     &#x2705;                      |                  &#x2705;                  |                  &#x2705;                  |
| Snapshots                               |                     &#x2705;                      |                  &#x2705;                  |                  &#x2705;                  |
| Sticky indexes                          |                     &#x2705;                      |                  &#x2705;                  |                  &#x2705;                  |
| Undo Manager                            |                     &#x2705;                      |                  &#x2705;                  |                  &#x2705;                  |
| Awareness                               |                     &#x2705;                      |                  &#x2705;                  |                  &#x2705;                  |
| Network provider: WebSockets            |    &#x2705; <br/> <small>(y-websocket)</small>    |  &#x2705; <br/> <small>(yrs-warp)</small>  |                  &#x2705; <br/> <small>(y-phoenix-channel)</small>                   |
| Network provider: WebRTC                |     &#x2705; <br/> <small>(y-webrtc)</small>      | &#x2705; <br/> <small>(yrs-webrtc)</small> |                  &#x274C;                  |


