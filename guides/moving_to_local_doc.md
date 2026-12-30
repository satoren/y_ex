# Moving from Yex.Doc to Yex.LocalDoc

y_ex has two implementations of Yjs documents:

- `Yex.Doc` with its shared types, `Yex.Awareness`, `Yex.UndoManager`, `Yex.DocServer` and
  `Yex.Sync.SharedDoc` run on [yrs](https://github.com/y-crdt/y-crdt), a native library.
- `Yex.LocalDoc`, `Yex.LocalAwareness`, `Yex.LocalDocServer` and `Yex.LocalSharedDoc` are
  written in Elixir.

**The next major version removes the first and keeps the second.** Until then both are
there, `Yex.Doc` works as before, and nothing warns about using it.

**`Yex.LocalDoc` and what goes with it are experimental in this version**: they may still
change in incompatible ways.

Stored updates, clients and other servers need no change: both read and write the same Yjs
updates (v1 and v2). So a project can move one place at a time, with the two exchanging
updates in between.

## What is different

A `Yex.Doc` is a handle to a document that changes. A `Yex.LocalDoc` is a value, like a map:
a function that writes returns the new document, and the old one stays as it was.

    iex> alias Yex.LocalDoc
    iex> text = LocalDoc.text("text")
    iex> doc = LocalDoc.new()
    iex> doc = LocalDoc.Text.insert(doc, text, 0, "Hello")
    iex> LocalDoc.Text.to_string(doc, text)
    "Hello"

- The document is the first argument of every function. A shared type such as `text` only
  names a place in it, so it can be a module attribute.
- The document belongs to the process that holds it. To share one between processes, keep
  it in a process, such as a `Yex.LocalSharedDoc` or a `Yex.LocalDocServer` of your own.
- Nothing is sent when it changes. Compare the document before and after instead.
- `insert`, `set` and the like return the document, not `:ok`.
- Where yrs and Yjs differ, `Yex.LocalDoc` does what Yjs does. For example, an update that
  arrives before one it builds on waits for it, and formatting past the end of a text adds
  newlines instead of raising.

## Documents and updates

| `Yex.Doc` | `Yex.LocalDoc` |
|---|---|
| `Yex.Doc.new()`, `Yex.Doc.with_options(options)` | `LocalDoc.new(client_id: 1, ...)` |
| `Yex.Doc.get_text(doc, "t")`, `get_array`, `get_map`, `get_xml_fragment` | `LocalDoc.text("t")`, `array`, `map`, `xml_fragment` |
| `Yex.apply_update(doc, update)`, `apply_update_v2` | `{:ok, doc} = LocalDoc.apply_update(doc, update, :v1)`, `:v2` |
| `Yex.encode_state_as_update(doc, sv)`, `..._v2` | `LocalDoc.encode_state_as_update(doc, sv, :v1)`, `:v2` |
| `{:ok, sv} = Yex.encode_state_vector(doc)` | `sv = LocalDoc.encode_state_vector(doc)` |
| `Yex.Doc.transaction(doc, origin, fun)` | mostly not needed; `LocalDoc.transaction(doc, origin, fun)` for long runs of edits |
| `Yex.get_pending_update(doc)`, `Yex.Doc.prune_pending(doc)` | `LocalDoc.pending_update(doc)`, `LocalDoc.prune_pending(doc)` |
| `Yex.SharedType.branch_id(type)`, `resolve(doc, id)` | `type.id`, `LocalDoc.resolve(doc, id)` |
| `Yex.snapshot(doc)` | `LocalDoc.snapshot(doc)` |
| `Yex.StickyIndex.new(text, i, :after)`, `get_offset(sticky)` | `LocalDoc.sticky_index(doc, text, i, :after)`, `LocalDoc.sticky_index_offset(doc, sticky)` |

The functions on updates without a document are in `Yex.LocalDoc.Update`, and those of
`Yex.Snapshot` and `Yex.StickyIndex` in modules of the same name. The bytes are the same:

| `Yex` | `Yex.LocalDoc` |
|---|---|
| `Yex.merge_updates(updates)`, `Yex.diff_update(update, sv)` | `LocalDoc.Update.merge(updates)`, `LocalDoc.Update.diff(update, sv)` |
| `Yex.encode_state_vector_from_update(update)`, `Yex.parse_update_meta(update)` | `LocalDoc.Update.state_vector(update)`, `LocalDoc.Update.meta(update)` |
| `Yex.convert_update_format_v1_to_v2(update)`, `..._v2_to_v1` | `LocalDoc.Update.to_v2(update)`, `LocalDoc.Update.to_v1(update)` |
| `Yex.update_debug_v1(update)`, `..._v2` | `LocalDoc.Update.debug(update)`, `debug(update, :v2)`; the text looks different |
| `Yex.decode_state_vector(sv)` | `LocalDoc.Update.decode_state_vector(sv)` |
| `{:ok, bytes} = Yex.StickyIndex.encode(sticky)`, `decode(doc, bytes)` | `bytes = LocalDoc.StickyIndex.encode(sticky)`, `LocalDoc.StickyIndex.decode(bytes)` |
| `Yex.StickyIndex.to_json(sticky)`, `from_json(json, doc)` | `LocalDoc.StickyIndex.to_json(sticky)`, `LocalDoc.StickyIndex.from_json(json)` |
| `{:ok, bytes} = Yex.Snapshot.encode_v1(snapshot)`, `decode_v1(bytes)` | `bytes = LocalDoc.Snapshot.encode(snapshot)`, `LocalDoc.Snapshot.decode(bytes)` |

Load what is stored, and go on from there:

    iex> alias Yex.LocalDoc
    iex> old = Yex.Doc.new()
    iex> Yex.Text.insert(Yex.Doc.get_text(old, "text"), 0, "stored")
    iex> {:ok, update} = Yex.encode_state_as_update(old)
    iex> {:ok, doc} = LocalDoc.apply_update(LocalDoc.new(), update)
    iex> LocalDoc.Text.to_string(doc, LocalDoc.text("text"))
    "stored"

## Shared types

`Yex.Text.insert(text, 0, "a")` becomes `LocalDoc.Text.insert(doc, text, 0, "a")`, and so on
for `Array`, `Map`, `XmlFragment`, `XmlElement` and `XmlText`. New nested types are given as
the same prelims (`Yex.TextPrelim`, `Yex.MapPrelim`, ...). These have another name or form:

| `Yex` | `Yex.LocalDoc` |
|---|---|
| `Yex.Array.delete_range(a, i, n)`, `delete(a, i)` | `LocalDoc.Array.delete(doc, a, i, n)` |
| `Yex.Array.unshift(a, value)` | `LocalDoc.Array.insert(doc, a, 0, value)` |
| `Yex.Array.slice(a, i, n)`, `member?(a, value)` | `Enum.slice/3`, `Enum.member?/2` on `LocalDoc.Array.to_list(doc, a)` |
| `Yex.Text.quote(t, i, n)`, `Yex.Array.quote(a, i, n)` | `LocalDoc.Text.quote_range(doc, t, i, n)`, `LocalDoc.Array.quote_range(doc, a, i, n)` |
| `Yex.Map.to_json(m)`, `Yex.Array.to_json(a)` | `LocalDoc.to_json(doc, m)` |
| `Yex.Map.as_prelim(m)` and that of the other types | `LocalDoc.as_prelim(doc, m)` for all of them |
| `Yex.XmlElement.get_attribute(e, k)`, `insert_attribute(e, k, v)` | `LocalDoc.XmlElement.attribute(doc, e, k)`, `set_attribute(doc, e, k, v)` |
| `Yex.XmlElement.get_tag(e)` | `LocalDoc.XmlElement.tag(doc, e)` |
| `Yex.XmlFragment.tree_walker(f)`, `query_selector_all(f, "p")` | `LocalDoc.XmlFragment.descendants(doc, f)`, `elements(doc, f, "p")` |

## Sub documents

A `Yex.Doc` inside another one is a live document. A `Yex.LocalDoc` holds a reference
instead, a `Yex.LocalDoc.Subdoc` with the guid and options, and the content is another
`Yex.LocalDoc` that you hold and sync by its guid. What is stored in the parent is the same.

    iex> alias Yex.LocalDoc
    iex> pages = LocalDoc.array("pages")
    iex> page = LocalDoc.new()
    iex> subdoc = %LocalDoc.Subdoc{guid: LocalDoc.guid(page), auto_load: true}
    iex> parent = LocalDoc.Array.push(LocalDoc.new(), pages, subdoc)
    iex> [found] = LocalDoc.subdocs(parent)
    iex> found == subdoc
    true

| `Yex.Doc` | `Yex.LocalDoc` |
|---|---|
| inserting a `Yex.Doc` | inserting a `Yex.LocalDoc.Subdoc` with its guid |
| `Yex.Doc.load(subdoc)` | `LocalDoc.new(guid: subdoc.guid)`, and start syncing it |
| `Yex.Doc.destroy(subdoc)` | stop syncing it, and drop it |
| `Yex.Doc.monitor_subdocs(doc)` | `LocalDoc.changes(old, new, type)`, or compare `LocalDoc.subdocs/1` of both |

## Observing changes

Instead of `observe`, `observe_deep` and `Yex.Doc.monitor_update`, compare two states. The
events are the same structs, without an origin:

    iex> alias Yex.LocalDoc
    iex> text = LocalDoc.text("text")
    iex> old = LocalDoc.Text.insert(LocalDoc.new(), text, 0, "Hello")
    iex> new = LocalDoc.Text.insert(old, text, 5, "!")
    iex> LocalDoc.changes(old, new, text).delta
    [%{retain: 5}, %{insert: "!"}]
    iex> {:ok, peer} = LocalDoc.apply_update(old, LocalDoc.diff(old, new))
    iex> LocalDoc.Text.to_string(peer, text)
    "Hello!"

## Undo

`Yex.UndoManager` watches a document. `Yex.LocalDoc.UndoHistory` is given the edits to undo
later, so there are no tracked origins: record only your own.

    iex> alias Yex.LocalDoc
    iex> alias Yex.LocalDoc.UndoHistory
    iex> text = LocalDoc.text("text")
    iex> old = LocalDoc.Text.insert(LocalDoc.new(), text, 0, "Hello")
    iex> new = LocalDoc.Text.insert(old, text, 5, "!")
    iex> history = UndoHistory.record(UndoHistory.new(scope: [text]), old, new)
    iex> {:ok, doc, _history} = UndoHistory.undo(history, new)
    iex> LocalDoc.Text.to_string(doc, text)
    "Hello"

## Awareness

The functions of `Yex.LocalAwareness` have the names of those of `Yex.Awareness`, and return
the new awareness. `apply_update/2` and `remove_states/2` also return what changed, in place
of `monitor_change` and `monitor_update`.

## Servers

`use Yex.LocalDocServer` in place of `use Yex.DocServer`. It answers the same messages, so
clients notice nothing. The callbacks change:

| `Yex.DocServer` | `Yex.LocalDocServer` |
|---|---|
| `handle_update_v1(doc, update, origin, state)` | `handle_update_v1(update, origin, state)`, the document is `state.doc` |
| `handle_awareness_update(awareness, changes, origin, state)` | `handle_awareness_update(changes, origin, state)`, the awareness is `state.awareness` |
| `handle_awareness_change(awareness, changes, origin, state)` | `handle_awareness_change(changes, origin, state)` |
| editing `state.doc` in a callback | `update_doc(state, fun, origin)`, which returns the new state |
| observing a shared type in `init/2` | `handle_doc_change(old, origin, state)` with `LocalDoc.changes(old, state.doc, type)` |

`accept_update/4` is new: it can refuse a client's update before it is applied. So is the start
option `:max_update_steps`, which drops updates made to take very long. `1_000_000` is a good
value when anyone can connect.

### SharedDoc

`Yex.LocalSharedDoc` takes the place of `Yex.Sync.SharedDoc`. The start options, `observe/1`,
`unobserve/1`, `start_sync/2`, `send_yjs_message/2` and the `{:yjs, message, server}` messages
are the same, so channels only need the new module name. The document is a value inside the
process, which changes this:

| `Yex.Sync.SharedDoc` | `Yex.LocalSharedDoc` |
|---|---|
| `get_doc(server)`, then reading it | `read(server, fn doc -> ... end)`, which copies only the result; `get_doc(server)` copies the whole document |
| `get_doc(server)`, then editing it | `update_doc(server, fn doc -> ... end)` |
| `update_doc(server, fun)` keeps what `fun` changed before it failed | changes nothing when `fun` fails; `fun` returns the new document |

A persistence module has to be adapted. Its behaviour is `Yex.LocalSharedDoc.Persistence`,
and `bind/3` returns the loaded document together with the state for the other callbacks:

    # Yex.Sync.SharedDoc
    def bind(state, doc_name, doc) do
      Yex.apply_update(doc, load(doc_name))
      state
    end

    # Yex.LocalSharedDoc
    def bind(state, doc_name, doc) do
      {:ok, doc} = LocalDoc.apply_update(doc, load(doc_name))
      {doc, state}
    end

`update_v1/4` and `unbind/3` keep their arguments, with a `Yex.LocalDoc` as the document.
`update_v1/4` is no longer called for what `bind/3` loads.

### Protocol messages

To handle protocol messages yourself, `Yex.LocalSync.encode/2` and `decode/2` take the place
of `Yex.Sync.message_encode/1` and `message_decode/1`, with the same terms.

## What is slower

`Yex.LocalDoc` covers what `Yex.Doc` does. Some operations are slower than on yrs, most of
all encoding a large document as a whole, loading one, and reading a long text as a string.
