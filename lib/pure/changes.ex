defmodule Yex.Pure.Changes do
  @moduledoc false
  # What changed between two states of a document, `new` made from `old` by any number of
  # transactions: the store of `new` with the bookkeeping a transaction from `old` to `new`
  # would have had at its commit (Yex.Pure.Txn), so that Yex.Pure.Events builds the events
  # of it, and the update holding it.
  #
  # Commit merges structs and garbage collects deleted content, so `new` lacks the borders
  # and contents that bookkeeping refers to. The view puts them back: its structs are cut
  # where `old` ended for each client and where the deletions since `old` start and end
  # (and at `old`'s structs inside those), and a struct deleted since `old` gets back the
  # content it had there.
  import Yex.Pure.Item
  alias Yex.Pure.{Content, Store, Update}

  @doc "The deletions in `new` that `old` lacks: a normalized delete set."
  def deleted_since(%{dsx: {ds, opend}} = old, %{dsx: {ds2, npend}} = new) do
    # Usually `new` still holds `old`'s folded set and has only added pending deletions
    # in front of `old`'s: those are the new ones (every path notes a struct once, when
    # it becomes deleted), without folding thousands of ranges twice.
    extra = length(npend) - length(opend)

    # (== returns at once for the same term)
    if extra >= 0 and ds == ds2 and Enum.drop(npend, extra) == opend do
      npend
      |> Enum.take(extra)
      |> Enum.group_by(&elem(&1, 0), fn {_, k, l} -> {k, l} end)
      |> Map.new(fn {c, ranges} -> {c, Store.merge_ranges(ranges)} end)
    else
      deleted_since_full(old, new)
    end
  end

  @doc false
  def deleted_since_full(old, new) do
    old_ds = Store.ds_from_store(old)

    new
    |> Store.ds_from_store()
    |> Enum.flat_map(fn {c, ranges} ->
      case subtract(ranges, Map.get(old_ds, c, [])) do
        [] -> []
        left -> [{c, left}]
      end
    end)
    |> Map.new()
  end

  # sorted, merged range lists
  defp subtract(ranges, []), do: ranges
  defp subtract([], _), do: []

  defp subtract([{k, l} | rest], [{ok, ol} | orest] = old) do
    stop = k + l
    ostop = ok + ol

    cond do
      ostop <= k ->
        subtract([{k, l} | rest], orest)

      stop <= ok ->
        [{k, l} | subtract(rest, old)]

      true ->
        before = if k < ok, do: [{k, ok - k}], else: []
        after_ = if stop > ostop, do: [{ostop, stop - ostop}], else: []
        before ++ subtract(after_ ++ rest, old)
    end
  end

  @doc "The update from `old` to `new` (v1), nil when nothing changed."
  def update(old, new) do
    before = Store.public_sv(old)
    ds = deleted_since(old, new)

    if ds == %{} and Store.public_sv(new) == before and new.sv == old.sv,
      do: nil,
      else: Update.encode_txn_update(new, before, ds)
  end

  @doc "`new`'s store as it was at the commit of a transaction from `old`, nil without changes."
  def view(old, new) do
    before = Store.public_sv(old)
    ds = deleted_since(old, new)
    added = for {c, k} <- new.sv, k > Map.get(before, c, 0), do: {c, Map.get(before, c, 0)}

    if ds == %{} and added == [] do
      nil
    else
      cuts =
        added ++
          for {c, ranges} <- ds,
              {k, l} <- ranges,
              cut <- [{c, k}, {c, k + l} | old_starts(old, c, k, k + l)],
              do: cut

      s = Enum.reduce(cuts, %{new | txn: nil}, fn {c, k}, s -> cut(s, c, k) end)
      s = restore(s, old, ds)

      t = %{
        origin: nil,
        before_state: before,
        before_sv: old.sv,
        ds: ds,
        changed: changed(s, before, ds),
        marks0: old.marks,
        merge: [],
        local: false
      }

      %{s | txn: t}
    end
  end

  # starts of old's structs inside [from, to)
  defp old_starts(old, c, from, to) do
    for {_, k} <- Store.client_structs_between(old, c, from, to), k > from, do: {c, k}
  end

  # makes a struct start at `{c, k}`, when one holds it
  defp cut(s, c, k) do
    case Store.find_start(s, {c, k}) do
      {_, ^k} -> s
      nil -> s
      {_, sk} = id -> s |> Store.split_item(Store.item(s, id), k - sk) |> elem(0)
    end
  end

  # what commit's garbage collection took from the structs deleted since `old`
  defp restore(s, old, ds) do
    for {c, ranges} <- ds, {k, l} <- ranges, reduce: s do
      s -> restore_range(s, old, c, k, k + l)
    end
  end

  defp restore_range(s, _old, _c, k, stop) when k >= stop, do: s

  defp restore_range(s, old, c, k, stop) do
    case Store.find_start(s, {c, k}) do
      {_, ^k} = id ->
        itm(len: len, content: content) = it = Store.item(s, id)
        s = if content == {:deleted}, do: put_old_content(s, old, it), else: s
        restore_range(s, old, c, k + len, stop)

      _ ->
        s
    end
  end

  defp put_old_content(s, old, itm(id: {c, k}, len: len) = it) do
    with {_, ok} = oid <- Store.find_start(old, {c, k}),
         itm(content: oc, len: olen) when oc not in [{:deleted}, {:gc}] <- Store.item(old, oid) do
      {_, rest} = if k > ok, do: Content.split(oc, k - ok), else: {nil, oc}
      {content, _} = if len < olen - (k - ok), do: Content.split(rest, len), else: {rest, nil}
      s = Store.put_item(s, itm(it, content: content, ulen: Content.ulen(content)))

      # a deleted type lost its branch to the garbage collection too
      case content do
        {:type, _, _} ->
          bid = {:item, {c, k}}

          case old.branches do
            %{^bid => b} when not is_map_key(s.branches, bid) ->
              %{s | branches: Map.put(s.branches, bid, b)}

            _ ->
              s
          end

        _ ->
          s
      end
    else
      _ -> s
    end
  end

  # the types whose own content changed, with the keys that did (nil for the list), as
  # Store.add_changed/3 records them
  defp changed(s, before, ds) do
    added =
      for {c, clock} <- s.sv,
          from = Map.get(before, c, 0),
          clock > from,
          id <- Store.client_structs_from(s, c, from),
          do: id

    deleted =
      for {c, ranges} <- ds,
          {k, l} <- ranges,
          id <- Store.client_structs_between(s, c, k, k + l),
          do: id

    Enum.reduce(added ++ deleted, %{}, fn id, acc ->
      case Store.item(s, id) do
        itm(parent: p, parent_sub: sub) when p != nil ->
          if created_here?(s, before, p),
            do: acc,
            else: Map.update(acc, p, MapSet.new([sub]), &MapSet.put(&1, sub))

        _ ->
          acc
      end
    end)
  end

  defp created_here?(s, before, parent) do
    case Store.branch(s, parent) do
      %{item: {c, k} = pid} ->
        k >= Map.get(before, c, 0) or
          case Store.find_start(s, pid) do
            nil -> false
            start -> itm(Store.item(s, start), :deleted)
          end

      _ ->
        false
    end
  end
end
