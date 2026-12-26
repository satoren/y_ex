defmodule Yex.Pure.Revert do
  @moduledoc false
  # Undoes what changed from `old` to `new` in `current`, a later state of the document
  # that may hold other changes too: the structs added since `old` are deleted again and
  # those deleted since are recreated, as an undo manager's stack item would be
  # (Yex.Pure.Undo). Undo keeps deleted content from the garbage collection while an
  # item may still be undone; here `old` still has it, so it is put back first.
  import Yex.Pure.Item
  alias Yex.Pure.{Changes, Content, Store, Txn, Undo}

  def revert(current, old, new, origin) do
    ds = Changes.deleted_since(old, new)

    insertions =
      for {c, k} <- new.sv,
          from = Map.get(old.sv, c, 0),
          k > from,
          into: %{},
          do: {c, [{from, k - from}]}

    if ds == %{} and insertions == %{} do
      {false, current}
    else
      s = restore(current, old, ds)
      scope = for {{:root, _} = bid, _} <- s.branches, into: MapSet.new(), do: bid

      s = Txn.begin(s, origin, make_ref())
      {performed, s} = Undo.process_item(s, scope, %{insertions: insertions, deletions: ds})
      s = Txn.commit(s)

      # what was put back and stayed deleted goes again
      s = if s.skip_gc, do: s, else: Store.gc_ds(s, ds)
      {performed, s}
    end
  end

  # the structs deleted since `old`, cut where `old`'s are and with the content and links
  # they had there
  defp restore(s, old, ds) do
    cuts =
      for {c, ranges} <- ds,
          {k, l} <- ranges,
          cut <-
            [{c, k}, {c, k + l}] ++
              for({_, ok} <- Store.client_structs_between(old, c, k, k + l), do: {c, ok}),
          do: cut

    s = Enum.reduce(cuts, s, fn {c, k}, s -> cut(s, c, k) end)

    for {c, ranges} <- ds, {k, l} <- ranges, reduce: s do
      s -> restore_range(s, old, c, k, k + l)
    end
  end

  defp cut(s, c, k) do
    case Store.find_start(s, {c, k}) do
      {_, ^k} -> s
      nil -> s
      {_, sk} = id -> s |> Store.split_item(Store.item(s, id), k - sk) |> elem(0)
    end
  end

  defp restore_range(s, _old, _c, k, stop) when k >= stop, do: s

  defp restore_range(s, old, c, k, stop) do
    case Store.find_start(s, {c, k}) do
      {_, ^k} = id ->
        it = Store.item(s, id)
        s = if itm(it, :content) in [{:deleted}, {:gc}], do: put_old(s, old, it), else: s
        restore_range(s, old, c, k + itm(it, :len), stop)

      _ ->
        s
    end
  end

  defp put_old(s, old, itm(id: {c, k}, len: len) = it) do
    with {_, ok} = oid <- Store.find_start(old, {c, k}),
         itm(content: oc, len: olen) = o when oc not in [{:deleted}, {:gc}] <-
           Store.item(old, oid) do
      {_, rest} = if k > ok, do: Content.split(oc, k - ok), else: {nil, oc}
      {content, _} = if len < olen - (k - ok), do: Content.split(rest, len), else: {rest, nil}
      it = itm(it, content: content, ulen: Content.ulen(content))

      # a struct inside a deleted type lost its place to the garbage collection too
      it =
        if itm(it, :parent) == nil and k == ok and len == olen,
          do:
            itm(it,
              parent: itm(o, :parent),
              parent_sub: itm(o, :parent_sub),
              left: itm(o, :left),
              right: itm(o, :right),
              origin: itm(o, :origin),
              right_origin: itm(o, :right_origin)
            ),
          else: it

      s = Store.put_item(s, it)

      case content do
        {:type, _, _} ->
          bid = {:item, {c, k}}

          case old.branches do
            %{^bid => b} -> %{s | branches: Map.put(s.branches, bid, b)}
            _ -> s
          end

        _ ->
          s
      end
    else
      _ -> s
    end
  end
end
