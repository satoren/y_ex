defmodule Yex.LocalDoc.Text.Index do
  @moduledoc """
  A read-only index of a `Yex.LocalDoc.Text` as it is in one document value, made by
  `Yex.LocalDoc.Text.index/2`. Reading a position through it finds the place by binary
  search instead of walking the text from its start, so it pays off when the same
  document is read at many positions. A document is a value, so the index never goes
  stale: edits give a new document that needs a new index.

  Positions count in the document's offset kind, as everywhere else in the text API.

      iex> alias Yex.LocalDoc
      iex> text = LocalDoc.text("text")
      iex> doc = LocalDoc.new() |> LocalDoc.Text.insert(text, 0, "hello world")
      iex> index = LocalDoc.Text.index(doc, text)
      iex> {LocalDoc.Text.slice(index, 6, 5), LocalDoc.Text.Index.length(index)}
      {"world", 11}
  """

  import Yex.Pure.Item
  alias Yex.Pure.{Content, Store, Text}

  @enforce_keys [:store, :handle, :branch, :starts, :parts, :length, :last]
  defstruct [:store, :handle, :branch, :starts, :parts, :length, :last]

  @typedoc "Its fields are private."
  @type t :: %__MODULE__{}

  @doc false
  def new(s, handle, bid) do
    start =
      case Store.branch(s, bid) do
        nil -> nil
        b -> b.start
      end

    {starts, parts, len, last} = collect(s, start, [], [], 0, nil)

    %__MODULE__{
      store: s,
      handle: handle,
      branch: bid,
      starts: starts |> Enum.reverse() |> List.to_tuple(),
      parts: parts |> Enum.reverse() |> List.to_tuple(),
      length: len,
      last: last
    }
  end

  # each visible struct: its start, and {id, string or nil for an embed, width}
  defp collect(_s, nil, starts, parts, at, last), do: {starts, parts, at, last}

  defp collect(s, id, starts, parts, at, _last) do
    it = Store.item(s, id)

    if not itm(it, :deleted) and Store.countable?(it) do
      w = Text.index_len(s, it)

      str =
        case itm(it, :content) do
          {:string, u} -> u
          _ -> nil
        end

      collect(s, itm(it, :right), [at | starts], [{id, str, w} | parts], at + w, id)
    else
      collect(s, itm(it, :right), starts, parts, at, id)
    end
  end

  @doc "The length of the text."
  @spec length(t()) :: non_neg_integer()
  def length(%__MODULE__{length: len}), do: len

  @doc false
  def slice(%__MODULE__{length: len} = index, from, n) when from >= 0 and n >= 0 do
    from = min(from, len)
    stop = min(from + n, len)

    if from == stop do
      ""
    else
      k = search(index.starts, from, 0, tuple_size(index.starts) - 1)
      take(index, k, from, stop, []) |> IO.iodata_to_binary()
    end
  end

  defp take(%{starts: starts}, k, _from, _stop, acc) when k >= tuple_size(starts),
    do: Enum.reverse(acc)

  defp take(%{starts: starts, parts: parts} = index, k, from, stop, acc) do
    at = elem(starts, k)

    if at >= stop do
      Enum.reverse(acc)
    else
      {_id, str, w} = elem(parts, k)
      a = max(from - at, 0)
      b = min(stop - at, w)
      acc = if str, do: [cut(index.store, str, a, b - a) | acc], else: acc
      take(index, k + 1, from, stop, acc)
    end
  end

  defp cut(_s, str, 0, n) when n == byte_size(str), do: str
  defp cut(%{offset_kind: :utf16}, str, a, n), do: Content.slice16(str, a, n)
  defp cut(_s, str, a, n), do: binary_part(str, a, n)

  @doc false
  # Sticky.at/4 for the indexed text
  def sticky(%__MODULE__{} = index, 0, :before), do: {from_branch(index.branch), :before}
  def sticky(%__MODULE__{} = index, i, :before), do: sticky_at(index, i - 1, :before)
  def sticky(%__MODULE__{} = index, i, assoc), do: sticky_at(index, i, assoc)

  defp sticky_at(%{length: len}, i, _assoc) when i > len or i < 0, do: nil
  defp sticky_at(%{last: nil} = index, _i, assoc), do: {from_branch(index.branch), assoc}

  defp sticky_at(%{length: len} = index, len, :before),
    do: {{:relative, Store.last_id(Store.item(index.store, index.last))}, :before}

  defp sticky_at(%{length: len} = index, len, assoc), do: {from_branch(index.branch), assoc}

  defp sticky_at(index, i, assoc) do
    k = search(index.starts, i, 0, tuple_size(index.starts) - 1)
    {{c, clock}, str, _w} = elem(index.parts, k)
    off = clock_offset(index.store, str, i - elem(index.starts, k))
    {{:relative, {c, clock + off}}, assoc}
  end

  defp clock_offset(%{offset_kind: kind}, str, rel) when str == nil or kind == :utf16, do: rel

  defp clock_offset(_s, str, rel),
    do: Content.utf16_offset_for_bytes(str, Yex.Pure.Sticky.char_start(str, rel))

  defp from_branch({:root, name}), do: {:root, name}
  defp from_branch({:item, id}), do: {:nested, id}

  # the last part starting at or before `i`
  defp search(_starts, _i, lo, hi) when lo >= hi, do: lo

  defp search(starts, i, lo, hi) do
    mid = div(lo + hi + 1, 2)

    if elem(starts, mid) <= i,
      do: search(starts, i, mid, hi),
      else: search(starts, i, lo, mid - 1)
  end
end
