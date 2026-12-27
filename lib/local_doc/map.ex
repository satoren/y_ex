defmodule Yex.LocalDoc.Map do
  @moduledoc """
  A shared map of a `Yex.LocalDoc`. `Yex.LocalDoc.map/1` names a root one.

      iex> alias Yex.LocalDoc
      iex> user = LocalDoc.map("user")
      iex> doc = LocalDoc.new() |> LocalDoc.Map.set(user, "name", "alice")
      iex> LocalDoc.Map.get(doc, user, "name")
      "alice"
      iex> LocalDoc.Map.fetch(doc, user, "age")
      :error
  """

  alias Yex.LocalDoc
  alias Yex.Pure.Ops

  @enforce_keys [:id]
  defstruct [:id]

  @typedoc "Names the type; holds no data."
  @type t :: %__MODULE__{id: Yex.SharedType.branch_id()}

  @doc "Sets a value, which may be a nested shared type given as a prelim."
  @spec set(LocalDoc.t(), t(), String.t(), Yex.input_type()) :: LocalDoc.t()
  def set(%LocalDoc{} = doc, %__MODULE__{} = map, key, value) when is_binary(key),
    do: Ops.map_set(doc, map, key, value)

  @spec delete(LocalDoc.t(), t(), String.t()) :: LocalDoc.t()
  def delete(%LocalDoc{} = doc, %__MODULE__{} = map, key) when is_binary(key),
    do: Ops.map_delete(doc, map, key)

  @doc "Deletes every entry."
  @spec clear(LocalDoc.t(), t()) :: LocalDoc.t()
  def clear(%LocalDoc{} = doc, %__MODULE__{} = map), do: Ops.map_clear(doc, map)

  @doc "The value of `key` alone, without reading the whole map. `:error` when there is none."
  @spec fetch(LocalDoc.t(), t(), String.t()) :: {:ok, LocalDoc.value()} | :error
  def fetch(%LocalDoc{} = doc, %__MODULE__{} = map, key) when is_binary(key),
    do: Ops.map_fetch(doc, map, key)

  @doc "Like `fetch/3`, returning the value or `default`."
  @spec get(LocalDoc.t(), t(), String.t(), default) :: LocalDoc.value() | default
        when default: term()
  def get(%LocalDoc{} = doc, %__MODULE__{} = map, key, default \\ nil) do
    case fetch(doc, map, key) do
      {:ok, value} -> value
      :error -> default
    end
  end

  @spec has_key?(LocalDoc.t(), t(), String.t()) :: boolean()
  def has_key?(%LocalDoc{} = doc, %__MODULE__{} = map, key) when is_binary(key),
    do: Ops.map_has_key?(doc, map, key)

  @spec to_map(LocalDoc.t(), t()) :: %{String.t() => LocalDoc.value()}
  def to_map(%LocalDoc{} = doc, %__MODULE__{} = map), do: Ops.map_to_map(doc, map)

  @spec keys(LocalDoc.t(), t()) :: [String.t()]
  def keys(%LocalDoc{} = doc, %__MODULE__{} = map), do: Ops.map_keys(doc, map)

  @spec size(LocalDoc.t(), t()) :: non_neg_integer()
  def size(%LocalDoc{} = doc, %__MODULE__{} = map), do: Ops.map_size(doc, map)

  @doc "A weak link prelim to the entry of `key`, to insert elsewhere. Nil when there is none."
  @spec link(LocalDoc.t(), t(), String.t()) :: Yex.WeakPrelim.t() | nil
  def link(%LocalDoc{} = doc, %__MODULE__{} = map, key) when is_binary(key),
    do: Ops.map_link(doc, map, key)
end
