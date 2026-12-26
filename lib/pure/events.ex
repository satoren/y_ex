defmodule Yex.Pure.Events do
  @moduledoc false
  # Builds shared type events at commit (port of Yjs YEvent / YTextEvent) and posts
  # them for the observe / observe_deep subscriptions.
  import Yex.Pure.Item
  alias Yex.Pure.{Store, Types, Text, Content, Ref, Txn}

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
    changed =
      t.changed
      |> Enum.filter(fn {bid, _} -> Types.alive?(s, bid) end)

    {shallow, deep} = Enum.split_with(observers, &(&1.kind == :observe))
    # only for building the events: which structs of which type this transaction touched
    s = %{s | txn: Map.put(t, :touched, touched(s, t))}
    t = s.txn

    s
    |> emit_shallow(t, changed, shallow)
    |> emit_deep(t, changed, deep)
  end

  @doc false
  # The events of the transaction in `s.txn` (Yex.Pure.Changes builds one from two
  # documents) for `bid` alone, nil when it did not change, and for `bid` and everything
  # in it, nil when none of that changed. Returns {shallow, deep}.
  def type_events(%{txn: t} = s, doc, bid) do
    s = %{s | txn: Map.put(t, :touched, touched(s, t))}
    t = s.txn
    changed = Enum.filter(t.changed, fn {b, _} -> Types.alive?(s, b) end)

    shallow =
      case List.keyfind(changed, bid, 0) do
        {^bid, keys} -> s |> build_event(t, doc, bid, keys, bid) |> elem(0)
        nil -> nil
      end

    # in the order Events.emit/1 gives them
    entries = Enum.reverse(for {b, keys} <- changed, bid in ancestors(s, b), do: {b, keys})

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
  defp emit_deep(s, _t, _changed, []), do: s

  defp emit_deep(s, t, changed, observers) do
    by_target =
      Enum.reduce(changed, %{}, fn {bid, keys}, acc ->
        ancestors(s, bid)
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

  defp ancestors(s, bid) do
    case bid do
      {:root, _} ->
        [bid]

      {:item, id} ->
        case Store.get_item(s, id) do
          itm(parent: p) when p != nil -> [bid | ancestors(s, p)]
          _ -> [bid]
        end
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

  # %{type => MapSet of its list structs added or deleted by the transaction}, or nil when
  # that cannot be told from the state vectors (structs integrated past a hole).
  # (Tests turn it off to compare with a walk over everything.)
  defp touched(%{extra: %{full_events: true}}, _t), do: nil
  defp touched(%{skips: skips}, _t) when map_size(skips) > 0, do: nil
  defp touched(_s, %{before_state: b, before_sv: sv}) when b != sv, do: nil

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
        text? = text?(Store.branch(s, bid))
        right = if map_size(now) > 0, do: id
        find_place(s, text?, left, now, itm(Store.item(s, id), :left), 0, %{}, right, 0)
    end
  end

  defp changed?(%{touched: %{} = touched}, bid), do: is_map_key(touched, bid)
  defp changed?(_t, _bid), do: true

  defp marker_map(marks), do: Map.new(marks, fn {index, id, attrs} -> {id, {index, attrs}} end)

  # `ln` / `rn`: what is visible between the struct looked for and `l` / before `r`;
  # `formats`: those passed on the left, nearest wins
  defp find_place(_s, _text?, _left, _now, nil, ln, formats, _r, _rn),
    do: {ln, live_formats(formats)}

  defp find_place(s, text?, left, now, l, ln, formats, r, rn) do
    it = Store.item(s, l)
    ln = ln + size(s, text?, it)

    formats =
      case it do
        itm(deleted: false, content: {:format, k, v}) -> Map.put_new(formats, k, v)
        _ -> formats
      end

    case left do
      %{^l => {index, attrs}} ->
        {index + ln, live_formats(Map.merge(attrs || %{}, formats))}

      _ ->
        case step_right(s, text?, now, r, rn) do
          {:found, index, attrs} -> {index, attrs || %{}}
          {r, rn} -> find_place(s, text?, left, now, itm(it, :left), ln, formats, r, rn)
        end
    end
  end

  # gives up at a format: the ones before it are not those at the marker
  defp step_right(_s, _text?, _now, nil, rn), do: {nil, rn}

  defp step_right(s, text?, now, r, rn) do
    case Store.item(s, r) do
      itm(content: {:format, _, _}) ->
        {nil, rn}

      it ->
        rn = rn + size(s, text?, it)
        next = itm(it, :right)

        case now do
          %{^next => {index, attrs}} -> {:found, index - rn, attrs}
          _ -> {next, rn}
        end
    end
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
            do: {if(vi < index, do: vi, else: vi - before + now), id, attrs}

      Store.put_marks(s, bid, marks)
    else
      s
    end
  end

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
  defp deletes?(t, itm(id: id)), do: Store.ds_contains?(t.ds, id)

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
      cond do
        itm(it, :deleted) ->
          if deletes?(t, it) and not adds?(t, it) do
            case last do
              %{delete: n} -> {ops, %{delete: n + itm(it, :len)}}
              _ -> {push(ops, last), %{delete: itm(it, :len)}}
            end
          else
            {ops, last}
          end

        not Store.countable?(it) ->
          {ops, last}

        adds?(t, it) ->
          values = item_values(s, doc, it)

          case last do
            %{insert: l} -> {ops, %{insert: Enum.reverse(values) ++ l}}
            _ -> {push(ops, last), %{insert: Enum.reverse(values)}}
          end

        true ->
          case last do
            %{retain: n} -> {ops, %{retain: n + itm(it, :len)}}
            _ -> {push(ops, last), %{retain: itm(it, :len)}}
          end
      end

    list_walk(s, t, doc, itm(it, :right), ops, last, n)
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

    Enum.reduce(keys, %{}, fn key, acc ->
      case Map.get(b.map, key) do
        nil ->
          acc

        id ->
          it = Store.item(s, id)

          change =
            if adds?(t, it) do
              prev = first_non_added_left(s, t, itm(it, :left))

              if deletes?(t, it) do
                if prev != nil and deletes?(t, prev),
                  do: %{action: :delete, old_value: last_value(s, doc, prev)},
                  else: nil
              else
                if prev != nil and deletes?(t, prev),
                  do: %{
                    action: :update,
                    old_value: last_value(s, doc, prev),
                    new_value: last_value(s, doc, it)
                  },
                  else: %{action: :add, new_value: last_value(s, doc, it)}
              end
            else
              if deletes?(t, it),
                do: %{action: :delete, old_value: last_value(s, doc, it)},
                else: nil
            end

          if change, do: Map.put(acc, key, change), else: acc
      end
    end)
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
        c when elem(c, 0) in [:type, :embed] ->
          cond do
            adds?(t, it) ->
              if not deletes?(t, it) do
                st = add_op(s, st)
                st = %{st | action: :insert, insert_embed: {:v, item_values(s, doc, it) |> hd()}}
                add_op(s, st)
              else
                st
              end

            deletes?(t, it) ->
              st = if st.action != :delete, do: %{add_op(s, st) | action: :delete}, else: st
              %{st | delete: st.delete + 1}

            not itm(it, :deleted) ->
              st = if st.action != :retain, do: %{add_op(s, st) | action: :retain}, else: st
              %{st | retain: st.retain + 1}

            true ->
              st
          end

        {:string, u} ->
          cond do
            adds?(t, it) ->
              if not deletes?(t, it) do
                st = if st.action != :insert, do: %{add_op(s, st) | action: :insert}, else: st
                %{st | insert: [u | st.insert]}
              else
                st
              end

            deletes?(t, it) ->
              st = if st.action != :delete, do: %{add_op(s, st) | action: :delete}, else: st
              %{st | delete: st.delete + Text.index_len(s, it)}

            not itm(it, :deleted) ->
              st = if st.action != :retain, do: %{add_op(s, st) | action: :retain}, else: st
              %{st | retain: st.retain + Text.index_len(s, it)}

            true ->
              st
          end

        {:format, key, value} ->
          st =
            cond do
              adds?(t, it) ->
                if not deletes?(t, it) do
                  # like yrs: an added null format always counts (its current value is
                  # looked up as "absent", which is not "null")
                  if value == nil or Map.get(st.cur, key) != value do
                    st = if st.action == :retain, do: add_op(s, st), else: st

                    if value == Map.get(st.old, key),
                      do: %{st | attrs: Map.delete(st.attrs, key)},
                      else: %{st | attrs: Map.put(st.attrs, key, value)}
                  else
                    st
                  end
                else
                  st
                end

              deletes?(t, it) ->
                st = %{st | old: Map.put(st.old, key, value)}
                cur = Map.get(st.cur, key)

                if cur != value do
                  st = if st.action == :retain, do: add_op(s, st), else: st
                  %{st | attrs: Map.put(st.attrs, key, cur)}
                else
                  st
                end

              not itm(it, :deleted) ->
                st = %{st | old: Map.put(st.old, key, value)}

                case Map.fetch(st.attrs, key) do
                  {:ok, attr} when attr != value ->
                    st = if st.action == :retain, do: add_op(s, st), else: st

                    if value == nil,
                      do: %{st | attrs: Map.delete(st.attrs, key)},
                      else: %{st | attrs: Map.put(st.attrs, key, value)}

                  _ ->
                    st
                end

              true ->
                st
            end

          if not itm(it, :deleted) do
            st = if st.action == :insert, do: add_op(s, st), else: st
            cur = if value == nil, do: Map.delete(st.cur, key), else: Map.put(st.cur, key, value)
            %{st | cur: cur}
          else
            st
          end

        _ ->
          st
      end

    text_walk(s, t, doc, itm(it, :right), st)
  end

  defp add_op(_s, %{action: nil} = st), do: st

  defp add_op(_s, st) do
    op =
      case st.action do
        :delete ->
          if st.delete > 0, do: %{delete: st.delete}

        :insert ->
          ins =
            case st.insert_embed do
              {:v, v} -> v
              nil -> st.insert |> Enum.reverse() |> IO.iodata_to_binary() |> Content.to_utf8()
            end

          if st.insert_embed != nil or ins != "" do
            attrs =
              st.cur
              |> Enum.reject(fn {_, v} -> v == nil end)
              |> Map.new(fn {k, v} -> {k, Types.out_any(v)} end)

            if attrs == %{}, do: %{insert: ins}, else: %{insert: ins, attributes: attrs}
          end

        :retain ->
          if st.retain > 0 do
            if st.attrs == %{},
              do: %{retain: st.retain},
              else: %{
                retain: st.retain,
                attributes: Map.new(st.attrs, fn {k, v} -> {k, Types.out_any(v)} end)
              }
          end
      end

    st =
      case st.action do
        :delete -> %{st | delete: 0}
        :insert -> %{st | insert: [], insert_embed: nil}
        :retain -> %{st | retain: 0}
      end

    st = if op, do: %{st | delta: [op | st.delta]}, else: st
    %{st | action: nil}
  end

  _ = Ref
end
