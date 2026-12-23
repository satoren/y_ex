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

      iex> doc = Yex.LocalDoc.new(client_id: 1)
      iex> doc = Yex.LocalDoc.text_insert(doc, "text", 0, "hello")
      iex> Yex.LocalDoc.text_to_string(doc, "text")
      "hello"
      iex> {:ok, update} = Yex.LocalDoc.encode_state_as_update(doc)
      iex> {:ok, other} = Yex.LocalDoc.apply_update(Yex.LocalDoc.new(), update)
      iex> Yex.LocalDoc.text_to_string(other, "text")
      "hello"

  ## Return values

  Writes return the new document, or `{doc, value}` when there is something to return.
  Reads return the value alone. Writes outside `transaction/3` commit one by one.

  ## Naming shared types

  A shared type is named by its root name (a string) or by its `t:Yex.SharedType.branch_id/0`,
  `{:root, name}` or `{:nested, client, clock}`, which also reaches nested types. Reads
  return nested types as JSON values; `fetch_ref/3` returns the id to work on them:

      iex> doc = Yex.LocalDoc.new() |> Yex.LocalDoc.map_set("todo", "title", Yex.TextPrelim.from("mil"))
      iex> {:ok, title} = Yex.LocalDoc.fetch_ref(doc, "todo", "title")
      iex> doc = Yex.LocalDoc.text_insert(doc, title, 3, "k")
      iex> Yex.LocalDoc.map_get(doc, "todo", "title")
      "milk"

  Using the id of a deleted type raises `Yex.DeletedSharedTypeError`.

  ## Events

  Nothing is sent anywhere. `observe/3`, `observe_deep/3`, `monitor/3` and
  `observe_undo/3` make later transactions record events in the document, and
  `take_events/1` takes them out. Events pile up until then, so take them after each
  write once something is observed:

      iex> {doc, _id} = Yex.LocalDoc.observe(Yex.LocalDoc.new(), "text", :my_tag)
      iex> doc = Yex.LocalDoc.text_insert(doc, "text", 0, "hi")
      iex> {_doc, [{:my_tag, event, _origin}]} = Yex.LocalDoc.take_events(doc)
      iex> event.delta
      [%{insert: "hi"}]

  To get only the update an edit produced, `transaction_with_update/3` needs no observer.

  ## Sub documents

  A sub document inside a LocalDoc is only its guid (`%{"guid" => guid}`): loading,
  destroying and inserting sub documents need `Yex.Doc`.
  """

  alias Yex.Pure.{Decode, JsonPath, Ref, Snapshot, Sticky, Store, Text}
  alias Yex.Pure.{Txn, Types, Undo, Update, UpdateV2, Weak, Xml}

  # `handle` is the Yex.Doc on whose behalf a document process runs a function: nested types
  # are then returned as its handles (%Yex.Map{} ...) instead of JSON values.
  defstruct [:store, :handle]

  @type t :: %__MODULE__{store: Store.t(), handle: Yex.Doc.t() | nil}

  @typedoc "A root name, or the id of a root or nested shared type."
  @type type :: String.t() | Yex.SharedType.branch_id()

  @type version :: :v1 | :v2

  @typedoc "`{tag, event, origin}`: the tag given on subscribing, and the transaction's origin."
  @type event :: {tag :: term(), event :: term(), origin :: term()}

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

  defp uuid do
    <<a::32, b::16, _::4, c::12, _::2, d::14, e::48>> = :crypto.strong_rand_bytes(16)

    <<a::32, b::16, 4::4, c::12, 2::2, d::14, e::48>>
    |> Base.encode16(case: :lower)
    |> String.replace(~r/^(.{8})(.{4})(.{4})(.{4})(.{12})$/, "\\1-\\2-\\3-\\4-\\5")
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

  @doc "The sub documents in the document, as `%{\"guid\" => guid}`."
  @spec subdocs(t()) :: [map()]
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
  """
  @spec transaction(t(), term(), (t() -> t())) :: t()
  def transaction(%__MODULE__{store: %{txn: nil}} = doc, origin \\ nil, fun),
    do: doc |> begin_transaction(origin) |> fun.() |> commit_transaction()

  @doc """
  Like `transaction/3`, also returning the update holding just what the transaction
  changed: `{doc, update}`. The update is nil when nothing changed. This is what a
  sync server broadcasts after an edit, without encoding a diff against the state
  before it. Updates applied inside `fun` are part of the result.

      iex> doc = Yex.LocalDoc.new()
      iex> {doc, update} = Yex.LocalDoc.transaction_with_update(doc, &Yex.LocalDoc.text_insert(&1, "text", 0, "hi"))
      iex> {:ok, peer} = Yex.LocalDoc.apply_update(Yex.LocalDoc.new(), update)
      iex> Yex.LocalDoc.text_to_string(peer, "text")
      "hi"
      iex> {_doc, nil} = Yex.LocalDoc.transaction_with_update(doc, & &1)
  """
  @spec transaction_with_update(t(), term(), (t() -> t())) :: {t(), binary() | nil}
  def transaction_with_update(%__MODULE__{store: %{txn: nil}} = doc, origin \\ nil, fun) do
    doc = doc |> begin_transaction(origin) |> fun.()
    {s, update} = Txn.commit_with_update(doc.store)
    {%{doc | store: s}, update}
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

  # `fun` maps the store; it runs in the open transaction, or in one of its own
  defp write(%__MODULE__{store: %{txn: nil} = s} = doc, fun),
    do: %{doc | store: s |> Txn.begin(nil, make_ref()) |> fun.() |> Txn.commit()}

  defp write(%__MODULE__{store: s} = doc, fun), do: %{doc | store: fun.(s)}

  # `fun` returns {store, value}
  defp write_value(%__MODULE__{store: %{txn: nil} = s} = doc, fun) do
    {s, value} = s |> Txn.begin(nil, make_ref()) |> fun.()
    {%{doc | store: Txn.commit(s)}, value}
  end

  defp write_value(%__MODULE__{store: s} = doc, fun) do
    {s, value} = fun.(s)
    {%{doc | store: s}, value}
  end

  # ------------------------------------------------------------------ shared types

  # The store's id of `type`, which must be alive. A root is created as a `kind` when it
  # does not exist or only arrived through an update (it has no kind then). Besides
  # t:type/0 this takes the handles of Yex.Doc.
  defp open(s, name, kind) when is_binary(name), do: open_root(s, name, kind)
  defp open(s, {:root, name}, kind), do: open_root(s, name, kind)
  defp open(s, {:nested, c, k}, kind), do: open_nested(s, {c, k}, kind)

  defp open(s, %{reference: ref} = handle, _kind) do
    case Ref.decode(ref) do
      {:root, name} -> open_root(s, name, kind_of(handle))
      {:item, id} -> open_nested(s, id, kind_of(handle))
    end
  end

  defp open_root(s, name, kind) do
    case Store.branch(s, {:root, name}) do
      %{kind: k} when k != :undefined -> {s, {:root, name}}
      _ -> Store.get_or_create_root(s, name, kind)
    end
  end

  defp open_nested(s, id, kind) do
    if Types.alive?(s, {:item, id}),
      do: {s, {:item, id}},
      else: raise(Yex.DeletedSharedTypeError, "#{type_name(kind)} has been deleted")
  end

  defp kind_of(%Yex.Text{}), do: :text
  defp kind_of(%Yex.Array{}), do: :array
  defp kind_of(%Yex.Map{}), do: :map
  defp kind_of(%Yex.XmlFragment{}), do: :xml_fragment
  defp kind_of(%Yex.XmlElement{}), do: :xml_element
  defp kind_of(%Yex.XmlText{}), do: :xml_text
  defp kind_of(%Yex.WeakLink{}), do: :weak_link
  defp kind_of(_), do: :undefined

  defp type_name(:text), do: "Text"
  defp type_name(:array), do: "Array"
  defp type_name(:map), do: "Map"
  defp type_name(:xml_fragment), do: "XmlFragment"
  defp type_name(:xml_element), do: "XmlElement"
  defp type_name(:xml_text), do: "XmlText"
  defp type_name(:weak_link), do: "WeakLink"
  defp type_name(:undefined), do: "Shared type"

  # fun.(store, id) -> store
  defp edit(doc, type, kind, fun) do
    write(doc, fn s ->
      {s, bid} = open(s, type, kind)
      fun.(s, bid)
    end)
  end

  # fun.(store, id) -> value
  defp look(%__MODULE__{store: s}, type, kind, fun) do
    {s, bid} = open(s, type, kind)
    fun.(s, bid)
  end

  @doc false
  # The root `name` as a `kind`, whatever it was before.
  def root(%__MODULE__{store: s, handle: h} = doc, name, kind) do
    {s, bid} = Store.get_or_create_root(s, name, kind)
    {%{doc | store: s}, Types.out_type(s, h, bid)}
  end

  @doc """
  The id of the shared type nested at a map key (string) or array / XML index (integer).
  `:error` when there is nothing, or a plain value.
  """
  @spec fetch_ref(t(), type(), String.t() | integer()) ::
          {:ok, Yex.SharedType.branch_id()} | :error
  def fetch_ref(%__MODULE__{handle: h} = doc, type, key) when is_binary(key) do
    look(doc, type, :map, fn s, bid -> ref_of(s, h, Types.map_get_item(s, bid, key)) end)
  end

  def fetch_ref(%__MODULE__{handle: h} = doc, type, index) when is_integer(index) do
    look(doc, type, :array, fn s, bid ->
      case list_get(s, bid, index) do
        nil -> :error
        {it, _} -> ref_of(s, h, it)
      end
    end)
  end

  defp ref_of(s, h, it) do
    if it != nil and Types.nested?(it), do: {:ok, Types.out_ref(s, h, it)}, else: :error
  end

  @doc "Whether the shared type still exists. Root types always do."
  @spec alive?(t(), type()) :: boolean()
  def alive?(_doc, name) when is_binary(name), do: true
  def alive?(_doc, {:root, _}), do: true
  def alive?(%__MODULE__{store: s}, {:nested, c, k}), do: Types.alive?(s, {:item, {c, k}})
  def alive?(%__MODULE__{store: s}, %{reference: ref}), do: Types.alive?(s, Ref.decode(ref))

  @doc "Checks that `branch_id` names a shared type of this document, see `Yex.SharedType.resolve/2`."
  @spec resolve(t(), Yex.SharedType.branch_id()) ::
          {:ok, Yex.SharedType.branch_id()}
          | {:error, :not_found | :deleted | :untyped | :unsupported}
  def resolve(%__MODULE__{store: s, handle: h}, branch_id) do
    bid = Ref.from_branch_id!(branch_id)

    case {Store.branch(s, bid), bid} do
      {nil, {:item, {c, k}}} ->
        # a clock inside a hole counts as unknown, as in yrs' state vector
        if Map.get(Store.public_sv(s), c, 0) > k,
          do: {:error, :deleted},
          else: {:error, :not_found}

      {nil, _} ->
        {:error, :not_found}

      {%{kind: :undefined}, {:root, _}} ->
        {:error, :untyped}

      {%{kind: kind}, _} ->
        cond do
          not Types.alive?(s, bid) -> {:error, :deleted}
          kind == :undefined or kind == :xml_hook -> {:error, :unsupported}
          true -> {:ok, Types.out_type(s, h, bid)}
        end
    end
  end

  @doc "The shared type as a JSON value (nil for a root that no function named a kind for yet)."
  @spec to_json(t(), type()) :: term()
  def to_json(doc, type), do: look(doc, type, :undefined, &Types.to_json/2)

  @doc "Evaluates a JSONPath query, see `Yex.Doc.json_path/2`."
  @spec json_path(t(), String.t()) :: {:ok, [term()]} | {:error, term()}
  def json_path(%__MODULE__{store: s, handle: h}, path) do
    case JsonPath.parse(path) do
      {:ok, tokens} when h != nil -> {:ok, JsonPath.eval(s, h, tokens)}
      {:ok, tokens} -> {:ok, s |> JsonPath.eval(%Yex.Doc{}, tokens) |> Enum.map(&plain(s, &1))}
      {:error, msg} -> {:error, {:invalid_json_path, msg}}
    end
  end

  defp plain(s, %{doc: %Yex.Doc{}, reference: ref}), do: Types.to_json(s, Ref.decode(ref))
  defp plain(_s, value), do: value

  # ------------------------------------------------------------------ sync

  @spec encode_state_vector(t(), version()) :: {:ok, binary()}
  def encode_state_vector(doc, version \\ :v1)

  def encode_state_vector(%__MODULE__{store: s}, :v1),
    do: {:ok, Update.encode_sv(Store.public_sv(s))}

  def encode_state_vector(%__MODULE__{store: s}, :v2),
    do: {:ok, UpdateV2.encode_sv_framed(Store.public_sv(s))}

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

  defp decode_sv(nil, _), do: {:ok, %{}}
  defp decode_sv(bin, :v1), do: Decode.guard(fn -> {:ok, elem(Update.decode_sv(bin), 0)} end)
  defp decode_sv(bin, :v2), do: Decode.guard(fn -> {:ok, UpdateV2.decode_sv_framed(bin)} end)

  @doc "Applies an update. The document is unchanged when this returns an error."
  @spec apply_update(t(), binary(), version()) :: {:ok, t()} | {:error, term()}
  def apply_update(%__MODULE__{} = doc, update, version \\ :v1) do
    decode = if version == :v2, do: &UpdateV2.decode/1, else: &Update.decode/1

    Decode.guard(fn ->
      {structs, ds, _rest} = Weak.check_update!(decode.(update))

      {:ok,
       write(doc, fn s ->
         Update.apply(%{s | txn: %{s.txn | local: false}}, structs, ds)
       end)}
    end)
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
    write(doc, fn s ->
      # keep it simple: skip clients touched by the current transaction
      Store.gc_ds(s, Map.drop(Store.ds_from_store(s), Map.keys(s.txn.ds)))
    end)
  end

  # ------------------------------------------------------------------ snapshots

  @doc "The current state as v1 snapshot bytes. Reading through it needs a `:skip_gc` document."
  @spec snapshot(t()) :: binary()
  def snapshot(%__MODULE__{store: s}), do: s |> Snapshot.take() |> Snapshot.encode()

  @doc "Encodes the document as it was at `snapshot`."
  @spec encode_state_from_snapshot(t(), binary(), version()) :: {:ok, binary()} | {:error, term()}
  def encode_state_from_snapshot(%__MODULE__{store: s}, snapshot, version \\ :v1) do
    snapshot = Snapshot.from_ref(snapshot)

    cond do
      not s.skip_gc ->
        Decode.error("Cannot execute this operation when document garbage collection is set")

      version == :v1 ->
        {:ok, Snapshot.encode_state_v1(s, snapshot)}

      true ->
        {:ok, UpdateV2.from_v1(Snapshot.encode_state_v1(s, snapshot))}
    end
  end

  # ------------------------------------------------------------------ text

  # The text functions also work on XML texts.

  @doc "Inserts at `index`; a negative index counts from the end (-1 appends)."
  @spec text_insert(t(), type(), integer(), String.t()) :: t()
  def text_insert(doc, type, index, content) when is_binary(content) do
    edit(doc, type, :text, fn s, bid ->
      Text.insert(s, bid, insert_index(index, Text.length(s, bid)), content)
    end)
  end

  @doc "Inserts with formatting attributes."
  @spec text_insert(t(), type(), integer(), String.t(), map()) :: t()
  def text_insert(doc, type, index, content, attributes) do
    edit(doc, type, :text, fn s, bid ->
      index = insert_index(index, Text.length(s, bid))
      Text.insert(s, bid, index, content, Text.to_attrs(attributes))
    end)
  end

  @doc "Inserts an embedded value, or a nested shared type given as a prelim."
  @spec text_insert_embed(t(), type(), integer(), term(), map()) :: t()
  def text_insert_embed(doc, type, index, embed, attributes \\ %{}) do
    edit(doc, type, :text, fn s, bid ->
      index = insert_index(index, Text.length(s, bid))
      ops = if index > 0, do: [{:retain, index, %{}}], else: []
      insert = {:insert, Text.embed_input(embed), Text.to_attrs(attributes)}
      Text.apply_ops(s, bid, ops ++ [insert])
    end)
  end

  @spec text_delete(t(), type(), integer(), integer()) :: t()
  def text_delete(doc, type, index, length) do
    edit(doc, type, :text, fn s, bid ->
      case range(index, length, Text.length(s, bid)) do
        nil -> s
        {index, length} -> Text.delete(s, bid, index, length)
      end
    end)
  end

  @spec text_format(t(), type(), integer(), integer(), map()) :: t()
  def text_format(doc, type, index, length, attributes) do
    edit(doc, type, :text, fn s, bid ->
      case range(index, length, Text.length(s, bid)) do
        nil -> s
        {index, length} -> Text.format(s, bid, index, length, Text.to_attrs(attributes))
      end
    end)
  end

  @spec text_apply_delta(t(), type(), list()) :: t()
  def text_apply_delta(doc, type, delta),
    do: edit(doc, type, :text, &Text.apply_delta(&1, &2, delta))

  @spec text_to_delta(t(), type()) :: list()
  def text_to_delta(%__MODULE__{handle: h} = doc, type),
    do: look(doc, type, :text, &Text.to_delta(&1, h, &2))

  @doc """
  The delta of the text at `snapshot` (nil: now), marking what changed since the snapshot
  `previous` (nil: nothing). Needs a `:skip_gc` document.
  """
  @spec text_to_delta(t(), type(), binary() | nil, binary() | nil) :: list()
  def text_to_delta(%__MODULE__{handle: h} = doc, type, snapshot, previous) do
    hi = snapshot && Snapshot.from_ref(snapshot)
    lo = previous && Snapshot.from_ref(previous)

    look(doc, type, :text, fn s, bid ->
      unless s.skip_gc do
        raise ArgumentError,
              "garbage collection must be disabled (skip_gc: true) to read a document through a snapshot"
      end

      Text.diff_range(s, h, bid, hi || Snapshot.take(s), lo)
    end)
  end

  @spec text_to_string(t(), type()) :: String.t()
  def text_to_string(doc, type), do: look(doc, type, :text, &Text.to_string/2)

  @spec text_length(t(), type()) :: non_neg_integer()
  def text_length(doc, type), do: look(doc, type, :text, &Text.length/2)

  @doc "A weak link prelim quoting a range of the text, to insert elsewhere."
  @spec text_quote(t(), type(), integer(), integer()) ::
          Yex.WeakPrelim.t() | {:error, :out_of_bounds}
  def text_quote(doc, type, index, length),
    do: look(doc, type, :text, &quote_range(&1, &2, index, length, Text.length(&1, &2)))

  # ------------------------------------------------------------------ array

  @doc "Inserts one value, which may be a nested shared type given as a prelim."
  @spec array_insert(t(), type(), integer(), term()) :: t()
  def array_insert(doc, type, index, value),
    do: list_insert(doc, type, :array, index, [Types.to_input(value)])

  @doc "Like `array_insert/4`, also returning the inserted value: the id of a nested type."
  @spec array_insert_and_get(t(), type(), integer(), term()) :: {t(), term()}
  def array_insert_and_get(doc, type, index, value),
    do: list_insert_and_get(doc, type, :array, index, Types.to_input(value))

  @doc "Inserts plain values."
  @spec array_insert_list(t(), type(), integer(), list()) :: t()
  def array_insert_list(doc, type, index, values),
    do: list_insert(doc, type, :array, index, Enum.map(values, &{:any, Types.to_any!(&1)}))

  @spec array_push(t(), type(), term()) :: t()
  def array_push(doc, type, value), do: array_insert(doc, type, -1, value)

  @spec array_delete(t(), type(), integer(), integer()) :: t()
  def array_delete(doc, type, index, length), do: list_delete(doc, type, :array, index, length)

  @spec array_to_list(t(), type()) :: list()
  def array_to_list(%__MODULE__{handle: h} = doc, type),
    do: look(doc, type, :array, &Types.list_values(&1, h, &2))

  @doc """
  The value at `index` alone, without reading the whole array. A negative index counts
  from the end. `:error` when out of bounds.
  """
  @spec array_fetch(t(), type(), integer()) :: {:ok, term()} | :error
  def array_fetch(%__MODULE__{handle: h} = doc, type, index) when is_integer(index) do
    look(doc, type, :array, fn s, bid ->
      case list_get(s, bid, index) do
        nil -> :error
        {it, offset} -> {:ok, Types.out_value(s, h, it, offset)}
      end
    end)
  end

  @doc "Like `array_fetch/3`, returning the value or `default`."
  @spec array_get(t(), type(), integer(), term()) :: term()
  def array_get(doc, type, index, default \\ nil) do
    case array_fetch(doc, type, index) do
      {:ok, value} -> value
      :error -> default
    end
  end

  @spec array_length(t(), type()) :: non_neg_integer()
  def array_length(doc, type), do: look(doc, type, :array, &Types.list_length/2)

  @doc "A weak link prelim quoting a range of the array, to insert elsewhere."
  @spec array_quote(t(), type(), integer(), integer()) ::
          Yex.WeakPrelim.t() | {:error, :out_of_bounds}
  def array_quote(doc, type, index, length),
    do: look(doc, type, :array, &quote_range(&1, &2, index, length, Types.list_length(&1, &2)))

  # ------------------------------------------------------------------ map

  @doc "Sets a value, which may be a nested shared type given as a prelim."
  @spec map_set(t(), type(), String.t(), term()) :: t()
  def map_set(doc, type, key, value) do
    input = Types.to_input(value)
    edit(doc, type, :map, &Types.map_set(&1, &2, key, input))
  end

  @spec map_delete(t(), type(), String.t()) :: t()
  def map_delete(doc, type, key), do: edit(doc, type, :map, &Types.map_delete(&1, &2, key))

  @spec map_clear(t(), type()) :: t()
  def map_clear(doc, type), do: edit(doc, type, :map, &Types.map_clear/2)

  @spec map_to_map(t(), type()) :: map()
  def map_to_map(%__MODULE__{handle: h} = doc, type),
    do: look(doc, type, :map, &Types.map_values(&1, h, &2))

  @spec map_keys(t(), type()) :: [String.t()]
  def map_keys(doc, type),
    do: look(doc, type, :map, fn s, bid -> for {k, _} <- Types.map_entries(s, bid), do: k end)

  @spec map_size(t(), type()) :: non_neg_integer()
  def map_size(doc, type), do: look(doc, type, :map, &length(Types.map_entries(&1, &2)))

  @doc "The value of `key` alone, without reading the whole map. `:error` when there is none."
  @spec map_fetch(t(), type(), String.t()) :: {:ok, term()} | :error
  def map_fetch(%__MODULE__{handle: h} = doc, type, key) do
    look(doc, type, :map, fn s, bid ->
      case Types.map_get_item(s, bid, key) do
        nil -> :error
        it -> {:ok, Types.item_value(s, h, it)}
      end
    end)
  end

  @doc "Like `map_fetch/3`, returning the value or `default`."
  @spec map_get(t(), type(), String.t(), term()) :: term()
  def map_get(doc, type, key, default \\ nil) do
    case map_fetch(doc, type, key) do
      {:ok, value} -> value
      :error -> default
    end
  end

  @spec map_has_key?(t(), type(), String.t()) :: boolean()
  def map_has_key?(doc, type, key),
    do: look(doc, type, :map, &(Types.map_get_item(&1, &2, key) != nil))

  @doc "A weak link prelim to the entry of `key`, to insert elsewhere. Nil when there is none."
  @spec map_link(t(), type(), String.t()) :: Yex.WeakPrelim.t() | nil
  def map_link(doc, type, key), do: look(doc, type, :map, &Weak.link(&1, &2, key))

  # ------------------------------------------------------------------ xml

  # A root is an XML fragment. Nodes are named by their id; functions returning nodes
  # return ids. The text_* functions edit and read XML texts.

  @doc "Inserts a node given as a prelim (`Yex.XmlElementPrelim`, `Yex.XmlTextPrelim`)."
  @spec xml_insert(t(), type(), integer(), term()) :: t()
  def xml_insert(doc, type, index, node),
    do: list_insert(doc, type, :xml_fragment, index, [Xml.xml_input(node)])

  @doc "Like `xml_insert/4`, also returning the id of the new node."
  @spec xml_insert_and_get(t(), type(), integer(), term()) ::
          {t(), Yex.SharedType.branch_id()}
  def xml_insert_and_get(doc, type, index, node),
    do: list_insert_and_get(doc, type, :xml_fragment, index, Xml.xml_input(node))

  @spec xml_delete(t(), type(), integer(), integer()) :: t()
  def xml_delete(doc, type, index, length),
    do: list_delete(doc, type, :xml_fragment, index, length)

  @spec xml_length(t(), type()) :: non_neg_integer()
  def xml_length(doc, type), do: look(doc, type, :xml_fragment, &Types.list_length/2)

  @spec xml_to_string(t(), type()) :: String.t()
  def xml_to_string(doc, type), do: look(doc, type, :xml_fragment, &Xml.to_string/2)

  @doc "The child node at `index`, or `:error`."
  @spec xml_fetch(t(), type(), integer()) :: {:ok, Yex.SharedType.branch_id()} | :error
  def xml_fetch(%__MODULE__{handle: h} = doc, type, index) do
    look(doc, type, :xml_fragment, fn s, bid ->
      case list_get(s, bid, index) do
        nil -> :error
        {it, _} -> ref_of(s, h, it)
      end
    end)
  end

  @spec xml_children(t(), type()) :: [Yex.SharedType.branch_id()]
  def xml_children(%__MODULE__{handle: h} = doc, type),
    do: look(doc, type, :xml_fragment, &Xml.children(&1, h, &2))

  @doc "The position of the child `node`, or nil."
  @spec xml_child_index(t(), type(), Yex.SharedType.branch_id()) :: non_neg_integer() | nil
  def xml_child_index(doc, type, node),
    do:
      look(%{doc | handle: nil}, type, :xml_fragment, &index_of(Xml.children(&1, nil, &2), node))

  defp index_of(list, value), do: Enum.find_index(list, &(&1 == value))

  @doc "Every descendant node, in document order."
  @spec xml_descendants(t(), type()) :: [Yex.SharedType.branch_id()]
  def xml_descendants(%__MODULE__{handle: h} = doc, type) do
    look(doc, type, :xml_fragment, fn s, bid ->
      s |> Xml.tree_walk(bid) |> Enum.map(&Types.out_ref(s, h, &1))
    end)
  end

  @doc "The descendant elements with the given tag, ignoring case. `limit` caps how many."
  @spec xml_query(t(), type(), String.t(), pos_integer() | :all) :: [Yex.SharedType.branch_id()]
  def xml_query(%__MODULE__{handle: h} = doc, type, tag, limit \\ :all) do
    look(doc, type, :xml_fragment, fn s, bid ->
      found = Xml.elements_by_tag(s, bid, tag)
      found = if limit == :all, do: found, else: Enum.take(found, limit)
      Enum.map(found, &Types.out_ref(s, h, &1))
    end)
  end

  @spec xml_parent(t(), type()) :: Yex.SharedType.branch_id() | nil
  def xml_parent(%__MODULE__{handle: h} = doc, type),
    do: look(doc, type, :xml_fragment, &Xml.parent(&1, h, &2))

  @doc "The `:next` or `:previous` sibling node, or nil."
  @spec xml_sibling(t(), type(), :next | :previous) :: Yex.SharedType.branch_id() | nil
  def xml_sibling(%__MODULE__{handle: h} = doc, type, direction) do
    side = if direction == :next, do: :right, else: :left
    look(doc, type, :xml_fragment, &Xml.sibling(&1, h, &2, side))
  end

  @spec xml_tag(t(), type()) :: String.t() | nil
  def xml_tag(doc, type), do: look(doc, type, :xml_fragment, &Store.branch(&1, &2).tag)

  @spec xml_set_attribute(t(), type(), String.t(), term()) :: t()
  def xml_set_attribute(doc, type, key, value) do
    input = Types.to_input(value)
    edit(doc, type, :xml_fragment, &Types.map_set(&1, &2, key, input))
  end

  @spec xml_delete_attribute(t(), type(), String.t()) :: t()
  def xml_delete_attribute(doc, type, key),
    do: edit(doc, type, :xml_fragment, &Types.map_delete(&1, &2, key))

  @spec xml_attribute(t(), type(), String.t()) :: term()
  def xml_attribute(%__MODULE__{handle: h} = doc, type, key) do
    look(doc, type, :xml_fragment, fn s, bid ->
      it = Types.map_get_item(s, bid, key)
      it && Types.item_value(s, h, it)
    end)
  end

  @spec xml_attributes(t(), type()) :: map()
  def xml_attributes(%__MODULE__{handle: h} = doc, type),
    do: look(doc, type, :xml_fragment, &Types.map_values(&1, h, &2))

  # ------------------------------------------------------------------ weak links

  @doc "The text a weak link quotes."
  @spec weak_to_string(t(), type()) :: String.t()
  def weak_to_string(doc, type), do: look(doc, type, :weak_link, &Weak.to_string/2)

  @doc "The values a weak link quotes."
  @spec weak_unquote(t(), type()) :: list()
  def weak_unquote(%__MODULE__{handle: h} = doc, type),
    do: look(doc, type, :weak_link, &Weak.unquote(&1, h, &2))

  @doc "The current value of the map entry a weak link points to."
  @spec weak_deref(t(), type()) :: term()
  def weak_deref(%__MODULE__{handle: h} = doc, type),
    do: look(doc, type, :weak_link, &Weak.deref(&1, h, &2))

  @spec weak_as_prelim(t(), type()) :: Yex.WeakPrelim.t()
  def weak_as_prelim(doc, type), do: look(doc, type, :weak_link, &Weak.as_prelim/2)

  # ------------------------------------------------------------------ sticky index

  @doc "A position in a sequence that moves with its surroundings, see `Yex.StickyIndex`."
  @spec sticky_index(t(), type(), integer(), :before | :after) :: Yex.StickyIndex.t()
  def sticky_index(%__MODULE__{handle: h} = doc, type, index, assoc) do
    look(doc, type, :undefined, fn s, bid ->
      index = if index < 0, do: Text.length(s, bid) + index, else: index

      case index >= 0 && Sticky.at(s, bid, index, assoc) do
        none when none == nil or none == false -> raise ArgumentError, "argument error"
        sticky -> %Yex.StickyIndex{doc: h, reference: Sticky.encode_v1(sticky), assoc: assoc}
      end
    end)
  end

  @doc "Where a sticky index is now: `{:ok, %{index: index, assoc: assoc}}` or `:error`."
  @spec sticky_index_offset(t(), Yex.StickyIndex.t()) :: {:ok, map()} | :error
  def sticky_index_offset(%__MODULE__{store: s}, sticky),
    do: Sticky.get_offset(s, Sticky.from_struct!(sticky))

  # ------------------------------------------------------------------ events

  @doc """
  Records an event for each transaction that changes the shared type itself:
  `{tag, event, origin}` with the event structs of `Yex.SharedType.observe/2`, whose
  `target` is the type's id. Returns `{doc, subscription_id}`.
  """
  @spec observe(t(), type(), term()) :: {t(), subscription :: integer()}
  def observe(doc, type, tag \\ nil),
    do: subscribe(doc, type, %{kind: :observe, metadata: tag, doc: nil})

  @doc "Like `observe/3` for the type and everything nested in it; the event is a list."
  @spec observe_deep(t(), type(), term()) :: {t(), subscription :: integer()}
  def observe_deep(doc, type, tag \\ nil),
    do: subscribe(doc, type, %{kind: :observe_deep, metadata: tag, doc: nil})

  @doc """
  Records an event for every transaction with changes: the update it produced
  (`:update_v1`, `:update_v2`), a `Yex.TransactionCleanupEvent` (`:transaction_cleanup`),
  or, when sub documents changed, a `Yex.SubdocsEvent` (`:subdocs`).
  """
  @spec monitor(t(), :update_v1 | :update_v2 | :transaction_cleanup | :subdocs, term()) ::
          {t(), subscription :: integer()}
  def monitor(doc, kind, tag \\ nil)
      when kind in [:update_v1, :update_v2, :transaction_cleanup, :subdocs],
      do: subscribe(doc, %{kind: kind, metadata: tag})

  @doc "Records the stack events of an undo manager (`Yex.UndoManager.StackItemEvent` ...)."
  @spec observe_undo(t(), Yex.UndoManager.t(), term()) :: {t(), subscription :: integer()}
  def observe_undo(doc, um, tag \\ nil),
    do: subscribe(doc, %{kind: :undo_manager, um: um.reference, metadata: tag})

  @doc "Ends a subscription."
  @spec unsubscribe(t(), integer()) :: t()
  def unsubscribe(%__MODULE__{store: s} = doc, id),
    do: %{doc | store: %{s | subs: Map.delete(s.subs, id)}}

  @doc "Takes out the events recorded since the last call, oldest first."
  @spec take_events(t()) :: {t(), [event()]}
  def take_events(%__MODULE__{store: s} = doc) do
    events = for {sub, event, origin} <- s.outbox, do: {sub.metadata, event, origin}
    {%{doc | store: %{s | outbox: []}}, Enum.reverse(events)}
  end

  @doc false
  # `sub` holds the kind and metadata, plus what the holder needs to deliver its events
  def subscribe(%__MODULE__{store: s} = doc, sub) do
    id = s.next_sub
    {%{doc | store: %{s | subs: Map.put(s.subs, id, sub), next_sub: id + 1}}, id}
  end

  @doc false
  def subscribe(doc, type, sub),
    do: subscribe(doc, Map.put(sub, :target, look(doc, type, :undefined, fn _, bid -> bid end)))

  # ------------------------------------------------------------------ undo

  @doc """
  Starts tracking changes to `scope` for undo, see `Yex.UndoManager`. The stacks live in
  the document; the returned struct only names the manager. Undoing inside a transaction
  raises `Yex.TransactionAcqError`.

      iex> doc = Yex.LocalDoc.new()
      iex> {doc, um} = Yex.LocalDoc.undo_manager(doc, "text")
      iex> doc = Yex.LocalDoc.text_insert(doc, "text", 0, "hi")
      iex> {doc, true} = Yex.LocalDoc.undo(doc, um)
      iex> Yex.LocalDoc.text_to_string(doc, "text")
      ""
      iex> {doc, true} = Yex.LocalDoc.redo(doc, um)
      iex> Yex.LocalDoc.text_to_string(doc, "text")
      "hi"
  """
  @spec undo_manager(t(), type(), Yex.UndoManager.Options.t()) :: {t(), Yex.UndoManager.t()}
  def undo_manager(
        %__MODULE__{store: s, handle: h} = doc,
        scope,
        opts \\ %Yex.UndoManager.Options{}
      ) do
    check_no_transaction!(doc)
    um = %Yex.UndoManager{reference: make_ref(), doc: h}
    {s, bid} = open(s, scope, :undefined)
    {%{doc | store: Undo.new(s, um, bid, opts.capture_timeout, opts.tracked_origins || [])}, um}
  end

  @doc "Undoes the last stack item. `{doc, false}` when there was nothing to undo."
  @spec undo(t(), Yex.UndoManager.t()) :: {t(), boolean()}
  def undo(doc, um), do: pop(doc, um, true)

  @doc "Redoes the last undone stack item. `{doc, false}` when there was nothing to redo."
  @spec redo(t(), Yex.UndoManager.t()) :: {t(), boolean()}
  def redo(doc, um), do: pop(doc, um, false)

  defp pop(%__MODULE__{store: s} = doc, um, undoing) do
    check_no_transaction!(doc)
    {changed, s} = Undo.pop(s, um.reference, undoing)
    {%{doc | store: s}, changed}
  end

  @doc "How many items can be undone and redone."
  @spec undo_stack_sizes(t(), Yex.UndoManager.t()) ::
          %{undo: non_neg_integer(), redo: non_neg_integer()}
  def undo_stack_sizes(%__MODULE__{store: s}, um) do
    um = Undo.get(s, um.reference)
    %{undo: length(um.undo), redo: length(um.redo)}
  end

  @doc "Makes the next change start a new stack item."
  @spec undo_stop_capturing(t(), Yex.UndoManager.t()) :: t()
  def undo_stop_capturing(doc, um), do: undo_state(doc, &Undo.stop_capturing(&1, um.reference))

  @doc "Empties both stacks."
  @spec undo_clear(t(), Yex.UndoManager.t()) :: t()
  def undo_clear(doc, um) do
    check_no_transaction!(doc)
    undo_state(doc, &Undo.clear(&1, um.reference))
  end

  @doc "Tracks one more shared type."
  @spec undo_expand_scope(t(), Yex.UndoManager.t(), type()) :: t()
  def undo_expand_scope(doc, um, scope) do
    check_no_transaction!(doc)

    undo_state(doc, fn s ->
      {s, bid} = open(s, scope, :undefined)
      Undo.expand_scope(s, um.reference, bid)
    end)
  end

  @doc "Tracks transactions with this origin."
  @spec undo_include_origin(t(), Yex.UndoManager.t(), term()) :: t()
  def undo_include_origin(doc, um, origin),
    do: undo_state(doc, &Undo.include_origin(&1, um.reference, origin))

  @spec undo_exclude_origin(t(), Yex.UndoManager.t(), term()) :: t()
  def undo_exclude_origin(doc, um, origin),
    do: undo_state(doc, &Undo.exclude_origin(&1, um.reference, origin))

  @doc "The term stored with a stack item (its id comes with the stack events)."
  @spec undo_get_meta(t(), Yex.UndoManager.t(), term()) :: {:ok, term()} | {:error, :not_found}
  def undo_get_meta(%__MODULE__{store: s}, um, item_id) do
    case Undo.find_item(s, um.reference, item_id) do
      nil -> {:error, :not_found}
      item -> {:ok, item.meta}
    end
  end

  @spec undo_put_meta(t(), Yex.UndoManager.t(), term(), term()) ::
          {:ok, t()} | {:error, :not_found}
  def undo_put_meta(%__MODULE__{store: s} = doc, um, item_id, meta) do
    case Undo.find_item(s, um.reference, item_id) do
      nil -> {:error, :not_found}
      _ -> {:ok, undo_state(doc, &Undo.put_meta(&1, um.reference, item_id, meta))}
    end
  end

  defp undo_state(%__MODULE__{store: s} = doc, fun), do: %{doc | store: fun.(s)}

  # ------------------------------------------------------------------ lists

  defp list_insert(doc, type, kind, index, inputs) do
    edit(doc, type, kind, fn s, bid ->
      Types.list_insert(s, bid, insert_index(index, Types.list_length(s, bid)), inputs)
    end)
  end

  defp list_insert_and_get(%__MODULE__{handle: h} = doc, type, kind, index, input) do
    write_value(doc, fn s ->
      {s, bid} = open(s, type, kind)
      index = insert_index(index, Types.list_length(s, bid))
      s = Types.list_insert(s, bid, index, [input])
      {it, offset} = Types.list_get(s, bid, index)
      {s, Types.out_ref(s, h, it, offset)}
    end)
  end

  defp list_delete(doc, type, kind, index, length) do
    edit(doc, type, kind, fn s, bid ->
      case range(index, length, Types.list_length(s, bid)) do
        nil -> s
        {index, length} -> Types.list_delete(s, bid, index, length)
      end
    end)
  end

  defp list_get(s, bid, index) when index < 0,
    do: Types.list_get(s, bid, Types.list_length(s, bid) + index)

  defp list_get(s, bid, index), do: Types.list_get(s, bid, index)

  defp quote_range(s, bid, index, length, total) do
    with {index, length} <- range(index, length, total),
         {:ok, prelim} <- Weak.quote(s, bid, index, length) do
      prelim
    else
      _ -> {:error, :out_of_bounds}
    end
  end

  # insertion point: -1 is the end
  defp insert_index(index, len) when index < 0, do: max(0, len + index + 1)
  defp insert_index(index, len), do: min(index, len)

  # existing part of a range: -1 is the last unit; nil when empty
  defp range(index, length, len) do
    index = if index < 0, do: len + index, else: index
    length = min(length, len - index)
    if index < 0 or length <= 0, do: nil, else: {index, length}
  end
end
