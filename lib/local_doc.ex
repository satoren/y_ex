defmodule Yex.LocalDoc do
  @moduledoc """
  ### ⚠️ Experimental (pure Elixir backend only)

  A document held as a plain value instead of a process. Every function takes a
  `%Yex.LocalDoc{}` and the writing ones return a new one, so there is no message
  passing and no locking: the caller owns the document, like any other term.
  This suits a process that already serializes access to a document, such as a
  GenServer per document in a sync server.

  `Yex.Doc` is a process around a `Yex.LocalDoc`: both share one implementation and
  their updates interoperate.

  ## Shared types

  Each kind of shared type has its own struct and module: `Yex.LocalDoc.Text`,
  `Yex.LocalDoc.Array`, `Yex.LocalDoc.Map`, `Yex.LocalDoc.XmlFragment`,
  `Yex.LocalDoc.XmlElement`, `Yex.LocalDoc.XmlText` and `Yex.LocalDoc.WeakLink`.
  A module's functions take only its own struct. `text/1`, `array/1`, `map/1` and
  `xml_fragment/1` name the root types:

      iex> alias Yex.LocalDoc
      iex> users = LocalDoc.map("users")
      iex> doc = LocalDoc.new() |> LocalDoc.Map.set(users, "alice", 20)
      iex> LocalDoc.Map.fetch(doc, users, "alice")
      {:ok, 20.0}

  The struct only names the type and holds no data, so it stays valid as the document
  changes, can be a module attribute, and means the same type in every replica.

  Reading a nested shared type returns its struct; `to_json/2` reads the content:

      iex> alias Yex.LocalDoc
      iex> todo = LocalDoc.map("todo")
      iex> doc = LocalDoc.Map.set(LocalDoc.new(), todo, "title", Yex.TextPrelim.from("mil"))
      iex> {:ok, %LocalDoc.Text{} = title} = LocalDoc.Map.fetch(doc, todo, "title")
      iex> doc = LocalDoc.Text.insert(doc, title, 3, "k")
      iex> LocalDoc.to_json(doc, todo)
      %{"title" => "milk"}

  Using a deleted type raises `Yex.DeletedSharedTypeError`; using a root as another kind
  than the document has it raises `ArgumentError`.

  ## Return values

  Writes return the new document, or `{doc, value}` when there is something to return.
  Reads return the value alone. Writes outside `transaction/3` commit one by one.

  ## Changes

  Nothing is sent anywhere, and nothing is recorded: a document is a value, so the one
  before an edit is still there to compare with. `changes/3` and `changes_deep/3` give
  the events of what changed between two states (those of `Yex.SharedType.observe/2` and
  `observe_deep/2`), and `diff/2` the update.

  ## Sub documents

  A sub document inside a LocalDoc is only its guid (`Yex.LocalDoc.Subdoc`): loading,
  destroying and inserting sub documents need `Yex.Doc`.
  """

  alias Yex.LocalDoc.{Array, Map, Subdoc, Text, WeakLink, XmlElement, XmlFragment, XmlText}
  alias Yex.Pure.{Decode, JsonPath, Ops, Ref, Snapshot, Store, Txn, Types, Undo, Update}
  alias Yex.Pure.{UpdateV2, Weak}

  # `handle` is the Yex.Doc on whose behalf a document process runs a function: nested types
  # are then returned as its handles (%Yex.Map{} ...) instead of `Yex.LocalDoc.*` ones.
  defstruct [:store, :handle]

  @type t :: %__MODULE__{store: Store.t(), handle: Yex.Doc.t() | nil}

  @type shared_type ::
          Text.t()
          | Array.t()
          | Map.t()
          | XmlFragment.t()
          | XmlElement.t()
          | XmlText.t()
          | WeakLink.t()

  @typedoc "A node of an XML tree. (A yjs peer can put any other shared type there too.)"
  @type xml_node :: XmlElement.t() | XmlText.t() | XmlFragment.t() | shared_type()
  @type xml_prelim ::
          Yex.XmlElementPrelim.t() | Yex.XmlTextPrelim.t() | Yex.XmlFragmentPrelim.t()

  @typedoc """
  What reading an entry gives: a nested shared type as its struct, a sub document, or a
  plain value. Integers are read as floats, as in JavaScript.
  """
  @type value ::
          shared_type()
          | Subdoc.t()
          | nil
          | boolean()
          | :undefined
          | number()
          | String.t()
          | Yex.Buffer.t()
          | [value()]
          | %{String.t() => value()}

  @shared_types [Text, Array, Map, XmlFragment, XmlElement, XmlText, WeakLink]

  @doc "Whether the term is one of the shared type structs of `Yex.LocalDoc`."
  defguard is_shared_type(term) when is_struct(term) and term.__struct__ in @shared_types

  @type version :: :v1 | :v2

  @max_client_id 9_007_199_254_740_991

  @doc """
  Creates an empty document. Options: `:client_id`, `:guid`, `:offset_kind`
  (`:bytes` | `:utf16`), `:skip_gc`, `:collection_id`, `:auto_load`, `:should_load`.
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    client_id = Keyword.get_lazy(opts, :client_id, fn -> :rand.uniform(4_294_967_295) end)

    unless is_integer(client_id) and client_id >= 0 and client_id <= @max_client_id,
      do: raise(ArgumentError, "client id must be in 0..#{@max_client_id}")

    check_options!(opts)

    %__MODULE__{
      store: %Store{
        client_id: client_id,
        guid: Keyword.get_lazy(opts, :guid, &uuid/0),
        collection_id: Keyword.get(opts, :collection_id),
        offset_kind: Keyword.get(opts, :offset_kind, :bytes),
        skip_gc: Keyword.get(opts, :skip_gc, false),
        auto_load: Keyword.get(opts, :auto_load, false),
        should_load: Keyword.get(opts, :should_load, true)
      }
    }
  end

  defp check_options!(opts) do
    for {name, value} <- opts, not valid_option?(name, value) do
      raise ArgumentError,
            "invalid value for the document option #{inspect(name)}: #{inspect(value)}"
    end
  end

  defp valid_option?(name, value) when name in [:skip_gc, :auto_load, :should_load],
    do: is_boolean(value)

  defp valid_option?(:offset_kind, value), do: value in [:bytes, :utf16]
  defp valid_option?(:collection_id, nil), do: true

  defp valid_option?(name, value) when name in [:guid, :collection_id],
    do: is_binary(value) and String.valid?(value)

  defp valid_option?(_name, _value), do: true

  # a guid only has to be unique, not secret: :rand is several times cheaper than :crypto
  defp uuid do
    <<a::32, b::16, _::4, c::12, _::2, d::14, e::48>> = :rand.bytes(16)
    hex = Base.encode16(<<a::32, b::16, 4::4, c::12, 2::2, d::14, e::48>>, case: :lower)
    <<a::binary-8, b::binary-4, c::binary-4, d::binary-4, e::binary-12>> = hex
    <<a::binary, ?-, b::binary, ?-, c::binary, ?-, d::binary, ?-, e::binary>>
  end

  @spec client_id(t()) :: non_neg_integer()
  def client_id(%__MODULE__{store: s}), do: s.client_id

  @spec guid(t()) :: String.t()
  def guid(%__MODULE__{store: s}), do: s.guid

  @doc "The root types as `[{name, kind}]`; the kind is `:untyped` until a root is used as one."
  @spec roots(t()) :: [{String.t(), atom()}]
  def roots(%__MODULE__{store: s}) do
    for {{:root, name}, b} <- s.branches,
        do: {name, if(b.kind == :undefined, do: :untyped, else: b.kind)}
  end

  @doc "The sub documents in the document."
  @spec subdocs(t()) :: [Subdoc.t()]
  def subdocs(%__MODULE__{store: s, handle: h}) do
    for {_, e} <- Yex.Pure.Subdocs.active(s), do: Yex.Pure.Subdocs.wrapper(e, h && h.worker_pid)
  end

  @doc false
  # A cheap measure of the document's size: the units ever inserted.
  def clock_sum(%__MODULE__{store: s}), do: Enum.reduce(s.sv, 0, fn {_, k}, acc -> acc + k end)

  # ------------------------------------------------------------------ transactions

  @doc """
  Runs `fun` with the document inside one transaction and commits once at the end.
  `fun` takes the document and returns the new one.

  A transaction is not needed to undo a failed edit (the document before it is still
  there), to get one update or set of events for several edits (`diff/2` and
  `changes/3` cover any number of them), or to undo them together (`record/3` of
  `Yex.LocalDoc.UndoHistory` takes the states before and after). It is for many edits
  in a row: the cleanup after edits (garbage collection, merging structs) runs once at
  the end instead of after each one.

      iex> alias Yex.LocalDoc
      iex> text = LocalDoc.text("text")
      iex> doc = LocalDoc.transaction(LocalDoc.new(), :me, fn d ->
      ...>   d |> LocalDoc.Text.insert(text, 0, "hello") |> LocalDoc.Text.insert(text, 5, "!")
      ...> end)
      iex> LocalDoc.Text.to_string(doc, text)
      "hello!"
  """
  @spec transaction(t(), term(), (t() -> t())) :: t()
  def transaction(%__MODULE__{store: %{txn: nil}} = doc, origin \\ nil, fun),
    do: doc |> run(origin, fun) |> commit_transaction()

  @doc false
  # `transaction/3` also returning the update of just what it changed (nil when nothing
  # did), without encoding a diff against the state before: what Yex.LocalDocServer
  # broadcasts after each message. Updates applied inside `fun` are part of it.
  @spec transaction_with_update(t(), term(), (t() -> t())) :: {t(), binary() | nil}
  def transaction_with_update(%__MODULE__{store: %{txn: nil}} = doc, origin \\ nil, fun) do
    %{store: s} = run(doc, origin, fun)
    {s, update} = Txn.commit_with_update(s)
    {%{doc | store: s}, update}
  end

  defp run(doc, origin, fun) do
    %__MODULE__{} = doc |> begin_transaction(origin) |> fun.()
  end

  @doc false
  # For a transaction that spans calls (Yex.Doc); `ref` tells whose it is.
  def begin_transaction(%__MODULE__{store: s} = doc, origin, ref \\ nil),
    do: %{doc | store: Txn.begin(s, origin, ref || make_ref())}

  @doc false
  def commit_transaction(%__MODULE__{store: s} = doc), do: %{doc | store: Txn.commit(s)}

  @doc false
  def check_no_transaction!(%__MODULE__{store: %{txn: nil}}), do: :ok

  def check_no_transaction!(_doc) do
    raise Yex.TransactionAcqError,
          "Failed to acquire transaction: another transaction is in progress"
  end

  # ------------------------------------------------------------------ shared types

  @doc "The root text `name`."
  @spec text(String.t()) :: Text.t()
  def text(name) when is_binary(name), do: %Text{id: {:root, Types.name!(name)}}

  @doc "The root array `name`."
  @spec array(String.t()) :: Array.t()
  def array(name) when is_binary(name), do: %Array{id: {:root, Types.name!(name)}}

  @doc "The root map `name`."
  @spec map(String.t()) :: Map.t()
  def map(name) when is_binary(name), do: %Map{id: {:root, Types.name!(name)}}

  @doc "The root XML fragment `name`."
  @spec xml_fragment(String.t()) :: XmlFragment.t()
  def xml_fragment(name) when is_binary(name), do: %XmlFragment{id: {:root, Types.name!(name)}}

  @doc """
  Finds the shared type a `t:Yex.SharedType.branch_id/0` names (the `id` of a shared type
  struct, the same in every replica), see `Yex.SharedType.resolve/2`.
  """
  @spec resolve(t(), Yex.SharedType.branch_id()) ::
          {:ok, shared_type()} | {:error, :not_found | :deleted | :untyped | :unsupported}
  def resolve(%__MODULE__{} = doc, branch_id), do: Ops.resolve(doc, branch_id)

  @doc "Whether the shared type still exists. Root types always do."
  @spec alive?(t(), shared_type()) :: boolean()
  def alive?(%__MODULE__{} = doc, type) when is_shared_type(type), do: Ops.alive?(doc, type)

  @doc "The content of the shared type, and of everything nested in it, as a JSON value."
  @spec to_json(t(), shared_type()) :: term()
  def to_json(%__MODULE__{} = doc, type) when is_shared_type(type), do: Ops.to_json(doc, type)

  @doc "Evaluates a JSONPath query, see `Yex.Doc.json_path/2`."
  @spec json_path(t(), String.t()) :: {:ok, [term()]} | {:error, term()}
  def json_path(%__MODULE__{store: s, handle: h}, path) do
    case JsonPath.parse(path) do
      {:ok, tokens} when h != nil -> {:ok, JsonPath.eval(s, h, tokens)}
      {:ok, tokens} -> {:ok, s |> JsonPath.eval(%Yex.Doc{}, tokens) |> Enum.map(&own(s, &1))}
      {:error, msg} -> {:error, {:invalid_json_path, msg}}
    end
  end

  # JsonPath tells types apart by the Yex.Doc handles
  defp own(s, %{doc: %Yex.Doc{}, reference: ref}), do: Types.out_type(s, nil, Ref.decode(ref))
  defp own(_s, value), do: value

  # ------------------------------------------------------------------ sync

  @doc "The state vector: what the document holds, for `encode_state_as_update/3` elsewhere."
  @spec encode_state_vector(t(), version()) :: binary()
  def encode_state_vector(doc, version \\ :v1)

  def encode_state_vector(%__MODULE__{store: s}, :v1), do: Update.encode_sv(s.sv)

  def encode_state_vector(%__MODULE__{store: s}, :v2),
    do: UpdateV2.encode_sv_framed(s.sv)

  @doc "Encodes everything the holder of `state_vector` lacks (all of it when nil)."
  @spec encode_state_as_update(t(), binary() | nil, version()) ::
          {:ok, binary()} | {:error, term()}
  def encode_state_as_update(%__MODULE__{store: s}, state_vector \\ nil, version \\ :v1) do
    with {:ok, remote} <- decode_sv(state_vector, version) do
      case version do
        :v1 -> {:ok, Update.encode_state_as_update(s, remote)}
        :v2 -> {:ok, UpdateV2.encode_state_as_update(s, remote)}
      end
    end
  end

  @doc """
  Like `encode_state_as_update/3`, returning the update or raising `ArgumentError` for
  a malformed state vector. Without one it cannot fail.
  """
  @spec encode_state_as_update!(t(), binary() | nil, version()) :: binary()
  def encode_state_as_update!(%__MODULE__{} = doc, state_vector \\ nil, version \\ :v1) do
    case encode_state_as_update(doc, state_vector, version) do
      {:ok, update} -> update
      {:error, reason} -> raise ArgumentError, "malformed state vector: #{inspect(reason)}"
    end
  end

  defp decode_sv(nil, _), do: {:ok, %{}}
  defp decode_sv(bin, :v1), do: Decode.guard(bin, fn -> {:ok, elem(Update.decode_sv(bin), 0)} end)
  defp decode_sv(bin, :v2), do: Decode.guard(bin, fn -> {:ok, UpdateV2.decode_sv_framed(bin)} end)

  @doc false
  # Encodes the delete set once for the updates that follow, see `Yex.Pure.Update.ds_bin/2`.
  def cache_delete_set(%__MODULE__{store: s} = doc, version),
    do: %{doc | store: elem(Update.ds_bin(s, version == :v2), 1)}

  @doc "Applies an update. The document is unchanged when this returns an error."
  @spec apply_update(t(), binary(), version()) :: {:ok, t()} | {:error, term()}
  def apply_update(%__MODULE__{store: s} = doc, update, version \\ :v1) do
    case Update.load_into_empty(s, update, version) do
      {:ok, s} -> {:ok, %{doc | store: s}}
      :fallback -> integrate_update(doc, update, version)
    end
  end

  defp integrate_update(%__MODULE__{} = doc, update, version) do
    Decode.guard(update, fn ->
      {:ok,
       Ops.write(doc, fn s ->
         s = %{s | txn: %{s.txn | local: false}}

         # a v1 sync message usually goes in as it is read
         case if(version == :v2, do: :fallback, else: Update.apply_direct(s, update)) do
           {:ok, s} ->
             s

           :fallback ->
             {{structs, ds, _rest}, s} = decode_new(s, update, version)
             Update.apply(s, structs, ds)
         end
       end)}
    end)
  end

  # a delete set equal to our own is skipped
  defp decode_new(s, update, version) do
    {known, s} = if byte_size(update) < 64, do: {"", s}, else: Update.ds_bin(s, version == :v2)
    decode = if version == :v2, do: &UpdateV2.decode/2, else: &Update.decode/2
    {Weak.check_update!(decode.(update, known)), s}
  end

  @doc "The received structs still waiting for others they depend on, as a v1 update, or nil."
  @spec pending_update(t()) :: binary() | nil
  def pending_update(%__MODULE__{store: s}),
    do: s.pending && Update.encode_decoded(s.pending, %{})

  @doc "The received deletions still waiting for their structs, as a v1 update, or nil."
  @spec pending_delete_set(t()) :: binary() | nil
  def pending_delete_set(%__MODULE__{store: s}),
    do: s.pending_ds && Update.encode_decoded(%{}, s.pending_ds)

  @doc "Drops everything pending and returns it as one v1 update (nil when nothing was)."
  @spec prune_pending(t()) :: {t(), binary() | nil}
  def prune_pending(%__MODULE__{store: %{pending: nil, pending_ds: nil}} = doc), do: {doc, nil}

  def prune_pending(%__MODULE__{store: s} = doc) do
    update = Update.encode_decoded(s.pending || %{}, s.pending_ds || %{})
    {%{doc | store: %{s | pending: nil, pending_ds: nil}}, update}
  end

  @doc "Drops the content of deleted items, also in a `:skip_gc` document."
  @spec force_gc(t()) :: t()
  def force_gc(doc) do
    Ops.write(doc, fn s ->
      # keep it simple: skip clients touched by the current transaction
      Store.gc_ds(s, Elixir.Map.drop(Store.ds_from_store(s), Elixir.Map.keys(s.txn.ds)))
    end)
  end

  # ------------------------------------------------------------------ snapshots

  @doc "The current state. Reading the document through it later needs `skip_gc: true`."
  @spec snapshot(t()) :: Yex.Snapshot.t()
  def snapshot(%__MODULE__{store: s, handle: h}),
    do: Yex.Snapshot.new(h, s |> Snapshot.take() |> Snapshot.encode())

  @doc "Encodes the document as it was at `snapshot`."
  @spec encode_state_from_snapshot(t(), Yex.Snapshot.t(), version()) ::
          {:ok, binary()} | {:error, term()}
  def encode_state_from_snapshot(%__MODULE__{store: s}, at, version \\ :v1) do
    snapshot = at |> Yex.Snapshot.reference() |> Snapshot.from_ref()

    cond do
      not s.skip_gc ->
        Decode.error("Cannot execute this operation when document garbage collection is set")

      version == :v1 ->
        {:ok, Snapshot.encode_state_v1(s, snapshot)}

      true ->
        {:ok, UpdateV2.from_v1(Snapshot.encode_state_v1(s, snapshot))}
    end
  end

  # ------------------------------------------------------------------ sticky index

  @doc "A position in a sequence that moves with its surroundings, see `Yex.StickyIndex`."
  @spec sticky_index(
          t(),
          Text.t() | Array.t() | XmlText.t() | XmlFragment.t() | XmlElement.t(),
          integer(),
          :before | :after
        ) :: Yex.StickyIndex.t()
  def sticky_index(%__MODULE__{} = doc, %mod{} = type, index, assoc)
      when mod in [Text, Array, XmlText, XmlFragment, XmlElement] and is_integer(index) and
             assoc in [:before, :after],
      do: Ops.sticky_index(doc, type, index, assoc)

  @doc "Where a sticky index is now: `{:ok, %{index: index, assoc: assoc}}` or `:error`."
  @spec sticky_index_offset(t(), Yex.StickyIndex.t()) :: {:ok, map()} | :error
  def sticky_index_offset(%__MODULE__{} = doc, %Yex.StickyIndex{} = sticky),
    do: Ops.sticky_index_offset(doc, sticky)

  # ------------------------------------------------------------------ changes

  @doc """
  The update that turns `old` into `new` (v1): what changed since `old`, nil when nothing
  did. `new` must have been made from `old`, by any number of edits and updates.

      iex> alias Yex.LocalDoc
      iex> text = LocalDoc.text("t")
      iex> old = LocalDoc.Text.insert(LocalDoc.new(), text, 0, "hello")
      iex> new = LocalDoc.Text.insert(old, text, 5, "!")
      iex> full = LocalDoc.encode_state_as_update!(old)
      iex> {:ok, peer} = LocalDoc.apply_update(LocalDoc.new(), full)
      iex> {:ok, peer} = LocalDoc.apply_update(peer, LocalDoc.diff(old, new))
      iex> LocalDoc.Text.to_string(peer, text)
      "hello!"
      iex> LocalDoc.diff(new, new)
      nil
  """
  @spec diff(t(), t()) :: binary() | nil
  def diff(%__MODULE__{store: old}, %__MODULE__{store: new}),
    do: Yex.Pure.Changes.update(old, new)

  @doc """
  The event of what changed in `type` itself between `old` and `new`, as one transaction
  from `old` to `new` would have reported it (`Yex.TextEvent`, `Yex.ArrayEvent`,
  `Yex.MapEvent` ...), nil when nothing in it did. `new` must have been made from `old`.

      iex> alias Yex.LocalDoc
      iex> list = LocalDoc.array("a")
      iex> old = LocalDoc.Array.push(LocalDoc.new(), list, "a")
      iex> new = old |> LocalDoc.Array.push(list, "b") |> LocalDoc.Array.delete(list, 0, 1)
      iex> %Yex.ArrayEvent{change: change} = LocalDoc.changes(old, new, list)
      iex> change
      [%{delete: 1}, %{insert: ["b"]}]
  """
  @spec changes(t(), t(), shared_type()) :: struct() | nil
  def changes(%__MODULE__{} = old, %__MODULE__{} = new, type) when is_shared_type(type),
    do: old |> type_events(new, type) |> elem(0)

  @doc """
  Like `changes/3` for `type` and everything nested in it: the events of each type that
  changed, shallowest first, nil when none did.
  """
  @spec changes_deep(t(), t(), shared_type()) :: [struct()] | nil
  def changes_deep(%__MODULE__{} = old, %__MODULE__{} = new, type) when is_shared_type(type),
    do: old |> type_events(new, type) |> elem(1)

  defp type_events(%__MODULE__{store: old}, %__MODULE__{store: new}, type) do
    check_no_transaction!(%__MODULE__{store: new})

    case Yex.Pure.Changes.view(old, new) do
      nil ->
        {nil, nil}

      s ->
        # a root first made by a remote update has no kind until it is opened as one
        {s, bid} = Ops.open(s, type)
        Yex.Pure.Events.type_events(s, nil, bid)
    end
  end

  @doc """
  Undoes in `current` what changed from `old` to `new`, keeping whatever else changed
  since: the content added in between is deleted and the content deleted comes back, as
  `Yex.LocalDoc.UndoHistory.undo/3` does for an item. `current` is `new` or a later state of it, `old` an
  earlier state of `new`. Returns `{doc, true}`, or `{current, false}` when there was
  nothing left to undo.

      iex> alias Yex.LocalDoc
      iex> text = LocalDoc.text("text")
      iex> old = LocalDoc.Text.insert(LocalDoc.new(), text, 0, "hello")
      iex> new = LocalDoc.Text.delete(old, text, 1, 3)
      iex> current = LocalDoc.Text.insert(new, text, 2, " world")
      iex> {doc, true} = LocalDoc.revert(current, old, new)
      iex> LocalDoc.Text.to_string(doc, text)
      "hello world"
  """
  @spec revert(t(), t(), t(), term()) :: {t(), boolean()}
  def revert(%__MODULE__{} = current, %__MODULE__{} = old, %__MODULE__{} = new, origin \\ nil) do
    check_no_transaction!(current)
    {performed, s} = Yex.Pure.Revert.revert(current.store, old.store, new.store, origin)
    {%{current | store: s}, performed}
  end

  @doc false
  # `sub` holds the kind and metadata, plus what the holder needs to deliver its events
  def subscribe(%__MODULE__{store: s} = doc, sub) do
    id = s.next_sub
    {%{doc | store: %{s | subs: Elixir.Map.put(s.subs, id, sub), next_sub: id + 1}}, id}
  end

  # ------------------------------------------------------------------ undo
  #
  # The undo manager kept in the document, for Yex.UndoManager (through Yex.Nif). A
  # LocalDoc's own undo is Yex.LocalDoc.UndoHistory, a value outside the document.

  @doc false
  @spec undo_manager(t(), shared_type(), Yex.UndoManager.Options.t()) ::
          {t(), Yex.UndoManager.t()}
  def undo_manager(%__MODULE__{} = doc, scope, opts \\ %Yex.UndoManager.Options{})
      when is_shared_type(scope),
      do: Ops.undo_manager(doc, scope, opts)

  @doc false
  @spec undo(t(), Yex.UndoManager.t()) :: {t(), boolean()}
  def undo(doc, um), do: pop(doc, um, true)

  @doc false
  @spec redo(t(), Yex.UndoManager.t()) :: {t(), boolean()}
  def redo(doc, um), do: pop(doc, um, false)

  defp pop(%__MODULE__{store: s} = doc, um, undoing) do
    check_no_transaction!(doc)
    {changed, s} = Undo.pop(s, um, undoing)
    {%{doc | store: s}, changed}
  end

  @doc false
  @spec undo_stack_sizes(t(), Yex.UndoManager.t()) ::
          %{undo: non_neg_integer(), redo: non_neg_integer()}
  def undo_stack_sizes(%__MODULE__{store: s}, um) do
    um = Undo.get(s, Undo.key(um))
    %{undo: length(um.undo), redo: length(um.redo)}
  end

  @doc false
  @spec undo_stop_capturing(t(), Yex.UndoManager.t()) :: t()
  def undo_stop_capturing(doc, um), do: undo_state(doc, &Undo.stop_capturing(&1, Undo.key(um)))

  @doc false
  @spec undo_clear(t(), Yex.UndoManager.t()) :: t()
  def undo_clear(doc, um) do
    check_no_transaction!(doc)
    undo_state(doc, &Undo.clear(&1, Undo.key(um)))
  end

  @doc false
  @spec undo_expand_scope(t(), Yex.UndoManager.t(), shared_type()) :: t()
  def undo_expand_scope(%__MODULE__{} = doc, um, scope) when is_shared_type(scope),
    do: Ops.undo_expand_scope(doc, um, scope)

  @doc false
  @spec undo_include_origin(t(), Yex.UndoManager.t(), term()) :: t()
  def undo_include_origin(doc, um, origin),
    do: undo_state(doc, &Undo.include_origin(&1, Undo.key(um), origin))

  @doc false
  @spec undo_exclude_origin(t(), Yex.UndoManager.t(), term()) :: t()
  def undo_exclude_origin(doc, um, origin),
    do: undo_state(doc, &Undo.exclude_origin(&1, Undo.key(um), origin))

  @doc false
  @spec undo_get_meta(t(), Yex.UndoManager.t(), term()) :: {:ok, term()} | {:error, :not_found}
  def undo_get_meta(%__MODULE__{store: s}, um, item_id) do
    case Undo.find_item(s, Undo.key(um), item_id) do
      nil -> {:error, :not_found}
      item -> {:ok, item.meta}
    end
  end

  @doc false
  @spec undo_put_meta(t(), Yex.UndoManager.t(), term(), term()) ::
          {:ok, t()} | {:error, :not_found}
  def undo_put_meta(%__MODULE__{store: s} = doc, um, item_id, meta) do
    case Undo.find_item(s, Undo.key(um), item_id) do
      nil -> {:error, :not_found}
      _ -> {:ok, undo_state(doc, &Undo.put_meta(&1, Undo.key(um), item_id, meta))}
    end
  end

  defp undo_state(%__MODULE__{store: s} = doc, fun), do: %{doc | store: fun.(s)}
end
