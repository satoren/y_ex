defmodule Yex.Pure.Events do
  @moduledoc false
  # Builds shared type events at commit (port of Yjs YEvent / YTextEvent) and posts
  # them for the observe / observe_deep subscriptions.
  import Yex.Pure.Item
  alias Yex.Pure.{Store, Types, Text, Content, Txn, Weak}

  def emit(%{subs: subs} = s) when map_size(subs) == 0, do: s

  def emit(%{txn: t} = s) do
    observers = Txn.subs_of(s, &Enum.member?([:observe, :observe_deep], &1.kind))

    if observers == [] or map_size(t.changed) == 0 do
      s
    else
      do_emit(s, t, observers)
    end
  end

  defp do_emit(s, t, observers) do
    {shallow, deep} = Enum.split_with(observers, &(&1.kind == :observe))
    s = %{s | txn: for_events(s, t)}
    t = s.txn
    links = Weak.referring(s)
    changed = changed(s, t, links)

    s
    |> emit_shallow(t, changed, shallow)
    |> emit_deep(t, changed, links, deep)
  end

  # the types that changed, and the weak links to what did
  defp changed(s, t, links) do
    types = Enum.filter(t.changed, fn {bid, _} -> Types.alive?(s, bid) end)

    linked =
      for {link, type, key, source} <- links,
          %{^type => keys} <- [t.changed],
          key in keys,
          not Store.created_here?(s, t.before_state, link),
          key != nil or Weak.any_in_range?(s, source, &touched?(t, &1, &2, &3)),
          do: {link, MapSet.new()}

    types ++ linked
  end

  # whether the units from..to-1 of `it` hold something added or deleted
  defp touched?(t, itm(id: {c, k}), from, to),
    do: k + to > Map.get(t.before_state, c, 0) or Store.ds_covers?(t.deleted, {c, k + from})

  # only for building the events: which structs of which type this transaction touched, and
  # what it deleted
  defp for_events(s, t),
    do: Map.merge(t, %{touched: touched(s, t), deleted: Store.ds_lookup(t.ds)})

  @doc false
  # The events of the transaction in `s.txn` (Yex.Pure.Changes builds one from two
  # documents) for `bid` alone, nil when it did not change, and for `bid` and everything
  # in it, nil when none of that changed. Returns {shallow, deep}.
  def type_events(%{txn: t} = s, doc, bid) do
    s = %{s | txn: for_events(s, t)}
    t = s.txn
    links = Weak.referring(s)
    changed = changed(s, t, links)

    shallow =
      case List.keyfind(changed, bid, 0) do
        {^bid, keys} -> s |> build_event(t, doc, bid, keys, bid) |> elem(0)
        nil -> nil
      end

    # in the order Events.emit/1 gives them
    entries = Enum.reverse(for {b, keys} <- changed, bid in ancestors(s, b, links), do: {b, keys})

    deep =
      if entries != [] and Types.alive?(s, bid) do
        {events, _s} =
          Enum.map_reduce(entries, s, fn {b, keys}, s -> build_event(s, t, doc, b, keys, bid) end)

        Enum.sort_by(events, &length(&1.path))
      end

    {shallow, deep}
  end

  defp emit_shallow(s, t, changed, observers) do
    for {bid, keys} <- changed, sub <- observers, sub.target == bid, reduce: s do
      s ->
        {event, s} = build_event(s, t, sub.doc, bid, keys, bid)
        Txn.post(s, sub, event, t.origin)
    end
  end

  # every changed type notifies all its ancestors (including itself)
  defp emit_deep(s, _t, _changed, _links, []), do: s

  defp emit_deep(s, t, changed, links, observers) do
    by_target =
      Enum.reduce(changed, %{}, fn {bid, keys}, acc ->
        s
        |> ancestors(bid, links)
        |> Enum.reduce(acc, fn anc, acc ->
          Map.update(acc, anc, [{bid, keys}], &[{bid, keys} | &1])
        end)
      end)

    Enum.reduce(observers, s, fn %{target: target} = sub, s ->
      case by_target do
        %{^target => entries} -> post_deep(s, t, sub, entries)
        _ -> s
      end
    end)
  end

  defp post_deep(s, t, sub, entries) do
    if Types.alive?(s, sub.target) do
      {events, s} =
        Enum.map_reduce(entries, s, fn {bid, keys}, s ->
          build_event(s, t, sub.doc, bid, keys, sub.target)
        end)

      Txn.post(s, sub, Enum.sort_by(events, &length(&1.path)), t.origin)
    else
      s
    end
  end

  # `bid` and what it is in. That includes the weak links to one of these, and what they are in.
  defp ancestors(s, bid, []), do: parents(s, bid)
  defp ancestors(s, bid, links), do: s |> with_links([bid], links, []) |> Enum.reverse()

  defp with_links(_s, [], _links, seen), do: seen

  defp with_links(s, [bid | rest], links, seen) do
    new = s |> parents(bid) |> Enum.take_while(&(&1 not in seen))
    referring = for {link, _, _, _} = l <- links, Enum.any?(new, &refers?(s, l, &1)), do: link
    with_links(s, referring ++ rest, links, Enum.reverse(new, seen))
  end

  defp refers?(_s, _link, {:root, _}), do: false

  defp refers?(s, {_, type, key, source}, {:item, id}) do
    case Store.get_item(s, id) do
      itm(parent: ^type, parent_sub: ^key) ->
        key != nil or Weak.any_in_range?(s, source, fn it, _, _ -> itm(it, :id) == id end)

      _ ->
        false
    end
  end

  defp parents(_s, {:root, _} = bid), do: [bid]

  defp parents(s, {:item, id} = bid) do
    case Store.get_item(s, id) do
      itm(parent: p) when p != nil -> [bid | parents(s, p)]
      _ -> [bid]
    end
  end

  # Path from `from` (ancestor) to `bid`; the store may come back with new search markers.
  defp path(s, from, bid), do: path(s, from, bid, [])

  defp path(s, from, from, acc), do: {acc, s}
  defp path(s, _from, {:root, _}, acc), do: {acc, s}

  defp path(s, from, {:item, id}, acc) do
    itm(parent: parent, parent_sub: sub) = Store.item(s, id)
    {seg, s} = if sub != nil, do: {sub, s}, else: index_of(s, parent, id)
    path(s, from, parent, [seg | acc])
  end

  defp index_of(s, parent, id) do
    b = Store.branch(s, parent)

    # a text's markers count in the document's offset unit, a path in clocks
    if text?(b) do
      {count_until(s, b.start, id, 0), s}
    else
      # changes elsewhere in `parent` may have moved `id`: only then are old markers no use
      {index, _} = place(s, s.txn, parent, id, not changed?(s.txn, parent))
      {index, if(index > 0, do: Store.add_marker(s, parent, {index, id, nil}), else: s)}
    end
  end

  defp count_until(_s, nil, _id, acc), do: acc
  defp count_until(_s, id, id, acc), do: acc

  defp count_until(s, cur, id, acc) do
    it = Store.item(s, cur)
    count_until(s, itm(it, :right), id, acc + if(visible?(it), do: itm(it, :len), else: 0))
  end

  defp text?(%{kind: kind}), do: kind in [:text, :xml_text]
  defp visible?(it), do: not itm(it, :deleted) and Store.countable?(it)

  # ------------------------------------------------------------------ what changed, and where
  #
  # A delta describes a list from its first changed struct to its last: before that there
  # is one retain, after it nothing. So only that range is walked, plus the way to the
  # nearest search marker, which tells the index (and the formats) the range starts with.

  # %{type => MapSet of its list structs added or deleted by the transaction}
  # (nil: tests turn it off to compare with a walk over everything)
  defp touched(%{extra: %{full_events: true}}, _t), do: nil

  defp touched(s, t) do
    added =
      for {c, clock} <- s.sv,
          before = Map.get(t.before_state, c, 0),
          clock > before,
          id <- Store.client_structs_from(s, c, before),
          do: id

    deleted =
      for {c, ranges} <- t.ds,
          {k, len} <- ranges,
          id <- Store.client_structs_between(s, c, k, k + len),
          do: id

    Enum.reduce(deleted, Enum.reduce(added, %{}, &touch(s, &1, &2)), &touch(s, &1, &2))
  end

  defp touch(s, id, acc) do
    case Store.item(s, id) do
      itm(parent: p, parent_sub: nil) when p != nil ->
        Map.update(acc, p, MapSet.new([id]), &MapSet.put(&1, id))

      _ ->
        acc
    end
  end

  # Where the walk for the delta of `bid` starts and how many touched structs it has to
  # see: {id, index, formats, count}, count nil for a walk over everything.
  defp start(s, t, bid) do
    b = Store.branch(s, bid)

    # (no telling yet whether the markers of a root without a kind are to have formats)
    with true <- b.kind != :undefined,
         %{touched: %{^bid => ids}} <- t,
         [some | _] = Enum.take(ids, 1),
         {:ok, first} <- first_of(s, some, some, some, MapSet.delete(ids, some)) do
      {index, attrs} = place(s, t, bid, first, true)
      {first, index, attrs, MapSet.size(ids)}
    else
      %{touched: %{}} -> {nil, 0, %{}, 0}
      _ -> {b.start, 0, %{}, nil}
    end
  end

  # The first in list order of `some` and `rest`, stepping away from `some` both ways
  # until all of them were met.
  defp first_of(s, l, r, first, rest) do
    cond do
      MapSet.size(rest) == 0 ->
        {:ok, first}

      l == nil and r == nil ->
        :error

      true ->
        l = l && itm(Store.item(s, l), :left)
        r = r && itm(Store.item(s, r), :right)
        first = if l != nil and MapSet.member?(rest, l), do: l, else: first
        first_of(s, l, r, first, rest |> MapSet.delete(l) |> MapSet.delete(r))
    end
  end

  # Index of the struct `id`, up to which nothing (or, for a path, anything) changed, and
  # the formats in effect there. Steps left to a marker or the start of the list, and at
  # the same time right to a marker.
  defp place(s, t, bid, id, old?) do
    now = marker_map(Store.marks_list(s, bid))

    # markers of before the transaction still hold up to the first change (`old?`: `id` is not past it)
    old = if old? and s.marks != t.marks0, do: Map.get(t.marks0, bid, []), else: []
    left = Map.merge(marker_map(old), now)

    case left do
      %{^id => {index, attrs}} ->
        {index, attrs || %{}}

      _ ->
        place_near(s, text?(Store.branch(s, bid)), id, left, now)
    end
  end

  defp place_near(s, text?, id, left, now) do
    l = itm(Store.item(s, id), :left)

    case nearest(s, left, now, l, if(map_size(now) > 0, do: id)) do
      {:right, marked} ->
        %{^marked => {index, attrs}} = now
        {index - visible_size(s, text?, id, marked, 0), attrs || %{}}

      {:left, marked} ->
        {index, attrs} = Map.get(left, marked, {0, nil})
        {size, formats} = passed(s, text?, l, marked, 0, %{})
        {index + size, live_formats(Map.merge(attrs || %{}, formats))}
    end
  end

  defp changed?(%{touched: %{} = touched}, bid), do: is_map_key(touched, bid)
  defp changed?(_t, _bid), do: true

  defp marker_map(marks), do: Map.new(marks, fn {index, id, attrs} -> {id, {index, attrs}} end)

  # The nearest struct with a marker, looking both ways at once: `l` and what is left of it
  # (nil: the start of the list), or something right of `r`.
  defp nearest(_s, _left, _now, nil, _r), do: {:left, nil}
  defp nearest(_s, left, _now, l, _r) when is_map_key(left, l), do: {:left, l}

  defp nearest(s, left, now, l, r) do
    case right_of(s, r) do
      next when is_map_key(now, next) -> {:right, next}
      next -> nearest(s, left, now, itm(Store.item(s, l), :left), next)
    end
  end

  # gives up at a format: the ones before it are not those at the marker
  defp right_of(_s, nil), do: nil

  defp right_of(s, r) do
    case Store.item(s, r) do
      itm(content: {:format, _, _}) -> nil
      itm(right: next) -> next
    end
  end

  # what is visible from `id` up to `stop`
  defp visible_size(_s, _text?, stop, stop, n), do: n

  defp visible_size(s, text?, id, stop, n) do
    it = Store.item(s, id)
    visible_size(s, text?, itm(it, :right), stop, n + size(s, text?, it))
  end

  # what is visible from `l` back to `first`, with the formats there (the nearest wins)
  defp passed(_s, _text?, nil, _first, n, formats), do: {n, formats}

  defp passed(s, text?, l, first, n, formats) do
    it = Store.item(s, l)
    n = n + size(s, text?, it)

    formats =
      case it do
        itm(deleted: false, content: {:format, k, v}) -> Map.put_new(formats, k, v)
        _ -> formats
      end

    if l == first,
      do: {n, formats},
      else: passed(s, text?, itm(it, :left), first, n, formats)
  end

  defp size(s, text?, it) do
    cond do
      not visible?(it) -> 0
      text? -> Text.index_len(s, it)
      true -> itm(it, :len)
    end
  end

  defp live_formats(formats), do: Map.reject(formats, fn {_, v} -> v == nil end)

  # A transaction that integrated structs (a remote update) dropped the type's markers.
  # Puts back the old ones outside the range walked for its delta, which went from
  # `from` (at `index`) to `to` (nil: the end), so that the next event finds its way too. The
  # walk ends where the formats are what they were, so those of the later markers hold.
  defp put_marks(s, t, bid, from, index, to) do
    b = Store.branch(s, bid)

    if Store.marks_list(s, bid) == [] and from != nil and s.marks != t.marks0 do
      {before, now} = widths(s, t, text?(b), from, to, 0, 0)

      marks =
        for {vi, id, attrs} <- Map.get(t.marks0, bid, []),
            vi < index or vi > index + before,
            do: {moved(vi, index, now - before), id, attrs}

      Store.put_marks(s, bid, marks)
    else
      s
    end
  end

  defp moved(vi, index, _by) when vi < index, do: vi
  defp moved(vi, _index, by), do: vi + by

  # what was and what is visible from `id` up to `to`
  defp widths(_s, _t, _text?, to, to, before, now), do: {before, now}

  defp widths(s, t, text?, id, to, before, now) do
    it = Store.item(s, id)
    size = size(s, text?, itm(it, deleted: false))

    before =
      if adds?(t, it) or (itm(it, :deleted) and not deletes?(t, it)),
        do: before,
        else: before + size

    now = if itm(it, :deleted), do: now, else: now + size
    widths(s, t, text?, itm(it, :right), to, before, now)
  end

  # ------------------------------------------------------------------ event construction

  defp build_event(s, t, doc, bid, keys, current_target) do
    b = Store.branch(s, bid)
    target = Types.out_type(s, doc, bid)
    {p, s} = path(s, current_target, bid)

    if b.kind == :weak_link,
      do: {%Yex.WeakLinkEvent{path: p, target: target}, s},
      else: type_event(s, t, doc, bid, b, keys, p, target)
  end

  defp type_event(s, t, doc, bid, b, keys, p, target) do
    key_set = keys |> MapSet.delete(nil)

    {delta, s} =
      cond do
        b.kind == :map -> {[], s}
        text?(b) -> text_delta(s, t, doc, bid)
        true -> list_delta(s, t, doc, bid)
      end

    {event(b.kind, p, target, delta, fn -> map_keys(s, t, doc, bid, key_set) end), s}
  end

  defp event(kind, p, target, delta, keys) do
    case kind do
      :text ->
        %Yex.TextEvent{path: p, target: target, delta: delta}

      :array ->
        %Yex.ArrayEvent{path: p, target: target, change: delta}

      :map ->
        %Yex.MapEvent{path: p, target: target, keys: keys.()}

      :xml_text ->
        %Yex.XmlTextEvent{
          path: p,
          target: target,
          delta: delta,
          keys: keys.()
        }

      k when k in [:xml_element, :xml_fragment] ->
        %Yex.XmlEvent{
          path: p,
          target: target,
          delta: delta,
          keys: keys.()
        }

      _ ->
        %Yex.ArrayEvent{path: p, target: target, change: delta}
    end
  end

  defp adds?(t, itm(id: {c, k})), do: k >= Map.get(t.before_state, c, 0)
  defp deletes?(t, itm(id: id)), do: Store.ds_covers?(t.deleted, id)

  # Whether `it` was one of the touched structs, of which `n` are left (nil: not counted).
  defp count_touched(_t, _it, nil), do: nil
  defp count_touched(t, it, n), do: if(adds?(t, it) or deletes?(t, it), do: n - 1, else: n)

  # Yjs YEvent.changes.delta. Returns {delta, store}.
  defp list_delta(s, t, doc, bid) do
    {first, index, _, n} = start(s, t, bid)
    last = if index > 0, do: %{retain: index}
    {ops, last, stop} = list_walk(s, t, doc, first, [], last, n)

    ops =
      case last do
        nil -> ops
        %{retain: _} -> ops
        op -> [op | ops]
      end

    {ops |> Enum.reverse() |> Enum.map(&finish_op/1), mark(s, t, bid, first, index, nil, stop)}
  end

  # leaves a marker at the start of the change, for the event of the next one near it
  defp mark(s, _t, _bid, nil, _index, _attrs, _stop), do: s

  defp mark(s, t, bid, first, index, attrs, stop) do
    s
    |> put_marks(t, bid, first, index, stop)
    |> Store.mark_after(bid, itm(Store.item(s, first), :left), index, attrs, attrs != nil)
  end

  defp finish_op(%{insert: l} = op), do: %{op | insert: Enum.reverse(l)}
  defp finish_op(op), do: op

  defp list_walk(_s, _t, _doc, id, ops, last, n) when id == nil or n == 0, do: {ops, last, id}

  defp list_walk(s, t, doc, id, ops, last, n) do
    it = Store.item(s, id)
    n = count_touched(t, it, n)

    {ops, last} =
      if itm(it, :deleted) or Store.countable?(it),
        do: list_op(s, doc, it, change(t, it), ops, last),
        else: {ops, last}

    list_walk(s, t, doc, itm(it, :right), ops, last, n)
  end

  defp list_op(_s, _doc, _it, :none, ops, last), do: {ops, last}

  defp list_op(s, doc, it, :add, ops, last) do
    values = s |> item_values(doc, it) |> Enum.reverse()

    case last do
      %{insert: l} -> {ops, %{insert: values ++ l}}
      _ -> {push(ops, last), %{insert: values}}
    end
  end

  defp list_op(_s, _doc, it, :delete, ops, last) do
    case last do
      %{delete: n} -> {ops, %{delete: n + itm(it, :len)}}
      _ -> {push(ops, last), %{delete: itm(it, :len)}}
    end
  end

  defp list_op(_s, _doc, it, :keep, ops, last) do
    case last do
      %{retain: n} -> {ops, %{retain: n + itm(it, :len)}}
      _ -> {push(ops, last), %{retain: itm(it, :len)}}
    end
  end

  defp push(ops, nil), do: ops
  defp push(ops, op), do: [op | ops]

  defp item_values(s, doc, it) do
    case itm(it, :content) do
      {:type, _, _} -> [Types.out_value(s, doc, it)]
      {:doc, _, _} -> [Types.out_value(s, doc, it)]
      c -> c |> Content.values() |> Enum.map(&Types.out_any/1)
    end
  end

  # Yjs YEvent.keys
  def map_keys(s, t, doc, bid, keys) do
    b = Store.branch(s, bid)

    for key <- keys,
        id = Map.get(b.map, key),
        change = key_change(s, t, doc, Store.item(s, id)),
        into: %{},
        do: {key, change}
  end

  defp key_change(s, t, doc, it) do
    case {adds?(t, it), deletes?(t, it)} do
      {true, deleted?} ->
        prev = first_non_added_left(s, t, itm(it, :left))
        prev = if prev != nil and deletes?(t, prev), do: prev
        added_change(s, doc, it, prev, deleted?)

      {false, true} ->
        %{action: :delete, old_value: last_value(s, doc, it)}

      {false, false} ->
        nil
    end
  end

  # `prev` is the entry this one replaced
  defp added_change(_s, _doc, _it, nil, true), do: nil

  defp added_change(s, doc, _it, prev, true),
    do: %{action: :delete, old_value: last_value(s, doc, prev)}

  defp added_change(s, doc, it, nil, false),
    do: %{action: :add, new_value: last_value(s, doc, it)}

  defp added_change(s, doc, it, prev, false) do
    %{
      action: :update,
      old_value: last_value(s, doc, prev),
      new_value: last_value(s, doc, it)
    }
  end

  defp first_non_added_left(_s, _t, nil), do: nil

  defp first_non_added_left(s, t, id) do
    it = Store.item(s, id)
    if adds?(t, it), do: first_non_added_left(s, t, itm(it, :left)), else: it
  end

  defp last_value(s, doc, it) do
    case itm(it, :content) do
      {:deleted} -> nil
      {:gc} -> nil
      _ -> Types.item_value(s, doc, it)
    end
  end

  # Yjs YTextEvent.delta. Returns {delta, store}.
  defp text_delta(s, t, doc, bid) do
    {first, index, attrs, n} = start(s, t, bid)

    st = %{
      left: n,
      action: if(index > 0, do: :retain),
      insert: [],
      insert_embed: nil,
      retain: index,
      delete: 0,
      attrs: %{},
      cur: attrs,
      old: attrs,
      delta: []
    }

    {st, stop} = text_walk(s, t, doc, first, st)
    st = add_op(s, st)

    delta =
      st.delta
      |> Enum.drop_while(fn op ->
        Map.has_key?(op, :retain) and not Map.has_key?(op, :attributes)
      end)
      |> Enum.reverse()

    {delta, mark(s, t, bid, first, index, attrs, stop)}
  end

  defp text_walk(_s, _t, _doc, nil, st), do: {st, nil}

  # past the last change only text that got other formats still counts
  defp text_walk(_s, _t, _doc, id, %{left: 0, attrs: attrs} = st) when map_size(attrs) == 0,
    do: {st, id}

  defp text_walk(s, t, doc, id, st) do
    it = Store.item(s, id)
    st = %{st | left: count_touched(t, it, st.left)}

    st =
      case itm(it, :content) do
        c when elem(c, 0) in [:type, :embed] -> walk_embed(s, doc, it, change(t, it), st)
        {:string, u} -> walk_string(s, it, u, change(t, it), st)
        {:format, key, value} -> walk_format(s, it, key, value, change(t, it), st)
        _ -> st
      end

    text_walk(s, t, doc, itm(it, :right), st)
  end

  # what the transaction did to an item (:none: added and deleted, or deleted before)
  defp change(t, it) do
    cond do
      adds?(t, it) -> if deletes?(t, it), do: :none, else: :add
      deletes?(t, it) -> :delete
      itm(it, :deleted) -> :none
      true -> :keep
    end
  end

  defp walk_embed(s, doc, it, :add, st) do
    st = add_op(s, st)
    add_op(s, %{st | action: :insert, insert_embed: {:v, item_values(s, doc, it) |> hd()}})
  end

  defp walk_embed(s, _doc, _it, change, st), do: walk_over(s, 1, change, st)

  defp walk_string(s, _it, u, :add, st) do
    st = switch_action(s, st, :insert)
    %{st | insert: [u | st.insert]}
  end

  defp walk_string(_s, _it, _u, :none, st), do: st
  defp walk_string(s, it, _u, change, st), do: walk_over(s, Text.index_len(s, it), change, st)

  defp walk_over(s, n, :delete, st) do
    st = switch_action(s, st, :delete)
    %{st | delete: st.delete + n}
  end

  defp walk_over(s, n, :keep, st) do
    st = switch_action(s, st, :retain)
    %{st | retain: st.retain + n}
  end

  defp walk_over(_s, _n, :none, st), do: st

  defp walk_format(s, it, key, value, change, st) do
    st = format_change(s, key, value, change, st)

    if itm(it, :deleted) do
      st
    else
      st = end_action(s, st, :insert)
      cur = if value == nil, do: Map.delete(st.cur, key), else: Map.put(st.cur, key, value)
      %{st | cur: cur}
    end
  end

  defp format_change(s, key, value, :add, st) do
    if Map.get(st.cur, key) != value do
      st = end_action(s, st, :retain)

      if value == Map.get(st.old, key),
        do: %{st | attrs: Map.delete(st.attrs, key)},
        else: %{st | attrs: Map.put(st.attrs, key, value)}
    else
      st
    end
  end

  defp format_change(s, key, value, :delete, st) do
    st = %{st | old: Map.put(st.old, key, value)}
    cur = Map.get(st.cur, key)

    if cur == value do
      st
    else
      st = end_action(s, st, :retain)
      %{st | attrs: Map.put(st.attrs, key, cur)}
    end
  end

  defp format_change(s, key, value, :keep, st) do
    st = %{st | old: Map.put(st.old, key, value)}

    case st.attrs do
      %{^key => attr} when attr != value ->
        st = end_action(s, st, :retain)

        if value == nil,
          do: %{st | attrs: Map.delete(st.attrs, key)},
          else: %{st | attrs: Map.put(st.attrs, key, value)}

      _ ->
        st
    end
  end

  defp format_change(_s, _key, _value, :none, st), do: st

  defp switch_action(_s, %{action: action} = st, action), do: st
  defp switch_action(s, st, action), do: %{add_op(s, st) | action: action}

  defp end_action(s, %{action: action} = st, action), do: add_op(s, st)
  defp end_action(_s, st, _action), do: st

  defp add_op(_s, %{action: nil} = st), do: st

  defp add_op(_s, %{action: :delete} = st),
    do: close_op(%{st | delete: 0}, if(st.delete > 0, do: %{delete: st.delete}))

  defp add_op(_s, %{action: :insert} = st) do
    ins =
      case st.insert_embed do
        {:v, v} -> v
        nil -> st.insert |> Enum.reverse() |> IO.iodata_to_binary()
      end

    op =
      if st.insert_embed != nil or ins != "" do
        attrs = for {k, v} <- st.cur, v != nil, into: %{}, do: {k, Types.out_any(v)}
        with_attributes(%{insert: ins}, attrs)
      end

    close_op(%{st | insert: [], insert_embed: nil}, op)
  end

  defp add_op(_s, %{action: :retain} = st) do
    op =
      if st.retain > 0 do
        attrs = Map.new(st.attrs, fn {k, v} -> {k, Types.out_any(v)} end)
        with_attributes(%{retain: st.retain}, attrs)
      end

    close_op(%{st | retain: 0}, op)
  end

  defp with_attributes(op, attrs) when attrs == %{}, do: op
  defp with_attributes(op, attrs), do: Map.put(op, :attributes, attrs)

  defp close_op(st, nil), do: %{st | action: nil}
  defp close_op(st, op), do: %{st | action: nil, delta: [op | st.delta]}
end
