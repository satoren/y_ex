defmodule Yex.Pure.ClockIndex do
  @moduledoc false
  # Ordered set of the struct start clocks of one client, tuned for how a CRDT
  # store grows: starts arrive mostly in ascending order and the main query is
  # "which struct contains this clock" (the largest start <= clock).
  #
  # Starts are grouped in buckets of 64 clocks: a map from bucket to its starts
  # (descending list), plus a gb_tree of the non-empty buckets for predecessor
  # search. Appending a start is a list prepend; the tree changes only when a
  # bucket becomes non-empty or empty, so it sees far fewer rebalances than a
  # tree holding every start.

  import Bitwise

  @shift 6

  @type t :: {:gb_trees.tree(), %{non_neg_integer() => [non_neg_integer()]}}

  def new, do: {:gb_trees.empty(), %{}}

  @doc "Builds an index from its bucket map (`%{bucket => starts descending}`)."
  def from_buckets(buckets) do
    tree =
      buckets |> Map.keys() |> Enum.map(&{-&1, true}) |> Enum.sort() |> :gb_trees.from_orddict()

    {tree, buckets}
  end

  @doc "Adds a start known to be absent."
  def insert({tree, buckets}, k) do
    b = k >>> @shift

    case buckets do
      # the usual: past the bucket's largest start
      %{^b => [h | _] = list} when k > h -> {tree, %{buckets | b => [k | list]}}
      %{^b => list} -> {tree, %{buckets | b => insert_desc(list, k)}}
      _ -> {:gb_trees.insert(-b, true, tree), Map.put(buckets, b, [k])}
    end
  end

  @doc "Adds starts past all that it has, the largest first."
  def append(idx, starts), do: starts |> :lists.reverse() |> append_up(idx)

  defp append_up([], idx), do: idx

  defp append_up([k | rest], {tree, buckets}) do
    b = k >>> @shift
    {list, rest} = same_bucket(rest, (b + 1) <<< @shift, [k])

    case buckets do
      %{^b => old} -> append_up(rest, {tree, %{buckets | b => list ++ old}})
      _ -> append_up(rest, {:gb_trees.insert(-b, true, tree), Map.put(buckets, b, list)})
    end
  end

  defp same_bucket([k | rest], stop, list) when k < stop, do: same_bucket(rest, stop, [k | list])
  defp same_bucket(rest, _stop, list), do: {list, rest}

  defp insert_desc([h | _] = l, k) when k > h, do: [k | l]
  defp insert_desc([k | _] = l, k), do: l
  defp insert_desc([h | t], k), do: [h | insert_desc(t, k)]
  defp insert_desc([], k), do: [k]

  def delete({tree, buckets} = idx, k) do
    b = k >>> @shift

    case buckets do
      %{^b => list} ->
        case List.delete(list, k) do
          [] -> {:gb_trees.delete_any(-b, tree), Map.delete(buckets, b)}
          l -> {tree, Map.put(buckets, b, l)}
        end

      _ ->
        idx
    end
  end

  @doc "delete/2 for many starts, the largest first."
  def delete_all(idx, []), do: idx

  def delete_all({tree, buckets} = idx, [k | _] = starts) do
    b = k >>> @shift
    {gone, rest} = Enum.split_while(starts, &(&1 >>> @shift == b))

    case buckets do
      %{^b => list} ->
        case without(list, gone) do
          [] -> delete_all({:gb_trees.delete_any(-b, tree), Map.delete(buckets, b)}, rest)
          left -> delete_all({tree, %{buckets | b => left}}, rest)
        end

      _ ->
        delete_all(idx, rest)
    end
  end

  # (both descending)
  defp without([k | list], [k | gone]), do: without(list, gone)
  defp without([h | list], [k | _] = gone) when h > k, do: [h | without(list, gone)]
  defp without(list, [_ | gone]), do: without(list, gone)
  defp without(list, []), do: list

  @doc "Largest start <= k, or nil."
  def floor({tree, buckets}, k) do
    b = k >>> @shift

    found =
      case buckets do
        %{^b => list} -> first_le(list, k)
        _ -> nil
      end

    found || prev_bucket_max(tree, buckets, b)
  end

  defp first_le([h | _], k) when h <= k, do: h
  defp first_le([_ | t], k), do: first_le(t, k)
  defp first_le([], _k), do: nil

  defp prev_bucket_max(_tree, _buckets, 0), do: nil

  defp prev_bucket_max(tree, buckets, b) do
    case :gb_trees.next(:gb_trees.iterator_from(-(b - 1), tree)) do
      {negb, _, _} -> hd(Map.fetch!(buckets, -negb))
      :none -> nil
    end
  end

  @doc "Smallest start, or nil."
  def min({tree, buckets}) do
    if :gb_trees.is_empty(tree) do
      nil
    else
      {negb, _} = :gb_trees.largest(tree)
      List.last(Map.fetch!(buckets, -negb))
    end
  end

  @doc """
  Folds over the starts in descending order, beginning with the largest start
  <= `upper` (`nil` = from the largest). `fun` returns {:cont, acc} | {:halt, acc}.
  """
  def fold_desc({tree, buckets}, upper, acc, fun) do
    iter =
      if upper == nil,
        do: :gb_trees.iterator(tree),
        else: :gb_trees.iterator_from(-(upper >>> @shift), tree)

    walk(:gb_trees.next(iter), buckets, upper, acc, fun)
  end

  defp walk(:none, _buckets, _upper, acc, _fun), do: acc

  defp walk({negb, _, iter}, buckets, upper, acc, fun) do
    list = Map.fetch!(buckets, -negb)
    list = if upper == nil, do: list, else: drop_above(list, upper)

    case fold_list(list, acc, fun) do
      {:halt, acc} -> acc
      {:cont, acc} -> walk(:gb_trees.next(iter), buckets, nil, acc, fun)
    end
  end

  defp drop_above([k | t], upper) when k > upper, do: drop_above(t, upper)
  defp drop_above(list, _upper), do: list

  defp fold_list([], acc, _fun), do: {:cont, acc}

  defp fold_list([k | t], acc, fun) do
    case fun.(k, acc) do
      {:cont, acc} -> fold_list(t, acc, fun)
      halt -> halt
    end
  end

  @doc "All starts, ascending."
  def to_list(idx), do: fold_desc(idx, nil, [], fn k, acc -> {:cont, [k | acc]} end)
end
