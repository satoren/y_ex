defmodule Yex.LocalDoc.Array do
  @moduledoc """
  A shared array of a `Yex.LocalDoc`. `Yex.LocalDoc.array/1` names a root one.

      iex> alias Yex.LocalDoc
      iex> list = LocalDoc.array("list")
      iex> doc = LocalDoc.new() |> LocalDoc.Array.insert_list(list, 0, ["a", "b"])
      iex> LocalDoc.Array.get(doc, list, -1)
      "b"
  """

  alias Yex.LocalDoc
  alias Yex.LocalDoc.Array.Index
  alias Yex.Pure.Ops

  @enforce_keys [:id]
  defstruct [:id]

  @typedoc "Names the type; holds no data."
  @type t :: %__MODULE__{id: Yex.SharedType.branch_id()}

  @doc """
  Inserts one value, which may be a nested shared type given as a prelim. A negative
  index counts from the end (-1 appends).
  """
  @spec insert(LocalDoc.t(), t(), integer(), Yex.input_type()) :: LocalDoc.t()
  def insert(%LocalDoc{} = doc, %__MODULE__{} = array, index, value) when is_integer(index),
    do: Ops.array_insert(doc, array, index, value)

  @doc "Like `insert/4`, also returning the inserted value as reading it would."
  @spec insert_and_get(LocalDoc.t(), t(), integer(), Yex.input_type()) ::
          {LocalDoc.t(), LocalDoc.value()}
  def insert_and_get(%LocalDoc{} = doc, %__MODULE__{} = array, index, value)
      when is_integer(index),
      do: Ops.array_insert_and_get(doc, array, index, value)

  @doc "Inserts plain values."
  @spec insert_list(LocalDoc.t(), t(), integer(), [term()]) :: LocalDoc.t()
  def insert_list(%LocalDoc{} = doc, %__MODULE__{} = array, index, values)
      when is_integer(index) and is_list(values),
      do: Ops.array_insert_list(doc, array, index, values)

  @spec push(LocalDoc.t(), t(), Yex.input_type()) :: LocalDoc.t()
  def push(%LocalDoc{} = doc, %__MODULE__{} = array, value),
    do: Ops.array_insert(doc, array, -1, value)

  @spec delete(LocalDoc.t(), t(), integer(), non_neg_integer()) :: LocalDoc.t()
  def delete(%LocalDoc{} = doc, %__MODULE__{} = array, index, length)
      when is_integer(index) and is_integer(length),
      do: Ops.array_delete(doc, array, index, length)

  @doc """
  The value at `index` alone, without reading the whole array. A negative index counts
  from the end. `:error` when out of bounds.
  """
  @spec fetch(LocalDoc.t(), t(), integer()) :: {:ok, LocalDoc.value()} | :error
  def fetch(%LocalDoc{} = doc, %__MODULE__{} = array, index) when is_integer(index),
    do: Ops.array_fetch(doc, array, index)

  @doc """
  An index of the array as it is in `doc`, for reading many elements of the same
  document quickly with `fetch/2` and `get/3`. See `Yex.LocalDoc.Array.Index`.
  """
  @spec index(LocalDoc.t(), t()) :: Index.t()
  def index(%LocalDoc{} = doc, %__MODULE__{} = array), do: Ops.array_index(doc, array)

  @doc "Like `fetch/3`, through an index made by `index/2`."
  @spec fetch(Index.t(), integer()) :: {:ok, LocalDoc.value()} | :error
  def fetch(%Index{} = index, i) when is_integer(i), do: Index.fetch(index, i)

  @doc """
  The value at `index`, or `default` (nil when not given) when out of bounds:
  `get(doc, array, index)` reads `doc` like `fetch/3`, `get(index, i)` reads an index
  made by `index/2` like `fetch/2`.
  """
  @spec get(Index.t(), integer()) :: LocalDoc.value() | nil
  def get(%Index{} = index, i), do: get(index, i, nil)

  @spec get(Index.t(), integer(), default) :: LocalDoc.value() | default when default: term()
  @spec get(LocalDoc.t(), t(), integer()) :: LocalDoc.value() | nil
  def get(%Index{} = index, i, default) when is_integer(i) do
    case Index.fetch(index, i) do
      {:ok, value} -> value
      :error -> default
    end
  end

  def get(%LocalDoc{} = doc, %__MODULE__{} = array, index), do: get(doc, array, index, nil)

  @spec get(LocalDoc.t(), t(), integer(), default) :: LocalDoc.value() | default
        when default: term()
  def get(%LocalDoc{} = doc, %__MODULE__{} = array, index, default) do
    case fetch(doc, array, index) do
      {:ok, value} -> value
      :error -> default
    end
  end

  @spec to_list(LocalDoc.t(), t()) :: [LocalDoc.value()]
  def to_list(%LocalDoc{} = doc, %__MODULE__{} = array), do: Ops.array_to_list(doc, array)

  @spec length(LocalDoc.t(), t()) :: non_neg_integer()
  def length(%LocalDoc{} = doc, %__MODULE__{} = array), do: Ops.array_length(doc, array)

  @doc "A weak link prelim quoting a range, to insert elsewhere."
  @spec quote_range(LocalDoc.t(), t(), integer(), non_neg_integer()) ::
          Yex.WeakPrelim.t() | {:error, :out_of_bounds}
  def quote_range(%LocalDoc{} = doc, %__MODULE__{} = array, index, length)
      when is_integer(index) and is_integer(length),
      do: Ops.array_quote(doc, array, index, length)
end
