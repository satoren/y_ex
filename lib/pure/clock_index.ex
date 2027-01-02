defmodule Yex.Pure.ClockIndex do
  @moduledoc false
  # Ordered set of the struct start clocks of one client. The main query is "which struct
  # contains this clock" (the largest start <= clock).
  #
  # A document has as many starts as structs, so they are kept as bits: a start is one bit in
  # the mask of its bucket of 32 clocks. A mask is a small integer, which takes no memory
  # beside the word that refers to it. The buckets that have any start are themselves a set of
  # numbers, kept the same way one level up, and so on:
  #
  #   [%{clock >>> 5 => mask}, %{clock >>> 10 => mask}, ...]
  #
  # No mask is 0. The last level has the bucket 0 alone. The empty set is [].

  import Bitwise

  @shift 5
  @low (1 <<< @shift) - 1

  @compile {:inline, bit: 1, upto: 1}

  @type t :: [%{non_neg_integer() => pos_integer()}]

  def new, do: []

  @doc "Adds a start."
  def insert(idx, k), do: add(idx, k >>> @shift, bit(k))

  @doc "Adds many starts, the largest first."
  def append(idx, []), do: idx

  def append(idx, [k | rest]) do
    b = k >>> @shift
    {mask, rest} = same_bucket(rest, b, bit(k))
    idx |> add(b, mask) |> append(rest)
  end

  def delete(idx, k), do: remove(idx, k >>> @shift, bit(k))

  @doc "delete/2 for many starts, the largest first."
  def delete_all(idx, []), do: idx

  def delete_all(idx, [k | rest]) do
    b = k >>> @shift
    {mask, rest} = same_bucket(rest, b, bit(k))
    idx |> remove(b, mask) |> delete_all(rest)
  end

  defp same_bucket([k | rest], b, mask) when k >>> @shift == b,
    do: same_bucket(rest, b, mask ||| bit(k))

  defp same_bucket(rest, _b, mask), do: {mask, rest}

  # the bit of `k` in its mask, and the bits up to it
  defp bit(k), do: 1 <<< (k &&& @low)
  defp upto(k), do: (2 <<< (k &&& @low)) - 1

  defp add([], b, mask), do: [%{b => mask} | levels_above(b)]

  defp add([level | above], b, mask) do
    case level do
      %{^b => old} -> [%{level | b => old ||| mask} | above]
      _ -> [Map.put(level, b, mask) | add_bucket(above, b)]
    end
  end

  # the levels above one that has the bucket `b` alone
  defp levels_above(0), do: []
  defp levels_above(b), do: [%{(b >>> @shift) => bit(b)} | levels_above(b >>> @shift)]

  defp add_bucket([], 0), do: []
  # (the level below was the last one, with the bucket 0)
  defp add_bucket([], b), do: add([%{0 => 1}], b >>> @shift, bit(b))
  defp add_bucket(above, b), do: add(above, b >>> @shift, bit(b))

  defp remove([], _b, _mask), do: []

  defp remove([level | above] = idx, b, mask) do
    case level do
      %{^b => old} when (old &&& bnot(mask)) != 0 ->
        [%{level | b => old &&& bnot(mask)} | above]

      %{^b => _} when map_size(level) == 1 ->
        []

      %{^b => _} ->
        [Map.delete(level, b) | remove(above, b >>> @shift, bit(b))]

      _ ->
        idx
    end
  end

  @doc "Largest start <= k, or nil."
  def floor([], _k), do: nil
  def floor(idx, k), do: find(idx, k)

  # (above the last level: of its buckets there is only 0)
  defp find([], _k), do: 0

  defp find([level | above], k) do
    b = k >>> @shift

    case level do
      %{^b => mask} ->
        case mask &&& upto(k) do
          0 -> find_before(level, above, b)
          mask -> b <<< @shift ||| highest(mask)
        end

      _ ->
        find_before(level, above, b)
    end
  end

  # the last one in the buckets before `b`
  defp find_before(_level, _above, 0), do: nil
  defp find_before(level, above, b), do: last_of(level, find(above, b - 1))

  defp last_of(_level, nil), do: nil
  defp last_of(level, b), do: b <<< @shift ||| highest(:erlang.map_get(b, level))

  # the number of the highest bit
  defp highest(mask) when mask >= 0x10000, do: 16 + highest8(mask >>> 16)
  defp highest(mask), do: highest8(mask)
  defp highest8(mask) when mask >= 0x100, do: 8 + highest4(mask >>> 8)
  defp highest8(mask), do: highest4(mask)
  defp highest4(mask) when mask >= 0x10, do: 4 + highest2(mask >>> 4)
  defp highest4(mask), do: highest2(mask)
  defp highest2(mask) when mask >= 8, do: 3
  defp highest2(mask) when mask >= 4, do: 2
  defp highest2(mask) when mask >= 2, do: 1
  defp highest2(_mask), do: 0

  @doc "Smallest start, or nil."
  def min([]), do: nil
  def min(idx), do: smallest(idx)

  defp smallest([]), do: 0

  defp smallest([level | above]) do
    b = smallest(above)
    mask = :erlang.map_get(b, level)
    b <<< @shift ||| highest(mask &&& -mask)
  end

  defp largest([]), do: 0
  defp largest([level | above]), do: last_of(level, largest(above))

  @doc """
  Folds over the starts in descending order, beginning with the largest start
  <= `upper` (`nil` = from the largest). `fun` returns {:cont, acc} | {:halt, acc}.
  """
  def fold_desc([], _upper, acc, _fun), do: acc

  def fold_desc([level | above] = idx, upper, acc, fun) do
    case if(upper == nil, do: largest(idx), else: find(idx, upper)) do
      nil ->
        acc

      k ->
        b = k >>> @shift
        fold_buckets(level, above, b, :erlang.map_get(b, level) &&& upto(k), acc, fun)
    end
  end

  defp fold_buckets(level, above, b, mask, acc, fun) do
    case fold_mask(mask, b <<< @shift, acc, fun) do
      {:halt, acc} ->
        acc

      {:cont, acc} when b == 0 ->
        acc

      {:cont, acc} ->
        case find(above, b - 1) do
          nil -> acc
          b -> fold_buckets(level, above, b, :erlang.map_get(b, level), acc, fun)
        end
    end
  end

  defp fold_mask(0, _first, acc, _fun), do: {:cont, acc}

  defp fold_mask(mask, first, acc, fun) do
    n = highest(mask)

    case fun.(first + n, acc) do
      {:cont, acc} -> fold_mask(mask - (1 <<< n), first, acc, fun)
      halt -> halt
    end
  end

  @doc "All starts, ascending."
  def to_list(idx), do: fold_desc(idx, nil, [], fn k, acc -> {:cont, [k | acc]} end)
end
