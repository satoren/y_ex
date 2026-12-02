# Yex

[![CI](https://github.com/satoren/y_ex/actions/workflows/elixir.yml/badge.svg)](https://github.com/satoren/y_ex/actions/workflows/elixir.yml)
[![Coverage Status](https://coveralls.io/repos/github/satoren/y_ex/badge.svg?branch=main)](https://coveralls.io/github/satoren/y_ex?branch=main)
[![hex.pm version](https://img.shields.io/hexpm/v/y_ex.svg)](https://hex.pm/packages/y_ex)
[![hex.pm downloads](https://img.shields.io/hexpm/dt/y_ex.svg)](https://hex.pm/packages/y_ex)
[![hex.pm license](https://img.shields.io/hexpm/l/y_ex.svg)](https://github.com/satoren/y_ex/blob/main/LICENSE)
[![Last Updated](https://img.shields.io/github/last-commit/satoren/y_ex.svg)](https://github.com/satoren/y_ex/commits/main)

[Yjs](https://yjs.dev/) port for Elixir using [y-crdt](https://github.com/y-crdt/y-crdt)


A demo using the phoenix framework can be found [here](https://github.com/satoren/y-phoenix-channel).

## Installation

```elixir
def deps do
  [
    {:y_ex, "~> 0.13.0"}
  ]
end
```

## Usage

### Documents and shared types

A `Yex.Doc` holds shared types: `Yex.Text`, `Yex.Map`, `Yex.Array` (and XML types).
Get one by name with `Yex.Doc.get_text/2`, `Yex.Doc.get_map/2` or `Yex.Doc.get_array/2`;
the same name returns the same type on every replica.

```elixir
doc = Yex.Doc.new()

text = Yex.Doc.get_text(doc, "text")
:ok = Yex.Text.insert(text, 0, "Hello")
:ok = Yex.Text.insert(text, 5, " World", %{"bold" => true})
Yex.Text.to_string(text)
# => "Hello World"

map = Yex.Doc.get_map(doc, "map")
:ok = Yex.Map.set(map, "title", "Notes")
Yex.Map.fetch(map, "title")
# => {:ok, "Notes"}

array = Yex.Doc.get_array(doc, "array")
:ok = Yex.Array.push(array, "one")
:ok = Yex.Array.push(array, "two")
Yex.Array.to_json(array)
# => ["one", "two"]
```

Group several changes into one transaction (and one update) with `Yex.Doc.transaction/3`:

```elixir
Yex.Doc.transaction(doc, fn ->
  Yex.Text.insert(text, 0, ">> ")
  Yex.Array.push(array, "three")
end)
```

### Syncing two documents

Replicas exchange binary updates. To send only what the other side is missing,
encode the receiver's state vector, ask the sender for the update since that state,
and apply it on the receiver:

```elixir
doc_a = Yex.Doc.new()
doc_b = Yex.Doc.new()

doc_a |> Yex.Doc.get_text("text") |> Yex.Text.insert(0, "Hello from A")

{:ok, state_vector_b} = Yex.encode_state_vector(doc_b)
{:ok, update} = Yex.encode_state_as_update(doc_a, state_vector_b)
:ok = Yex.apply_update(doc_b, update)

doc_b |> Yex.Doc.get_text("text") |> Yex.Text.to_string()
# => "Hello from A"
```

`Yex.encode_state_as_update(doc)` without a state vector encodes the whole document,
which is handy for persisting it. The encoding is compatible with Yjs (`Y.encodeStateVector`,
`Y.encodeStateAsUpdate`, `Y.applyUpdate`).

### Observing changes

`Yex.Doc.monitor_update/2` sends every committed change of the document to the calling
process as an update binary, ready to be forwarded to other replicas.
`Yex.SharedType.observe/2` sends a structured event for one shared type.

```elixir
doc = Yex.Doc.new()
text = Yex.Doc.get_text(doc, "text")

{:ok, _sub} = Yex.Doc.monitor_update(doc)
ref = Yex.SharedType.observe(text)

Yex.Doc.transaction(doc, "my-origin", fn ->
  Yex.Text.insert(text, 0, "Hello")
end)

receive do
  {:update_v1, update, "my-origin", ^doc} ->
    # `update` can be applied to another doc with Yex.apply_update/2
    update
end

receive do
  {:observe_event, ^ref, %Yex.TextEvent{delta: delta}, "my-origin", _metadata} ->
    delta
    # => [%{insert: "Hello"}]
end
```

The third element of both messages is the transaction origin (`nil` when none was given).
Stop with `Yex.Doc.demonitor_update/1` and `Yex.SharedType.unobserve/1`.
See also `Yex.SharedType.observe_deep/2` for nested types.

### Running a document on the server

* `Yex.Sync.SharedDoc` – a ready-made process that owns one document and speaks the
  [y-protocols](https://github.com/yjs/y-protocols) sync and awareness messages.
  Use it when Yjs clients connect over a socket: each connection calls
  `Yex.Sync.SharedDoc.start_sync/2` and `Yex.Sync.SharedDoc.send_yjs_message/2`, and
  receives `{:yjs, message, shared_doc}` to send back. It supports persistence
  (`Yex.Sync.SharedDoc.PersistenceBehaviour`) and stops automatically when no client is left.
* `Yex.DocServer` – the behaviour `SharedDoc` is built on. `use Yex.DocServer` when you need
  your own process around a document, with custom handling of updates and awareness.

The [y-phoenix-channel](https://github.com/satoren/y-phoenix-channel) demo shows
`Yex.Sync.SharedDoc` behind a Phoenix Channel with Yjs editors in the browser.


## Feature parity


|                                         |                  yjs <br/>(13.6)                  |               yrs<br/>(0.28)               |                y_ex<br/>(0.13)               | 
|-----------------------------------------|:-------------------------------------------------:|:------------------------------------------:|:------------------------------------------:|
| YText: insert/delete                    |                     &#x2705;                      |                  &#x2705;                  |                  &#x2705;                  |
| YText: formatting attributes and deltas |                     &#x2705;                      |                  &#x2705;                  |                  &#x2705;                  |
| YText: embeded elements                 |                     &#x2705;                      |                  &#x2705;                  |                  &#x2705;                  |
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


