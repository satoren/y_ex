defmodule Yex.LocalDoc.Array.Index do
  @moduledoc """
  A read-only index of a `Yex.LocalDoc.Array` as it is in one document value, made by
  `Yex.LocalDoc.Array.index/2`. Reading through it finds an element by binary search
  instead of walking the array from its start, so it pays off when the same document is
  read many times. A document is a value, so the index never goes stale: it keeps
  describing the document it was made from, and edits give a new document that needs
  a new index.

      iex> alias Yex.LocalDoc
      iex> list = LocalDoc.array("list")
      iex> doc = LocalDoc.new() |> LocalDoc.Array.insert_list(list, 0, ["a", "b", "c"])
      iex> index = LocalDoc.Array.index(doc, list)
      iex> {LocalDoc.Array.fetch(index, 1), LocalDoc.Array.get(index, -1), LocalDoc.Array.Index.length(index)}
      {{:ok, "b"}, "c", 3}
  """

  import Yex.Pure.Item
  alias Yex.Pure.{Content, Types}

  @enforce_keys [:store, :handle, :starts, :parts, :length]
  defstruct [:store, :handle, :starts, :parts, :length]

  @typedoc "Its fields are private."
  @type t :: %__MODULE__{}

  @doc false
  # `items` are the array's visible structs in order
  def new(store, handle, items) do
    {starts, parts, len} =
      Enum.reduce(items, {[], [], 0}, fn it, {starts, parts, at} ->
        part =
          case itm(it, :content) do
            {kind, _, _} when kind in [:type, :doc] -> {:item, it}
            {:string, _} = c -> {:chars, List.to_tuple(Content.values(c))}
            c -> {:values, List.to_tuple(Content.values(c))}
          end

        {[at | starts], [part | parts], at + itm(it, :len)}
      end)

    %__MODULE__{
      store: store,
      handle: handle,
      starts: starts |> Enum.reverse() |> List.to_tuple(),
      parts: parts |> Enum.reverse() |> List.to_tuple(),
      length: len
    }
  end

  @doc "The number of elements."
  @spec length(t()) :: non_neg_integer()
  def length(%__MODULE__{length: len}), do: len

  @doc false
  def fetch(%__MODULE__{length: len}, i) when i >= len or i < -len, do: :error
  def fetch(%__MODULE__{length: len} = index, i) when i < 0, do: fetch(index, len + i)

  def fetch(%__MODULE__{starts: starts, parts: parts} = index, i) do
    k = search(starts, i, 0, tuple_size(starts) - 1)

    case elem(parts, k) do
      {:item, it} -> {:ok, Types.out_value(index.store, index.handle, it)}
      {:chars, t} -> {:ok, elem(t, i - elem(starts, k))}
      {:values, t} -> {:ok, Types.out_any(elem(t, i - elem(starts, k)))}
    end
  end

  # the last part starting at or before `i`
  defp search(_starts, _i, lo, hi) when lo >= hi, do: lo

  defp search(starts, i, lo, hi) do
    mid = div(lo + hi + 1, 2)

    if elem(starts, mid) <= i,
      do: search(starts, i, mid, hi),
      else: search(starts, i, lo, mid - 1)
  end
end
