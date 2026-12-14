# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
Before 1.0, a minor version bump (0.x.0) may contain breaking changes; they are
marked **Breaking** below.

Entries for 0.10.5 and earlier are condensed from the GitHub release notes and
the commit history.

## [Unreleased]

### Changed

- The `reference` field of `%Yex.StickyIndex{}` now holds the Yjs v1 binary
  encoding instead of a FlexBuffers encoding, and the `flexbuffers` and `serde`
  crates are no longer dependencies. `StickyIndex.encode/1`, `encode_v1/1`,
  `encode_v2/1` and their decoders are unchanged. A `%Yex.StickyIndex{}` struct
  saved as an Erlang term by an earlier version can no longer be used; store
  the output of `StickyIndex.encode/1` instead.

### Fixed

- `StickyIndex.decode/2`, `decode_v1/2` and `decode_v2/2` set `assoc` to
  `:after` whatever the encoded index held, so a `:before` index came back
  with `assoc: :after` and `StickyIndex.assoc/1` returned `0`. They now keep
  the encoded association.
- The `Yex.StickyIndex` docs described the v1 encoding as FlexBuffers and the
  v2 encoding as JSON; both are the Yjs binary encodings. The `reference` type
  is now `binary()`.

## [0.14.0] - 2026-12-03

### Breaking

- **Elixir 1.16 or later is required** (was `~> 1.15`). CI covers Elixir
  1.16 to 1.20. ([#366])
- **`Yex.DocServer` handles document and awareness events before the next
  message.** `handle_update_v1/4`, `handle_awareness_change/4` and
  `handle_awareness_update/4` are no longer delivered to the worker as
  mailbox messages. After every callback, the worker takes the events from an
  internal `Yex.EventBuffer` and runs the handlers before it returns, so they
  run before the next message in the queue. This covers changes made through
  `Yex.Sync.SharedDoc.update_doc/3`, through the document from another
  process (which runs the change in the worker), and in the module's own
  callbacks. The previous mailbox scan did not cover these. ([#382], [#384])
  - A call's reply is sent before the events of its change are handled. A
    handler can call the caller back, and slow persistence no longer counts
    against the caller's timeout. Tests that checked a handler's effect right
    after a call returned may need to wait for the server (for example with
    `:sys.get_state/1`).
  - Events of changes made in the module's `init` are handled in
    `handle_continue/2`, before any message. A handler that stops the worker
    there still runs `terminate/2`.
  - A handler's timeout or `:hibernate` now applies to the callback's result
    (the last one given wins). An extra in `{:noreply, state, extra}` that is
    neither a timeout nor `:hibernate`, or a return that is not a handler
    result, stops the worker with an error naming the handler.
  - A `{:yex_event_buffer, buffer}` message for a buffer that the module
    created itself is passed to the module's `handle_info/2`.
- **Changed `Yex.DocServer` stop behaviour.** When the worker stops
  (`terminate/2`, or a callback returning a stop), the events left are handled
  one by one. A failing handler is logged and the next event is still
  handled, with the last state a handler returned. A failure no longer
  replaces the callback's stop reason and state, and the module's
  `terminate/2` always runs, with that last state. When a handler raises or
  returns a bad result, the events after it are kept for `terminate/2`. A
  handler that stops the worker drops every event left. Events of changes
  made in the module's `terminate/2` itself are not handled, as before.
  ([#382], [#384], [#385])
- **`Yex.snapshot/1` writes its bytes in Yjs order.** Bytes and structs kept
  from y_ex 0.13.0 and earlier still decode, compare and encode correctly.
  `Yex.Snapshot.t()` is now `@opaque`. ([#316])
- `Yex.Awareness.apply_update/3` returns
  `{:error, {:encoding_exception, message}}` and applies nothing when the
  update names a client id of 2^53 or more. Before, yrs masked the high bits
  and the entry was applied to another client, which could be the local one.
  The return type in the spec changed to match. ([#358])
- `Yex.Sync.SharedDoc`: an `unobserve/1` from a client that was not observing
  no longer starts the auto exit. A SharedDoc with no observers yet waits for
  `:auto_exit_timeout` as it should. A stray `:timeout` message no longer
  stops an unobserved SharedDoc. ([#381])

### Added

- `Yex.EventBuffer`: document and awareness events are kept in a buffer for
  the process to take, instead of being sent to its mailbox. ([#384], [#385])
  - `new/0`, `take/1`, `size/1` and `clear/1`. `take/1` returns the events as
    the same tuples the messages would be, in the order they happened, across
    every subscription that shares the buffer. `clear/1` drops the events
    without turning them into terms and returns how many it dropped. `size/1`
    counts the events without taking them.
  - A new `:buffer` option on `Yex.Doc.monitor_update/2`,
    `monitor_update_v1/2`, `monitor_update_v2/2`,
    `Yex.Awareness.monitor_update/2` and `monitor_change/2`.
  - A buffer belongs to the process that created it. Only that process can
    subscribe with it, `take/1` from it or `clear/1` it; any other process
    raises `ArgumentError`. `size/1` works from any process. The buffer stops
    filling when its owner exits.
  - When a change is committed in another process (a subdocument changed
    through the parent's reference), the buffer sends its owner
    `{:yex_event_buffer, buffer}` once until the events are taken.
- `Yex.Doc.monitor_transaction_cleanup/2` (`%Yex.TransactionCleanupEvent{}`,
  like Yjs `afterTransactionCleanup`), `Yex.Doc.monitor_destroy/2` and
  `Yex.Doc.subdocs/1`, plus the `Yex.state_vector()` and `Yex.delete_set()`
  types. ([#296])
- Snapshot persistence and history ([#316]):
  - `Yex.Snapshot.encode_v1/1`, `encode_v2/1`, `decode_v1/1` and
    `decode_v2/1` are byte-compatible with Yjs `encodeSnapshot` and
    `encodeSnapshotV2`.
  - `Yex.Snapshot.equal?/2`.
  - `Yex.Snapshot.encode_state_v1/2` and `encode_state_v2/2` take the
    document explicitly.
  - `Yex.Snapshot.create_doc/3` is Yjs `createDocFromSnapshot`.
  - `Yex.Text.to_delta/3` and `Yex.XmlText.to_delta/3` take a snapshot and a
    previous snapshot, and mark changes with `"ychange"`.
- `Yex.Sync.SharedDoc` launch options:
  - `:auto_exit_delay` waits after the last observer leaves before stopping.
    ([#349])
  - `:awareness_throttle` batches awareness broadcasts within a window.
    ([#351])
  - `:trap_exit` runs `terminate/2`, and with it the persistence's `unbind/3`,
    when a supervisor shuts the SharedDoc down. ([#379])

  All three default to the previous behaviour.

### Changed

- Malformed remote input returns `{:error, {:encoding_exception, _}}` instead
  of crashing the caller. Remote bytes are decoded and applied behind a single
  panic guard. This covers `apply_update_v1/v2`, sync updates (an update that
  makes yrs panic during integration), v1 decodes, `merge_updates_v1/2`
  (raised `:nif_panicked` before), sticky indexes and sync messages.
  ([#363], [#367])
- `Yex.Doc.monitor_update_v1/2`, `monitor_update_v2/2` and
  `monitor_subdocs/2` can be called inside `Yex.Doc.transaction/3`. Before,
  they raised `Yex.TransactionAcqError` there. ([#296])
- `Yex.Doc.destroy/1` raises `Yex.TransactionAcqError` instead of blocking
  the scheduler for good when the calling process holds one of its
  subdocuments in a transaction. ([#296])
- `insert_after/3` of `Yex.XmlFragment` and `Yex.XmlElement` now finds a
  reference node held under another worker pid. Before, the node was "not
  found" and the content was inserted at the start. ([#347])
- `insert_after/3`, `insert_after_and_get/3` and `as_prelim/1` of
  `Yex.XmlFragment` and `Yex.XmlElement` stop at an `XmlFragment` child
  instead of raising `Protocol.UndefinedError`. ([#344])
- Performance: fewer allocations when building terms. XML children are read
  in one NIF call, and large child lists are read on a dirty CPU scheduler.
  ([#343], [#344], [#347])
- Snapshot encodes and `to_delta/3` with a snapshot run on a dirty CPU
  scheduler. ([#316])
- Precompiled NIFs are built for NIF version 2.15 only, and `Yex.Nif` sets
  `nif_versions: ["2.15"]` explicitly. 2.15 loads on OTP 22 and later.
  ([#373])
- yrs 0.28.0 → 0.28.2 (Cargo.lock). ([#370], [#374])
- rustler crate 0.38 → 0.39, and the optional `:rustler` dependency is
  `~> 0.38`. ([#320])
- `native/yex/Cargo.toml` declares `rust-version = "1.95"`, the minimum Rust
  for building the NIF from source with yrs 0.28. ([#378])

### Fixed

- `Yex.UndoManager.new/2` and `new_with_options/3` raise
  `Yex.TransactionAcqError` instead of `ErlangError` `:nif_panicked` when
  another process opens a transaction while the manager attaches. They also no
  longer leave a destroy observer that points at a freed manager. ([#336])
- `Yex.Doc.force_gc/1` inside a transaction keeps the items that the
  transaction deleted, so observers see their deletes. ([#357])
- `Yex.Sync.SharedDoc`: a server-side change followed by the last observer
  leaving, or by a supervisor shutdown, is passed to the persistence's
  `update_v1/4` before the server stops. ([#382])
- An origin that holds a resource could be garbage-collected during
  `Yex.Doc.transaction/3` and reach observers as a stale term. ([#382])
- `Yex.Sync.SharedDoc` logged awareness broadcast errors with a tuple that
  `:logger` could not format. ([#383])
- The `collection_id` type of `Yex.Doc.Options` allows `nil`, which is its
  default. Dialyzer no longer rejects options built from the default struct.
  ([#356])

## [0.13.0] - 2026-10-15

### Breaking

- `%Yex.Doc.Options{}` defaults `client_id` to `nil`, which picks a random id,
  instead of `0`. This affects `Yex.Doc.with_options/2` and every
  `Yex.DocServer` started with a `:doc_option` and no `client_id`. To keep the
  old behaviour, pass `client_id: 0`. ([#289])
- Buffer values (`Uint8Array` in Yjs) are read back as
  `%Yex.Buffer{data: binary}` instead of a list of bytes. A binary that is not
  valid UTF-8 is stored as a buffer instead of failing. ([#318], [#323])
- New `ArgumentError`s for caller mistakes that used to succeed silently or
  panic ([#287], [#286], [#337]):
  - a client id above 2^53 - 1 in `Yex.Doc.Options`,
    `Yex.Awareness.encode_update/2` or `Yex.Awareness.remove_states/2`;
  - a scope from another document in `Yex.UndoManager.new/2`,
    `new_with_options/3` or `expand_scope/2`;
  - inserting a `Yex.Doc` into itself or into one of its own subdocuments.
- `Yex.Doc.transaction/3` commits when its function raises, throws or exits,
  as `transact` does in Yjs. There is no rollback. ([#294])
- `Yex.Sync.SharedDoc` with `auto_exit: true` (the default) stops after
  `:auto_exit_timeout` (new, 5000 ms by default) when nobody ever observes it.
  `update_doc/3` returns `{:error, ...}` when its function raises or throws,
  instead of crashing the SharedDoc. ([#319])

### Added

- `Yex.Buffer` for binary values. ([#318])
- `Yex.Doc.root_refs/1`. ([#290])
- `Yex.Doc.force_gc/1`, `load/1` and `destroy/1`. ([#321])
- `Yex.Map.clear/1`. ([#292])
- Update utilities that don't need a document, at Yjs parity. ([#312])
- XML tree walker, query selectors and `XmlText` node attributes. ([#293])
- `Yex.UndoManager` stack events, stack item meta and stack sizes. ([#288])
- `branch_id`, `alive?` and `resolve` for shared-type identity. ([#291])

### Changed

- Lower NIF term encoding and per-call overhead. ([#322])

### Fixed

- Observing inside `Yex.Doc.transaction/3` joins the open transaction.
  ([#285])
- Subdocuments: the removed doc's own resource is returned when a subdoc guid
  is reused ([#295]). The inserted document, not the target, is checked
  before it is integrated ([#334]).

## [0.12.1] - 2026-09-30

### Added

- `tracked_origins` in `Yex.UndoManager.Options`. ([#277])
- Undo and redo report the undo manager as the origin. ([#278])

### Changed

- Large updates, merges, encodes and JSON reads run on dirty CPU schedulers.
  ([#263], [#280])

### Fixed

- Resource destructors no longer lock the document store. ([#275])

## [0.12.0] - 2026-09-25

### Breaking

- `Yex.Array.move_to/3` is removed: yrs 0.28 dropped the move operation.
  ([#257])
- `Yex.TransactionAcqError` is raised when a transaction can't be acquired:
  for a nested `Yex.Doc.transaction/3` (was `RuntimeError`), when the NIF
  cannot acquire a transaction (was the bare `:transaction_acq_error` atom),
  and from the root getters when another process holds a transaction. ([#272])
- `Yex.UndoManager.new/2`, `new_with_options/3`, `undo/1`, `redo/1`,
  `expand_scope/2` and `clear/1` raise `Yex.TransactionAcqError` when a
  transaction is open on the document. They could deadlock before. ([#252],
  [#272])
- Internal `Yex.Nif` signatures changed (only matters when calling `Yex.Nif`
  directly).

### Added

- `Yex.Doc.prune_pending/1`. ([#253])
- `Yex.UndoManager.undo_with_result/1`, `redo_with_result/1`, `can_undo?/1`
  and `can_redo?/1`. ([#252])

### Changed

- yrs 0.28.0 ([#257]) and rustler 0.38.0 ([#265]).

### Fixed

- The root getters work inside `Yex.Doc.transaction/3` and use the current
  transaction. ([#258], [#252])
- `Yex.SharedType.unobserve/1` and `unobserve_deep/1` work inside
  `Yex.Doc.transaction/3` and after the observed type has been deleted.
  ([#257])
- Undo managers waiting on an open transaction are released when it ends,
  even if its owner crashed. ([#272])

## [0.11.0] - 2026-09-09

### Added

- `update_debug` APIs for the lib0 v1 and v2 formats. ([#235])
- `Yex.StickyIndex` serialization APIs. ([#237])
- `get_pending_update` and `get_pending_ds`. ([#239])
- Snapshot and time-travel APIs. ([#240])
- JSONPath APIs. ([#241])
- Embed insertion for `Yex.Text` and `Yex.XmlText`, with attributes. ([#244])

### Changed

- Subdocument handling and caching were reworked. ([#242])

## [0.10.5] - 2026-04-09

### Added

- `merge_updates_v1` and `merge_updates_v2`. ([#228])

## [0.10.4] - 2026-04-08

### Changed

- Performance optimizations. ([#227])

## [0.10.3] - 2026-04-08

### Changed

- Doc NIF calls run in the worker process for the Yex API. ([#223])
- Performance optimizations for `Yex.DocServer`, and a fast-path decode for v1
  sync and awareness messages. ([#224], [#225])

## [0.10.2] - 2025-12-12

### Added

- Weak link support (`Yex.WeakLink`). ([#215])

### Fixed

- Non-string values passed as `XmlPrelim` attribute values. ([#218])

## [0.10.1] - 2025-12-08

### Added

- `Yex.Map.keys/1` and `values/1`. ([#202])
- `String.Chars` for the XML and text types. ([#208])

### Fixed

- Negative indices are treated as offsets from the end, and `delete_range` is
  capped to the overlapping bounds. ([#203])

### Changed

- yrs 0.25.0. ([#211])

## [0.10.0] - 2025-11-21

### Breaking

- The `*_and_get` functions (`Yex.Array.insert_and_get`/`push_and_get`,
  `Yex.Map.set_and_get`, and `insert_and_get`/`insert_after_and_get`/
  `push_and_get` of `Yex.XmlElement` and `Yex.XmlFragment`) return the value
  directly and raise on failure, instead of returning `{:ok, value} | :error`.
  ([#198])
- `get/2` of `Yex.Array`, `Yex.Map`, `Yex.XmlElement` and `Yex.XmlFragment`
  is no longer deprecated and returns the value directly (`get/3`, with a
  default of `nil`), instead of `{:ok, value} | :error`. ([#198])

### Added

- `get_lazy/3` for the same modules. ([#198])

## [0.9.2] - 2025-11-20

### Added

- `insert_and_get` helpers. ([#195])

### Fixed

- Typespecs. ([#194])

## [0.9.1] - 2025-11-19

### Changed

- Faster `Enum.at/2` on `Yex.Array`. ([#191])

## [0.9.0] - 2025-10-21

### Added

- Experimental subdocument support. ([#173])

### Fixed

- `Yex.Sync.SharedDoc` awareness no longer disappears after 15 seconds.
  ([#186])

## [0.8.0] - 2025-05-16

### Breaking

- Integers that can be safely represented as f64 are converted to floats, as
  in JavaScript. Code that stores, reads back and compares integers may be
  affected. ([#158])

### Changed

- yrs 0.23.1. ([#155])

## [0.7.3] - 2025-03-20

### Added

- `Yex.Sync.SharedDoc.update_doc/3`. ([#149])

## [0.7.2] - 2025-03-17

### Added

- `as_prelim`. ([#141])

## [0.7.1] - 2025-02-12

### Added

- `Yex.XmlElement.get_tag/1`. ([#134])
- Protocol updates. ([#122])

## [0.7.0] - 2025-01-20

### Added

- `observe` and `observe_deep`. ([#76])
- `Yex.StickyIndex`. ([#107])
- `Yex.UndoManager`. ([#103])
- `XmlElementPrelim` accepts attributes as a map. ([#104])

### Changed

- Error handling, transaction acquisition (`try_` variants), document
  structure and a worker process were reworked. ([#111], [#113], [#115],
  [#114])

## [0.6.5] - 2024-11-18

### Breaking

- The experimental `Yex.Managed.SharedDoc` is removed. ([#88])

### Added

- `Yex.DocServer`, and `Yex.Sync.SharedDoc` reimplemented on top of it.
  ([#90], [#92])
- `Yex.Array.insert_list`. ([#79])
- `Yex.Array.move_to`. ([#97])
- Transaction origins accept any term. ([#86])
- Metadata for the monitor functions. ([#91])

### Fixed

- Auth message encoding. ([#89])
- Unobserving in SharedDoc removes the awareness of the same origin. ([#100])

### Changed

- yrs 0.21.3. ([#87])

## [0.6.4] - 2024-10-11

### Changed

- Lower requirement for `rustler_precompiled`. ([#74])
- yrs 0.21.2. ([#70])

## [0.6.3] - 2024-10-11

### Added

- `parent` for the XML types. ([#65])
- Awareness origin. ([#71])

### Changed

- Received messages are not echoed back to the sender. ([#72])
- yrs 0.21.1. ([#64])

### Fixed

- The origin value in update events. ([#68])

## [0.6.2] - 2024-09-08

### Changed

- Reverted the `rustler_precompiled` requirement to `~> 0.7`.
- yrs 0.21.1. ([#59])

## [0.6.1] - 2024-09-08

### Breaking

- `get` is renamed to `fetch` (with `fetch!`); `get` is deprecated. ([#53])

### Added

- `children` for `Yex.XmlElement` and `Yex.XmlFragment`. ([#54])
- Shared types can be compared in Elixir. ([#58])

### Fixed

- Thread safety. ([#49])
- Accessing a shared type after deletion raises an error. ([#57])

### Changed

- yrs 0.21.0. ([#47])

## [0.6.0] - 2024-08-21

### Breaking

- Delta keys `insert`, `delete`, `retain` and `attributes` are atoms.
  ([#36])
- Minor return type changes. ([#43])

### Added

- XML support. ([#40])

## [0.5.1] - 2024-08-03

### Added

- `Yex.Text.to_delta` and `apply_delta`. ([#32])

## [0.5.0] - 2024-07-27

### Added

- `Yex.Sync.SharedDoc`. ([#30])

## [0.4.0] - 2024-07-25

### Breaking

- The initial state can be passed to the persistence. ([#28])

## [0.3.5] - 2024-07-25

### Added

- Managed shared document. ([#26])

## [0.3.0] - 2024-07-23

### Added

- Sync and awareness protocol. ([#20])

Releases 0.3.2, 0.3.3 and 0.3.4 (2024-07-23) contain build fixes.

## [0.2.0] - 2024-07-21

### Breaking

- Reverted the default update format to v1.

## [0.1.0] - 2024-07-21

### Breaking

- The default update format is v2. ([#16])

## [0.0.5] - 2024-07-20

- Initial releases (0.0.3 to 0.0.5): precompiled NIFs with
  `rustler_precompiled`.

[Unreleased]: https://github.com/satoren/y_ex/compare/v0.14.0...HEAD
[0.14.0]: https://github.com/satoren/y_ex/compare/v0.13.0...v0.14.0
[0.13.0]: https://github.com/satoren/y_ex/compare/v0.12.1...v0.13.0
[0.12.1]: https://github.com/satoren/y_ex/compare/v0.12.0...v0.12.1
[0.12.0]: https://github.com/satoren/y_ex/compare/v0.11.0...v0.12.0
[0.11.0]: https://github.com/satoren/y_ex/compare/v0.10.5...v0.11.0
[0.10.5]: https://github.com/satoren/y_ex/compare/v0.10.4...v0.10.5
[0.10.4]: https://github.com/satoren/y_ex/compare/v0.10.3...v0.10.4
[0.10.3]: https://github.com/satoren/y_ex/compare/v0.10.2...v0.10.3
[0.10.2]: https://github.com/satoren/y_ex/compare/v0.10.1...v0.10.2
[0.10.1]: https://github.com/satoren/y_ex/compare/v0.10.0...v0.10.1
[0.10.0]: https://github.com/satoren/y_ex/compare/v0.9.2...v0.10.0
[0.9.2]: https://github.com/satoren/y_ex/compare/v0.9.1...v0.9.2
[0.9.1]: https://github.com/satoren/y_ex/compare/v0.9.0...v0.9.1
[0.9.0]: https://github.com/satoren/y_ex/compare/v0.8.0...v0.9.0
[0.8.0]: https://github.com/satoren/y_ex/compare/v0.7.3...v0.8.0
[0.7.3]: https://github.com/satoren/y_ex/compare/v0.7.2...v0.7.3
[0.7.2]: https://github.com/satoren/y_ex/compare/v0.7.1...v0.7.2
[0.7.1]: https://github.com/satoren/y_ex/compare/v0.7.0...v0.7.1
[0.7.0]: https://github.com/satoren/y_ex/compare/v0.6.5...v0.7.0
[0.6.5]: https://github.com/satoren/y_ex/compare/v0.6.4...v0.6.5
[0.6.4]: https://github.com/satoren/y_ex/compare/v0.6.3...v0.6.4
[0.6.3]: https://github.com/satoren/y_ex/compare/v0.6.2...v0.6.3
[0.6.2]: https://github.com/satoren/y_ex/compare/v0.6.1...v0.6.2
[0.6.1]: https://github.com/satoren/y_ex/compare/v0.6.0...v0.6.1
[0.6.0]: https://github.com/satoren/y_ex/compare/v0.5.1...v0.6.0
[0.5.1]: https://github.com/satoren/y_ex/compare/v0.5.0...v0.5.1
[0.5.0]: https://github.com/satoren/y_ex/compare/v0.4.0...v0.5.0
[0.4.0]: https://github.com/satoren/y_ex/compare/v0.3.5...v0.4.0
[0.3.5]: https://github.com/satoren/y_ex/compare/v0.3.4...v0.3.5
[0.3.0]: https://github.com/satoren/y_ex/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/satoren/y_ex/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/satoren/y_ex/compare/v0.0.5...v0.1.0
[0.0.5]: https://github.com/satoren/y_ex/compare/v0.0.3...v0.0.5

[#16]: https://github.com/satoren/y_ex/pull/16
[#20]: https://github.com/satoren/y_ex/pull/20
[#26]: https://github.com/satoren/y_ex/pull/26
[#28]: https://github.com/satoren/y_ex/pull/28
[#30]: https://github.com/satoren/y_ex/pull/30
[#32]: https://github.com/satoren/y_ex/pull/32
[#36]: https://github.com/satoren/y_ex/pull/36
[#40]: https://github.com/satoren/y_ex/pull/40
[#43]: https://github.com/satoren/y_ex/pull/43
[#47]: https://github.com/satoren/y_ex/pull/47
[#49]: https://github.com/satoren/y_ex/pull/49
[#53]: https://github.com/satoren/y_ex/pull/53
[#54]: https://github.com/satoren/y_ex/pull/54
[#57]: https://github.com/satoren/y_ex/pull/57
[#58]: https://github.com/satoren/y_ex/pull/58
[#59]: https://github.com/satoren/y_ex/pull/59
[#64]: https://github.com/satoren/y_ex/pull/64
[#65]: https://github.com/satoren/y_ex/pull/65
[#68]: https://github.com/satoren/y_ex/pull/68
[#70]: https://github.com/satoren/y_ex/pull/70
[#71]: https://github.com/satoren/y_ex/pull/71
[#72]: https://github.com/satoren/y_ex/pull/72
[#74]: https://github.com/satoren/y_ex/pull/74
[#76]: https://github.com/satoren/y_ex/pull/76
[#79]: https://github.com/satoren/y_ex/pull/79
[#86]: https://github.com/satoren/y_ex/pull/86
[#87]: https://github.com/satoren/y_ex/pull/87
[#88]: https://github.com/satoren/y_ex/pull/88
[#89]: https://github.com/satoren/y_ex/pull/89
[#90]: https://github.com/satoren/y_ex/pull/90
[#91]: https://github.com/satoren/y_ex/pull/91
[#92]: https://github.com/satoren/y_ex/pull/92
[#97]: https://github.com/satoren/y_ex/pull/97
[#100]: https://github.com/satoren/y_ex/pull/100
[#103]: https://github.com/satoren/y_ex/pull/103
[#104]: https://github.com/satoren/y_ex/pull/104
[#107]: https://github.com/satoren/y_ex/pull/107
[#111]: https://github.com/satoren/y_ex/pull/111
[#113]: https://github.com/satoren/y_ex/pull/113
[#114]: https://github.com/satoren/y_ex/pull/114
[#115]: https://github.com/satoren/y_ex/pull/115
[#122]: https://github.com/satoren/y_ex/pull/122
[#134]: https://github.com/satoren/y_ex/pull/134
[#141]: https://github.com/satoren/y_ex/pull/141
[#149]: https://github.com/satoren/y_ex/pull/149
[#155]: https://github.com/satoren/y_ex/pull/155
[#158]: https://github.com/satoren/y_ex/pull/158
[#173]: https://github.com/satoren/y_ex/pull/173
[#186]: https://github.com/satoren/y_ex/pull/186
[#191]: https://github.com/satoren/y_ex/pull/191
[#194]: https://github.com/satoren/y_ex/pull/194
[#195]: https://github.com/satoren/y_ex/pull/195
[#198]: https://github.com/satoren/y_ex/pull/198
[#202]: https://github.com/satoren/y_ex/pull/202
[#203]: https://github.com/satoren/y_ex/pull/203
[#208]: https://github.com/satoren/y_ex/pull/208
[#211]: https://github.com/satoren/y_ex/pull/211
[#215]: https://github.com/satoren/y_ex/pull/215
[#218]: https://github.com/satoren/y_ex/pull/218
[#223]: https://github.com/satoren/y_ex/pull/223
[#224]: https://github.com/satoren/y_ex/pull/224
[#225]: https://github.com/satoren/y_ex/pull/225
[#227]: https://github.com/satoren/y_ex/pull/227
[#228]: https://github.com/satoren/y_ex/pull/228
[#235]: https://github.com/satoren/y_ex/pull/235
[#237]: https://github.com/satoren/y_ex/pull/237
[#239]: https://github.com/satoren/y_ex/pull/239
[#240]: https://github.com/satoren/y_ex/pull/240
[#241]: https://github.com/satoren/y_ex/pull/241
[#242]: https://github.com/satoren/y_ex/pull/242
[#244]: https://github.com/satoren/y_ex/pull/244
[#252]: https://github.com/satoren/y_ex/pull/252
[#253]: https://github.com/satoren/y_ex/pull/253
[#257]: https://github.com/satoren/y_ex/pull/257
[#258]: https://github.com/satoren/y_ex/pull/258
[#263]: https://github.com/satoren/y_ex/pull/263
[#265]: https://github.com/satoren/y_ex/pull/265
[#272]: https://github.com/satoren/y_ex/pull/272
[#275]: https://github.com/satoren/y_ex/pull/275
[#277]: https://github.com/satoren/y_ex/pull/277
[#278]: https://github.com/satoren/y_ex/pull/278
[#280]: https://github.com/satoren/y_ex/pull/280
[#285]: https://github.com/satoren/y_ex/pull/285
[#286]: https://github.com/satoren/y_ex/pull/286
[#287]: https://github.com/satoren/y_ex/pull/287
[#288]: https://github.com/satoren/y_ex/pull/288
[#289]: https://github.com/satoren/y_ex/pull/289
[#290]: https://github.com/satoren/y_ex/pull/290
[#291]: https://github.com/satoren/y_ex/pull/291
[#292]: https://github.com/satoren/y_ex/pull/292
[#293]: https://github.com/satoren/y_ex/pull/293
[#294]: https://github.com/satoren/y_ex/pull/294
[#295]: https://github.com/satoren/y_ex/pull/295
[#296]: https://github.com/satoren/y_ex/pull/296
[#312]: https://github.com/satoren/y_ex/pull/312
[#316]: https://github.com/satoren/y_ex/pull/316
[#318]: https://github.com/satoren/y_ex/pull/318
[#319]: https://github.com/satoren/y_ex/pull/319
[#320]: https://github.com/satoren/y_ex/pull/320
[#321]: https://github.com/satoren/y_ex/pull/321
[#322]: https://github.com/satoren/y_ex/pull/322
[#323]: https://github.com/satoren/y_ex/pull/323
[#334]: https://github.com/satoren/y_ex/pull/334
[#336]: https://github.com/satoren/y_ex/pull/336
[#337]: https://github.com/satoren/y_ex/pull/337
[#343]: https://github.com/satoren/y_ex/pull/343
[#344]: https://github.com/satoren/y_ex/pull/344
[#347]: https://github.com/satoren/y_ex/pull/347
[#349]: https://github.com/satoren/y_ex/pull/349
[#351]: https://github.com/satoren/y_ex/pull/351
[#356]: https://github.com/satoren/y_ex/pull/356
[#357]: https://github.com/satoren/y_ex/pull/357
[#358]: https://github.com/satoren/y_ex/pull/358
[#363]: https://github.com/satoren/y_ex/pull/363
[#366]: https://github.com/satoren/y_ex/pull/366
[#367]: https://github.com/satoren/y_ex/pull/367
[#370]: https://github.com/satoren/y_ex/pull/370
[#373]: https://github.com/satoren/y_ex/pull/373
[#374]: https://github.com/satoren/y_ex/pull/374
[#378]: https://github.com/satoren/y_ex/pull/378
[#379]: https://github.com/satoren/y_ex/pull/379
[#381]: https://github.com/satoren/y_ex/pull/381
[#382]: https://github.com/satoren/y_ex/pull/382
[#383]: https://github.com/satoren/y_ex/pull/383
[#384]: https://github.com/satoren/y_ex/pull/384
[#385]: https://github.com/satoren/y_ex/pull/385
