defmodule Yex.Pure.Revert do
  @moduledoc false
  # A change between two states of a document as an undo manager's stack item
  # (Yex.Pure.Undo): the clock ranges it added and deleted, plus the structs it deleted
  # as they were before (`saved`), since the garbage collection takes their content from
  # the document at commit while an undo manager marks them to keep. Undoing it in a later
  # state puts that back first, then runs the undo manager's stack item processing.
  import Yex.Pure.Item
  alias Yex.Pure.{Changes, Content, Store, Txn, Undo}

  @doc """
  The change from `old` to `new`: `%{insertions: ds, deletions: ds, saved: saved}`, nil
  when nothing changed. With `scope` (branch ids), also nil when no type under it changed.
  """
  def capture(old, new, scope \\ nil) do
    deletions = Changes.deleted_since(old, new)

    insertions =
      for {c, k} <- new.sv,
          from = Map.get(old.sv, c, 0),
          k > from,
          into: %{},
          do: {c, [{from, k - from}]}

    cond do
      deletions == %{} and insertions == %{} -> nil
      scope != nil and not in_scope?(old, new, scope) -> nil
      true -> %{insertions: insertions, deletions: deletions, saved: save(old, deletions)}
    end
  end

  defp in_scope?(old, new, scope) do
    case Changes.view(old, new) do
      nil -> false
      s -> Enum.any?(Undo.changed_types(s), &MapSet.member?(scope, &1))
    end
  end

  # the structs of `old` in the deleted ranges, cut to them, and the branches of types
  # among them
  def save(old, ds, keep? \\ fn _ -> true end) do
    for {c, ranges} <- ds,
        {k, l} <- ranges,
        {_, ok} = oid <- structs_between(old, c, k, k + l),
        it = Store.item(old, oid),
        itm(it, :content) not in [{:deleted}, {:gc}],
        keep?.(it),
        reduce: %{items: %{}, branches: %{}} do
      acc ->
        olen = itm(it, :len)
        from = max(k, ok)
        to = min(k + l, ok + olen)

        content =
          case itm(it, :content) do
            c when from == ok and to == ok + olen -> c
            c -> c |> Content.split(from - ok) |> elem(1) |> Content.split(to - from) |> elem(0)
          end
          |> Content.own()

        it = itm(it, id: {c, from}, len: to - from, content: content)
        it = if match?({:item, _}, itm(it, :parent)), do: keep_links(old, ds, it), else: it
        acc = %{acc | items: Map.put(acc.items, {c, from}, it)}

        case {content, Map.get(old.branches, {:item, {c, from}})} do
          {{:type, _, _}, b} when b != nil ->
            %{acc | branches: Map.put(acc.branches, {:item, {c, from}}, b)}

          _ ->
            acc
        end
    end
  end

  # A struct inside a type that goes with it: the garbage collection takes the structs
  # deleted there before out of the list, so link past them, for the redone struct to find
  # its neighbours (Yex.Pure.Undo).
  defp keep_links(s, ds, itm(left: left, right: right) = it) do
    itm(it, left: past_deleted(s, ds, left, :left), right: past_deleted(s, ds, right, :right))
  end

  defp past_deleted(_s, _ds, nil, _dir), do: nil

  defp past_deleted(s, ds, id, dir) do
    it = Store.get_item(s, id)

    if it != nil and itm(it, :deleted) and itm(it, :content) != {:gc} and
         not Store.ds_contains?(ds, id),
       do: past_deleted(s, ds, side(it, dir), dir),
       else: id
  end

  # a delete set range usually starts at a struct (not inside one): walk from it without the index
  defp structs_between(s, c, k, stop) do
    case walk(s.items, c, k, stop, []) do
      :inside -> Store.client_structs_between(s, c, k, stop)
      ids -> ids
    end
  end

  defp walk(_items, _c, k, stop, acc) when k >= stop, do: :lists.reverse(acc)

  defp walk(items, c, k, stop, acc) do
    case items do
      %{{^c, ^k} => it} -> walk(items, c, k + itm(it, :len), stop, [{c, k} | acc])
      _ -> :inside
    end
  end

  @doc "Merges two captured changes, the later second."
  def merge(a, b) do
    %{
      insertions: merge_ds(a.insertions, b.insertions),
      deletions: merge_ds(a.deletions, b.deletions),
      saved: %{
        items: Map.merge(a.saved.items, b.saved.items),
        branches: Map.merge(a.saved.branches, b.saved.branches)
      }
    }
  end

  defp merge_ds(a, b), do: Map.merge(a, b, fn _, x, y -> x ++ y end) |> Store.normalize_ds()

  @doc """
  Undoes `item` in `s` for the types under `scope` (all roots when nil) in a transaction
  with `origin`; `s1` and `s2` are the other items of its stack and of the opposite one.
  Returns `{performed?, s}`.
  """
  def undo_item(s, item, origin, scope \\ nil, s1 \\ [], s2 \\ []) do
    s = restore(s, item.saved, item.deletions)
    scope = scope || for {{:root, _} = bid, _} <- s.branches, into: MapSet.new(), do: bid
    s = Txn.begin(s, origin, make_ref())

    {performed, s} =
      Undo.process_item(s, scope, Map.take(item, [:insertions, :deletions]), s1, s2)

    s = Txn.commit(s)

    {performed, collect(s, item.deletions)}
  end

  @doc "What restore/3 put back and stayed deleted goes again."
  def collect(%{skip_gc: true} = s, ds), do: collect_orphans(s, ds)
  def collect(s, ds), do: s |> Store.gc_ds(ds) |> collect_orphans(ds)

  # A type is collected with what its links lead to, but these can miss a struct put back
  # beside one that was not (deleted earlier, it was not saved): without its type it goes too.
  defp collect_orphans(s, ds) do
    orphans =
      for {c, ranges} <- ds,
          {k, l} <- ranges,
          id <- Store.client_structs_between(s, c, k, k + l),
          itm(parent: {:item, _} = parent, deleted: true) <- [Store.item(s, id)],
          not is_map_key(s.branches, parent),
          do: id

    # (each may be a type with others in it)
    if orphans == [],
      do: s,
      else:
        orphans
        |> Enum.reduce(s, &Store.gc_item(&2, Store.item(&2, &1), true))
        |> collect_orphans(ds)
  end

  def revert(current, old, new, origin) do
    case capture(old, new) do
      nil -> {false, current}
      item -> undo_item(current, item, origin)
    end
  end

  # The document may have merged or split the deleted structs since they were saved: a
  # struct gets the content of the saved pieces it covers. Where two of those pieces cannot
  # merge (a string and a format, once both deleted, merge as plain deletions), it is cut
  # in two, as the structs of a document that kept the content would be.
  def restore(s, saved, ds) do
    s =
      for {c, ranges} <- ds, {k, l} <- ranges, at <- [k, k + l], reduce: s do
        s -> Store.cut(s, c, at)
      end

    by_client = saved.items |> Map.values() |> Enum.group_by(fn o -> elem(itm(o, :id), 0) end)

    s =
      Enum.reduce(ds, s, fn {c, ranges}, s ->
        saved = by_client |> Map.get(c, []) |> Enum.sort_by(&itm(&1, :id))
        restore_ranges(s, Enum.sort(ranges), saved, c)
      end)

    s =
      if Enum.any?(saved.branches, &match?({_, %{fmt: true}}, &1)),
        do: Store.note_formats(s),
        else: s

    s =
      for {bid, %{kind: :weak_link}} <- saved.branches,
          not is_map_key(s.branches, bid),
          reduce: s,
          do: (s -> Store.note_weak(s, :weak_link, bid))

    # a deleted type lost its branch to the garbage collection too
    %{s | branches: Map.merge(saved.branches, s.branches)}
  end

  # The ranges and the saved structs are both in clock order: what is behind is dropped on
  # the way, so that a deletion in many pieces is one pass over them.
  defp restore_ranges(s, ranges, saved, _c) when ranges == [] or saved == [], do: s

  defp restore_ranges(s, [{k, l} | ranges], saved, c) do
    saved = past(saved, k)
    s = if starts_before?(saved, k + l), do: restore_range(s, saved, c, k, k + l), else: s
    restore_ranges(s, ranges, saved, c)
  end

  defp past([itm(id: {_, k}, len: len) | rest], from) when k + len <= from, do: past(rest, from)
  defp past(saved, _from), do: saved

  defp starts_before?([itm(id: {_, k}) | _], stop), do: k < stop
  defp starts_before?([], _stop), do: false

  defp restore_range(s, _saved, _c, k, stop) when k >= stop, do: s

  defp restore_range(s, saved, c, k, stop) do
    case Store.find_start(s, {c, k}) do
      {_, ^k} = id ->
        saved = past(saved, k)
        it = Store.item(s, id)
        collected? = itm(it, :content) in [{:deleted}, {:gc}]
        ps = if collected?, do: pieces(saved, k, k + itm(it, :len)), else: []
        {s, next} = restore_struct(s, c, it, ps)
        restore_range(s, saved, c, next, stop)

      _ ->
        s
    end
  end

  # puts the saved pieces `ps` back over a collected struct; returns where to go on
  defp restore_struct(s, _c, itm(id: {_, k}, len: len), []), do: {s, k + len}

  defp restore_struct(s, c, itm(id: {_, k}, len: len) = it, [{pk, _, _} | _] = ps) do
    # restore up to the first piece that cannot join the one before
    {group, rest} = take_mergeable(ps, itm(it, :content) == {:gc})

    {gstart, gstop} =
      {elem(hd(group), 0), elem(List.last(group), 0) + Content.len(elem(List.last(group), 1))}

    s = if pk > k, do: Store.cut(s, c, pk), else: s
    s = if gstop < k + len, do: Store.cut(s, c, gstop), else: s
    s = put_saved(s, Store.item(s, {c, gstart}), group)
    next = if rest == [], do: k + len, else: gstop
    {s, max(next, gstart + 1)}
  end

  # the saved content over [from, to): {start, content, saved item} slices in clock order
  defp pieces(saved, from, to) do
    for o <- Enum.take_while(saved, fn itm(id: {_, k}) -> k < to end),
        {_, ok} = itm(o, :id),
        olen = itm(o, :len),
        ok + olen > from do
      a = max(from, ok)
      b = min(to, ok + olen)
      content = itm(o, :content)
      content = if a > ok, do: content |> Content.split(a - ok) |> elem(1), else: content
      content = if b < ok + olen, do: content |> Content.split(b - a) |> elem(0), else: content
      content = Content.own(content)
      {a, content, o}
    end
  end

  defp take_mergeable([first | rest], gc?), do: take_mergeable(rest, [first], gc?)

  defp take_mergeable([{_, c, o} = p | rest], [{_, pc, po} | _] = acc, gc?) do
    if joins?(po, pc, o, c, gc?),
      do: take_mergeable(rest, [p | acc], gc?),
      else: {Enum.reverse(acc), [p | rest]}
  end

  defp take_mergeable([], acc, _gc?), do: {Enum.reverse(acc), []}

  # A deleted struct still in its list merged under the same conditions as with its
  # content, but for the content. Inside a deleted type the garbage collection dropped the
  # links and merges anything: there the saved links decide.
  defp joins?(o, oc, o, c, _gc?), do: Content.mergeable?(oc, c)
  defp joins?(_l, lc, _r, rc, false), do: Content.mergeable?(lc, rc)

  defp joins?(l, lc, r, rc, true) do
    itm(r, :origin) == Store.last_id(l) and itm(l, :right) == itm(r, :id) and
      itm(l, :right_origin) == itm(r, :right_origin) and itm(l, :parent) == itm(r, :parent) and
      itm(l, :parent_sub) == itm(r, :parent_sub) and Content.mergeable?(lc, rc)
  end

  defp put_saved(s, itm(id: {c, k}, len: len) = it, group) do
    content =
      group |> Enum.map(&elem(&1, 1)) |> Enum.reduce(fn c, acc -> Content.merge(acc, c) end)

    if Content.len(content) != len do
      s
    else
      it = itm(it, content: content)

      # a struct inside a deleted type lost its place to the garbage collection too
      it =
        if itm(it, :parent) == nil do
          {fk, _, first} = hd(group)
          {lk, lc, last} = List.last(group)
          {_, fok} = itm(first, :id)
          {_, lok} = itm(last, :id)

          itm(it,
            parent: itm(first, :parent),
            parent_sub: itm(first, :parent_sub),
            left: if(fk == fok, do: itm(first, :left), else: Store.find_start(s, {c, k - 1})),
            right:
              if(lk + Content.len(lc) == lok + itm(last, :len),
                do: itm(last, :right),
                else: Store.find_start(s, {c, k + len})
              ),
            origin: if(fk == fok, do: itm(first, :origin), else: {c, k - 1}),
            right_origin: itm(last, :right_origin)
          )
        else
          it
        end

      Store.put_item(s, it)
    end
  end
end
