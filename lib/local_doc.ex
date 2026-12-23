defmodule Yex.LocalDoc do
  @moduledoc """
  ### ⚠️ Experimental (pure Elixir backend only)

  A document held as a plain value instead of a process. Every function takes a
  `%Yex.LocalDoc{}` and the writing ones return a new one, so there is no message
  passing and no locking: the caller owns the document, like any other term.
  This suits a process that already serializes access to a document, such as a
  GenServer per document in a sync server.

  Shared types are named by their root name. Writes outside `transaction/2`
  commit one by one. Updates are Yjs update v1 and interoperate with `Yex.Doc`.

  Not covered: observers and subscriptions, undo, sub documents, XML and
  weak links. Nested shared types are read as JSON values.

      iex> doc = Yex.LocalDoc.new(client_id: 1)
      iex> doc = Yex.LocalDoc.text_insert(doc, "text", 0, "hello")
      iex> Yex.LocalDoc.text_to_string(doc, "text")
      "hello"
      iex> {:ok, update} = Yex.LocalDoc.encode_state_as_update(doc)
      iex> {:ok, other} = Yex.LocalDoc.apply_update(Yex.LocalDoc.new(), update)
      iex> Yex.LocalDoc.text_to_string(other, "text")
      "hello"
  """

  alias Yex.Pure.{Store, Text, Txn, Types, Update}

  defstruct [:store]

  @type t :: %__MODULE__{store: Store.t()}

  @max_client_id 2 ** 53 - 1

  @doc "Creates an empty document. Options: `:client_id`, `:guid`, `:offset_kind` (`:bytes` | `:utf16`), `:skip_gc`."
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    client_id = Keyword.get_lazy(opts, :client_id, fn -> :rand.uniform(4_294_967_295) end)

    unless is_integer(client_id) and client_id >= 0 and client_id <= @max_client_id,
      do: raise(ArgumentError, "invalid client id")

    %__MODULE__{
      store:
        struct(Store,
          client_id: client_id,
          guid: Keyword.get(opts, :guid, "local"),
          offset_kind: Keyword.get(opts, :offset_kind, :bytes),
          skip_gc: Keyword.get(opts, :skip_gc, false)
        )
    }
  end

  @spec client_id(t()) :: non_neg_integer()
  def client_id(%__MODULE__{store: s}), do: s.client_id

  # ------------------------------------------------------------------ transactions

  @doc """
  Runs `fun` with the document inside one transaction and commits once at the end.
  `fun` takes the document and returns the new one.
  """
  @spec transaction(t(), term(), (t() -> t())) :: t()
  def transaction(%__MODULE__{store: %{txn: nil} = s}, origin \\ nil, fun) do
    %__MODULE__{store: s2} = fun.(%__MODULE__{store: Txn.begin(s, origin, make_ref())})
    %__MODULE__{store: Txn.commit(s2)}
  end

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
  def transaction_with_update(%__MODULE__{store: %{txn: nil} = s}, origin \\ nil, fun) do
    %__MODULE__{store: s2} = fun.(%__MODULE__{store: Txn.begin(s, origin, make_ref())})
    {s, update} = Txn.commit_with_update(s2)
    {%__MODULE__{store: s}, update}
  end

  defp write(%__MODULE__{store: %{txn: nil} = s}, fun),
    do: %__MODULE__{store: s |> Txn.begin(nil, make_ref()) |> fun.() |> Txn.commit()}

  defp write(%__MODULE__{store: s}, fun), do: %__MODULE__{store: fun.(s)}

  defp root(s, name, kind) do
    case Store.branch(s, {:root, name}) do
      nil -> Store.get_or_create_root(s, name, kind)
      _ -> {s, {:root, name}}
    end
  end

  # ------------------------------------------------------------------ sync

  @spec encode_state_vector(t()) :: {:ok, binary()}
  def encode_state_vector(%__MODULE__{store: s}),
    do: {:ok, Update.encode_sv(Yex.Pure.Store.public_sv(s))}

  @doc "Encodes everything the holder of `state_vector` lacks (all of it when nil)."
  @spec encode_state_as_update(t(), binary() | nil) :: {:ok, binary()} | {:error, term()}
  def encode_state_as_update(%__MODULE__{store: s}, state_vector \\ nil) do
    decoding(fn ->
      remote = if state_vector, do: elem(Update.decode_sv(state_vector), 0), else: %{}
      {:ok, Update.encode_state_as_update(s, remote)}
    end)
  end

  @spec apply_update(t(), binary()) :: {:ok, t()} | {:error, term()}
  def apply_update(%__MODULE__{} = doc, update) do
    decoding(fn ->
      {structs, ds, _rest} = Yex.Pure.Weak.check_update!(Update.decode(update))

      {:ok,
       write(doc, fn s ->
         s = %{s | txn: %{s.txn | local: false}}
         Update.apply(s, structs, ds)
       end)}
    end)
  end

  defp decoding(fun) do
    fun.()
  rescue
    e in [MatchError, FunctionClauseError, CaseClauseError, ArgumentError] ->
      {:error, {:encoding_exception, Exception.message(e)}}
  catch
    :throw, reason -> {:error, {:encoding_exception, Yex.Nif.decode_message(reason)}}
  end

  # ------------------------------------------------------------------ text

  @spec text_insert(t(), String.t(), integer(), String.t()) :: t()
  def text_insert(doc, name, index, content) when is_binary(content) do
    write(doc, fn s ->
      {s, bid} = root(s, name, :text)
      Text.insert(s, bid, clamp(index, Text.length(s, bid)), content)
    end)
  end

  @spec text_delete(t(), String.t(), non_neg_integer(), non_neg_integer()) :: t()
  def text_delete(doc, name, index, length) do
    write(doc, fn s ->
      {s, bid} = root(s, name, :text)
      len = Text.length(s, bid)

      if index >= len or length <= 0,
        do: s,
        else: Text.delete(s, bid, index, min(length, len - index))
    end)
  end

  @spec text_to_string(t(), String.t()) :: String.t()
  def text_to_string(%__MODULE__{store: s}, name),
    do: if(Store.branch(s, {:root, name}), do: Text.to_string(s, {:root, name}), else: "")

  @spec text_length(t(), String.t()) :: non_neg_integer()
  def text_length(%__MODULE__{store: s}, name), do: Text.length(s, {:root, name})

  # ------------------------------------------------------------------ array

  @spec array_insert_list(t(), String.t(), integer(), list()) :: t()
  def array_insert_list(doc, name, index, values) do
    inputs = Enum.map(values, &{:any, Types.to_any!(&1)})

    write(doc, fn s ->
      {s, bid} = root(s, name, :array)
      Types.list_insert(s, bid, clamp(index, Types.list_length(s, bid)), inputs)
    end)
  end

  @spec array_push(t(), String.t(), term()) :: t()
  def array_push(doc, name, value) do
    input = {:any, Types.to_any!(value)}

    write(doc, fn s ->
      {s, bid} = root(s, name, :array)
      Types.list_insert(s, bid, Types.list_length(s, bid), [input])
    end)
  end

  @spec array_delete(t(), String.t(), non_neg_integer(), non_neg_integer()) :: t()
  def array_delete(doc, name, index, length) do
    write(doc, fn s ->
      {s, bid} = root(s, name, :array)
      len = Types.list_length(s, bid)

      if index >= len or length <= 0,
        do: s,
        else: Types.list_delete(s, bid, index, min(length, len - index))
    end)
  end

  @spec array_to_list(t(), String.t()) :: list()
  def array_to_list(%__MODULE__{store: s}, name), do: json(s, name, :array)

  @doc """
  The value at `index` alone, without reading the whole array. A negative index counts
  from the end. `:error` when out of bounds.
  """
  @spec array_fetch(t(), String.t(), integer()) :: {:ok, term()} | :error
  def array_fetch(%__MODULE__{store: s}, name, index) when is_integer(index) do
    bid = {:root, name}
    index = if index < 0, do: Types.list_length(s, bid) + index, else: index

    case Types.list_get(s, bid, index) do
      nil -> :error
      {it, offset} -> {:ok, Types.out_value(s, nil, it, offset)}
    end
  end

  @doc "Like `array_fetch/3`, returning the value or `default`."
  @spec array_get(t(), String.t(), integer(), term()) :: term()
  def array_get(doc, name, index, default \\ nil) do
    case array_fetch(doc, name, index) do
      {:ok, value} -> value
      :error -> default
    end
  end

  @spec array_length(t(), String.t()) :: non_neg_integer()
  def array_length(%__MODULE__{store: s}, name), do: Types.list_length(s, {:root, name})

  # ------------------------------------------------------------------ map

  @spec map_set(t(), String.t(), String.t(), term()) :: t()
  def map_set(doc, name, key, value) do
    input = {:any, Types.to_any!(value)}

    write(doc, fn s ->
      {s, bid} = root(s, name, :map)
      Types.map_set(s, bid, key, input)
    end)
  end

  @spec map_delete(t(), String.t(), String.t()) :: t()
  def map_delete(doc, name, key) do
    write(doc, fn s ->
      {s, bid} = root(s, name, :map)
      Types.map_delete(s, bid, key)
    end)
  end

  @spec map_to_map(t(), String.t()) :: map()
  def map_to_map(%__MODULE__{store: s}, name), do: json(s, name, :map)

  @doc "The value of `key` alone, without reading the whole map. `:error` when there is none."
  @spec map_fetch(t(), String.t(), String.t()) :: {:ok, term()} | :error
  def map_fetch(%__MODULE__{store: s}, name, key) when is_binary(key) do
    case Types.map_get_item(s, {:root, name}, key) do
      nil -> :error
      it -> {:ok, Types.item_value(s, nil, it)}
    end
  end

  @doc "Like `map_fetch/3`, returning the value or `default`."
  @spec map_get(t(), String.t(), String.t(), term()) :: term()
  def map_get(doc, name, key, default \\ nil) do
    case map_fetch(doc, name, key) do
      {:ok, value} -> value
      :error -> default
    end
  end

  @spec map_has_key?(t(), String.t(), String.t()) :: boolean()
  def map_has_key?(%__MODULE__{store: s}, name, key) when is_binary(key),
    do: Types.map_get_item(s, {:root, name}, key) != nil

  # A root that only arrived through an update has no kind until it is asked for by one.
  defp json(s, name, kind) do
    {s, bid} = Store.get_or_create_root(s, name, kind)
    Types.to_json(s, bid)
  end

  defp clamp(index, len) when index < 0, do: max(0, len + index + 1)
  defp clamp(index, len), do: min(index, len)
end
