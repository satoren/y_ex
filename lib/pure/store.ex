defmodule Yex.Pure.Store do
  @moduledoc false
  # Pure functional port of the Yjs block store and the YATA integration algorithm.
  #
  # The state is one struct. Items live in a map keyed by their start id {client, clock};
  # left/right/origin pointers are ids. Each client also has a gb_tree of negated start
  # clocks so that the struct containing any clock can be found in O(log n).

  alias Yex.Pure.{ClockIndex, Content}
  import Yex.Pure.Item
  @compile {:inline, item: 2, touch: 2, countable?: 1, get_state: 2, branch: 2}

  defstruct client_id: 0,
            guid: nil,
            collection_id: nil,
            offset_kind: :bytes,
            skip_gc: false,
            auto_load: false,
            should_load: true,
            items: %{},
            index: %{},
            sv: %{},
            branches: %{},
            pending: nil,
            pending_ds: nil,
            txn: nil,
            subs: %{},
            next_sub: 1,
            # events of committed transactions, newest first: [{subscription, event, origin}].
            # Whoever holds the document takes them out (see Txn.notify/4).
            outbox: [],
            # pid of the document process holding this store; nil for a plain value
            host: nil,
            extra: %{},
            # delete set of the whole store: {normalized, pending ranges}, see ds_from_store/1
            dsx: {%{}, []},
            # client => sorted [{clock, len}] holes left by structs integrated past a gap
            skips: %{},
            # how many characters were split in two, see marks/2
            breaks: 0,
            # search markers: bid => [{index, item_id, attrs}], see marker/3
            marks: %{}

  @type t :: %__MODULE__{}

  # ---------------------------------------------------------------- branches

  def new_branch(kind, tag \\ nil, item \\ nil),
    do: %{start: nil, map: %{}, len: 0, ilen: 0, kind: kind, tag: tag, item: item}

  def branch(s, bid), do: Map.get(s.branches, bid)

  # ---------------------------------------------------------------- search markers
  #
  # A marker `{index, id, attrs}` says: struct `id` starts at visible index `index` of
  # the list branch, and `attrs` are the text formats in effect just before it. Any
  # structural change of the branch (integrate / delete) drops its markers; Text's own
  # local edits put back the ones they know to still hold. A marker whose struct was
  # merged away is ignored. Walks start from a marker only for an index past it, so
  # they visit exactly what a walk from the branch start would.

  @max_marks 32

  @doc "The marker with the largest index below `index`, or nil."
  def marker(%{marks: marks}, _bid, _index) when map_size(marks) == 0, do: nil

  def marker(%{marks: marks, items: items}, bid, index) do
    case marks do
      %{^bid => list} -> best_marker(list, items, index, nil)
      _ -> nil
    end
  end

  defp best_marker([], _items, _index, acc), do: acc

  defp best_marker([{vi, id, _} = m | t], items, index, acc)
       when vi < index and is_map_key(items, id) do
    case acc do
      {avi, _, _} when avi >= vi -> best_marker(t, items, index, acc)
      _ -> best_marker(t, items, index, m)
    end
  end

  defp best_marker([_ | t], items, index, acc), do: best_marker(t, items, index, acc)

  @doc "Valid markers `{below, at_or_above}` closest to `index` (each may be nil)."
  def markers_around(%{marks: marks}, _bid, _index) when map_size(marks) == 0, do: {nil, nil}

  def markers_around(%{marks: marks, items: items}, bid, index) do
    case marks do
      %{^bid => list} -> around(list, items, index, nil, nil)
      _ -> {nil, nil}
    end
  end

  defp around([], _items, _index, lo, hi), do: {lo, hi}

  # validity (the struct not merged away) is checked only for a better candidate
  defp around([{vi, id, _} = m | t], items, index, lo, hi) when vi < index do
    case lo do
      {lvi, _, _} when lvi >= vi -> around(t, items, index, lo, hi)
      _ when is_map_key(items, id) -> around(t, items, index, m, hi)
      _ -> around(t, items, index, lo, hi)
    end
  end

  defp around([{vi, id, _} = m | t], items, index, lo, hi) do
    case hi do
      {hvi, _, _} when hvi <= vi -> around(t, items, index, lo, hi)
      _ when is_map_key(items, id) -> around(t, items, index, lo, m)
      _ -> around(t, items, index, lo, hi)
    end
  end

  @doc """
  The markers of `bid`, to be put back by insert_marks/6 and the like after an edit. Not
  if that split a character: its halves are wider than it was, which moves what follows.
  """
  def marks(%{breaks: breaks} = s, bid), do: {breaks, marks_list(s, bid)}

  @doc "The markers of `bid` as a list."
  def marks_list(%{marks: marks}, bid), do: Map.get(marks, bid, [])

  defp held(%{breaks: breaks}, {breaks, list}), do: list
  defp held(_s, _), do: []

  def put_marks(%{marks: marks} = s, bid, []), do: %{s | marks: Map.delete(marks, bid)}
  def put_marks(%{marks: marks} = s, bid, list), do: %{s | marks: Map.put(marks, bid, list)}

  def add_marker(%{items: items} = s, bid, {vi, _, _} = m),
    do: put_marks(s, bid, [m | keep_marks(marks_list(s, bid), items, vi, @max_marks - 1)])

  defp keep_marks(_, _items, _vi, 0), do: []
  defp keep_marks([], _items, _vi, _n), do: []

  defp keep_marks([{v, _, _} = m | t], items, vi, n) when v != vi,
    do: [m | keep_marks(t, items, vi, n - 1)]

  defp keep_marks([_ | t], items, vi, n), do: keep_marks(t, items, vi, n)

  @doc """
  Markers after inserting `n` units at `at` (markers past it move by `n`, one at `at`
  is dropped), plus `new` in front when given. One pass, capped.
  """
  def insert_marks(%{items: items} = s, bid, marks, at, n, new) do
    shifted = shift_ins(held(s, marks), items, at, n, @max_marks - 1)
    put_marks(s, bid, if(new, do: [new | shifted], else: shifted))
  end

  defp shift_ins(_, _items, _at, _n, 0), do: []
  defp shift_ins([], _items, _at, _n, _k), do: []

  # the newest markers are the ones a commit merge most likely left stale: drop those
  defp shift_ins([{_, id, _} | t], items, at, n, k)
       when k > @max_marks - 4 and not is_map_key(items, id),
       do: shift_ins(t, items, at, n, k)

  defp shift_ins([{vi, id, a} | t], items, at, n, k) when vi != at do
    m = if vi > at, do: {vi + n, id, a}, else: {vi, id, a}
    [m | shift_ins(t, items, at, n, k - 1)]
  end

  defp shift_ins([_ | t], items, at, n, k), do: shift_ins(t, items, at, n, k)

  @doc """
  Markers after deleting `d` units at `at`: before it they stay, past the range they
  move back by `d`, inside it they collapse to `at` (only the first is kept). With
  `keep_after` false only the ones before `at` stay.
  """
  def delete_marks(%{items: items} = s, bid, marks, at, d, keep_after),
    do: put_marks(s, bid, shift_del(held(s, marks), items, at, d, keep_after, false))

  defp shift_del([], _items, _at, _d, _ka, _seen), do: []

  defp shift_del([{vi, id, a} = m | t], items, at, d, ka, seen) do
    cond do
      vi < at -> [m | shift_del(t, items, at, d, ka, seen)]
      not ka -> shift_del(t, items, at, d, ka, seen)
      vi >= at + d -> [{vi - d, id, a} | shift_del(t, items, at, d, ka, seen)]
      seen -> shift_del(t, items, at, d, ka, seen)
      true -> [{at, id, a} | shift_del(t, items, at, d, ka, true)]
    end
  end

  @doc """
  Marks the place `index` (formats `attrs`), right after the struct `left`. The marker goes
  to `left`, as what follows may get merged into it at commit. `text?`: `index` counts in
  the document's offset unit rather than in clocks.
  """
  def mark_after(s, _bid, nil, _index, _attrs, _text?), do: s

  def mark_after(s, bid, left, index, attrs, text?) do
    case item(s, left) do
      # the formats before it are not known
      itm(content: {:format, _, _}, right: nil) ->
        s

      itm(content: {:format, _, _}, right: right) when index > 0 ->
        add_marker(s, bid, {index, right, attrs})

      it ->
        size =
          cond do
            itm(it, :deleted) or not countable?(it) -> 0
            text? -> Yex.Pure.Text.index_len(s, it)
            true -> itm(it, :len)
          end

        if index > size, do: add_marker(s, bid, {index - size, left, attrs}), else: s
    end
  end

  @doc "Markers after a change of the formats of `[at, stop]`: the ones outside it stay."
  def format_marks(s, bid, marks, at, stop),
    do: put_marks(s, bid, Enum.filter(held(s, marks), fn {vi, _, _} -> vi < at or vi > stop end))

  def clear_marks(%{marks: marks} = s, bid) when is_map_key(marks, bid),
    do: %{s | marks: Map.delete(marks, bid)}

  def clear_marks(s, _bid), do: s

  def put_branch(s, bid, b), do: %{s | branches: Map.put(s.branches, bid, b)}

  def update_branch(s, bid, fun) do
    case s.branches do
      %{^bid => b} -> %{s | branches: Map.put(s.branches, bid, fun.(b))}
      _ -> s
    end
  end

  @doc "Gets or creates a root type. `kind` :undefined keeps an existing kind."
  def get_or_create_root(s, name, kind, tag \\ nil) do
    bid = {:root, name}

    case s.branches do
      %{^bid => %{kind: k} = b} ->
        if kind != :undefined and (k == :undefined or k != kind) do
          b = %{b | kind: promote_kind(k, kind), tag: tag || b.tag}
          {put_branch(s, bid, b), bid}
        else
          {s, bid}
        end

      _ ->
        {put_branch(s, bid, new_branch(kind, tag)), bid}
    end
  end

  defp promote_kind(:undefined, k), do: k
  defp promote_kind(_old, k), do: k

  # ---------------------------------------------------------------- struct store

  def get_state(s, client), do: Map.get(s.sv, client, 0)

  # ---------------------------------------------------------------- skips (gaps)

  @doc "State vector as peers see it: a client with a hole counts only up to the first hole."
  def public_sv(%{skips: skips, sv: sv}) when skips == %{}, do: sv

  def public_sv(%{skips: skips, sv: sv}) do
    Enum.reduce(skips, sv, fn {c, [{k, _} | _]}, sv -> Map.put(sv, c, k) end)
  end

  @doc "True when `{client, clock}` is not integrated (past the state or inside a hole)."
  def missing?(s, {c, k}) do
    k >= get_state(s, c) or
      case s.skips do
        %{^c => ranges} -> Enum.any?(ranges, fn {a, l} -> k >= a and k < a + l end)
        _ -> false
      end
  end

  def add_skip(s, _c, _k, 0), do: s

  def add_skip(s, c, k, l) do
    ranges = merge_ranges([{k, l} | Map.get(s.skips, c, [])])
    %{touch(s, c) | skips: Map.put(s.skips, c, ranges)}
  end

  @doc """
  Notes that the client's state (or holes) changed in the open transaction, so that a
  commit looks at those clients alone (Txn.merge_all).
  """
  def touch(%{txn: %{touched: t} = txn} = s, c) when not is_map_key(t, c),
    do: %{s | txn: %{txn | touched: Map.put(t, c, true)}}

  def touch(s, _c), do: s

  defp touched_txn(%{touched: t} = txn, c) when not is_map_key(t, c),
    do: %{txn | touched: Map.put(t, c, true)}

  defp touched_txn(txn, _c), do: txn

  @doc "Removes `[k, k + l)` from the client's holes."
  def fill_skip(s, c, k, l) do
    s = touch(s, c)

    case s.skips do
      %{^c => ranges} ->
        e = k + l

        rest =
          Enum.flat_map(ranges, fn {a, al} ->
            ae = a + al

            if ae <= k or a >= e do
              [{a, al}]
            else
              if(a < k, do: [{a, k - a}], else: []) ++ if ae > e, do: [{e, ae - e}], else: []
            end
          end)

        skips = if rest == [], do: Map.delete(s.skips, c), else: Map.put(s.skips, c, rest)
        %{s | skips: skips}

      _ ->
        s
    end
  end

  @doc "First hole of `client` overlapping `[k, k + l)`, as `{start, end}`, or nil."
  def skip_overlap(s, c, k, l) do
    case s.skips do
      %{^c => ranges} ->
        Enum.find_value(ranges, fn {a, al} ->
          if a < k + l and a + al > k, do: {max(a, k), min(a + al, k + l)}
        end)

      _ ->
        nil
    end
  end

  @doc """
  The client's structs from `clock` on, with holes: `{:item, item, offset}` or `{:skip, clock, len}`.
  The items come along so that encoding looks each one up only once.
  """
  def client_entries_from(s, c, clock) do
    stop = Map.get(s.sv, c, 0)

    # structs usually tile the clocks: step from one to the next, fetching each once
    with true <- clock < stop,
         {_, k} = id <- find_start(s, {c, clock}),
         itm(len: len) = it = :erlang.map_get(id, s.items),
         rest when is_list(rest) <- items_up_to(s.items, c, k + len, stop, []) do
      [{:item, it, clock - k} | rest]
    else
      _ -> client_entries_indexed(s, c, clock)
    end
  end

  defp items_up_to(_items, _c, k, stop, acc) when k >= stop, do: :lists.reverse(acc)

  defp items_up_to(items, c, k, stop, acc) do
    case items do
      %{{^c, ^k} => itm(len: len) = it} ->
        items_up_to(items, c, k + len, stop, [{:item, it, 0} | acc])

      _ ->
        :hole
    end
  end

  defp client_entries_indexed(s, c, clock) do
    ids =
      case client_structs_from(s, c, clock) do
        [] ->
          # `clock` may sit in a hole
          case s.index do
            %{^c => idx} ->
              ClockIndex.fold_desc(idx, nil, [], fn
                k, acc when k > clock -> {:cont, [{c, k} | acc]}
                _, acc -> {:halt, acc}
              end)

            _ ->
              []
          end

        ids ->
          ids
      end

    entries(ids, s.items, clock)
  end

  defp entries([], _items, _pos), do: []

  defp entries([{_, k} = id | ids], items, pos) do
    itm(len: len) = it = :erlang.map_get(id, items)
    stop = k + len

    cond do
      stop <= pos -> entries(ids, items, pos)
      k > pos -> [{:skip, pos, k - pos}, {:item, it, 0} | entries(ids, items, stop)]
      true -> [{:item, it, pos - k} | entries(ids, items, stop)]
    end
  end

  def item(s, id), do: Map.fetch!(s.items, id)

  @doc "Start id of the struct that contains `{client, clock}`, or nil."
  def find_start(%{items: items} = s, {client, clock} = id) do
    if Map.has_key?(items, id), do: id, else: find_start_tree(s, client, clock)
  end

  defp find_start_tree(s, client, clock) do
    case s.index do
      %{^client => idx} ->
        case ClockIndex.floor(idx, clock) do
          nil ->
            nil

          k ->
            start = {client, k}
            it = Map.fetch!(s.items, start)
            if k + itm(it, :len) > clock, do: start, else: nil
        end

      _ ->
        nil
    end
  end

  def get_item(s, id) do
    case find_start(s, id) do
      nil -> nil
      start -> Map.fetch!(s.items, start)
    end
  end

  def put_item(s, itm(id: id) = it), do: %{s | items: Map.put(s.items, id, it)}

  def add_struct(%{items: items} = s, it) do
    {items, index, sv, txn, dsx} = struct_fields(s, items, it, false)
    %{s | items: items, index: index, sv: sv, txn: txn, dsx: dsx}
  end

  # What adding struct `it` to `items` changes in the store, so callers can write the
  # store once.
  # `new?`: the caller knows `items` has no struct at `it`'s id
  defp struct_fields(s, items, itm(id: {client, clock} = id, len: len) = it, new?) do
    stop = clock + len

    {txn, sv} =
      case s.sv do
        %{^client => st} = sv when st >= stop -> {s.txn, sv}
        sv -> {touched_txn(s.txn, client), Map.put(sv, client, stop)}
      end

    # the index holds exactly the keys of `items`, so a known id is already indexed
    if not new? and Map.has_key?(items, id) do
      {Map.put(items, id, it), s.index, sv, txn, s.dsx}
    else
      idx =
        case s.index do
          %{^client => idx} -> idx
          _ -> ClockIndex.new()
        end

      dsx =
        case s.dsx do
          {ds, pend} when itm(it, :deleted) and len > 0 -> {ds, [{client, clock, len} | pend]}
          dsx -> dsx
        end

      {Map.put(items, id, it), Map.put(s.index, client, ClockIndex.insert(idx, clock)), sv, txn,
       dsx}
    end
  end

  defp remove_struct(s, {client, clock} = id) do
    idx = Map.fetch!(s.index, client)

    %{
      s
      | items: Map.delete(s.items, id),
        index: Map.put(s.index, client, ClockIndex.delete(idx, clock))
    }
  end

  def last_id(itm(id: {c, k}, len: len)), do: {c, k + len - 1}

  @doc "Ordered list of the structs of a client (start ids)."
  def client_structs(s, client) do
    case s.index do
      %{^client => idx} -> idx |> ClockIndex.to_list() |> Enum.map(&{client, &1})
      _ -> []
    end
  end

  @doc "Start ids (ascending) from the struct holding `clock` to the client's end."
  def client_structs_from(s, client, clock), do: client_structs_between(s, client, clock, nil)

  @doc """
  Start ids (ascending) from the struct holding `from` up to, but excluding, structs that
  start at `to` or later (`nil` = no bound). Only walks the structs it returns.
  """
  def client_structs_between(s, client, from, to) do
    with %{^client => idx} <- s.index,
         {_, lo} <- find_start(s, {client, from}) do
      # structs usually tile the clocks: step from one to the next, and ask the index
      # only past a hole
      case structs_up_to(s.items, client, lo, to, Map.get(s.sv, client, 0), []) do
        :hole ->
          upper = if to == nil, do: nil, else: to - 1

          ClockIndex.fold_desc(idx, upper, [], fn
            k, acc when k >= lo -> {:cont, [{client, k} | acc]}
            _, acc -> {:halt, acc}
          end)

        ids ->
          ids
      end
    else
      _ -> []
    end
  end

  # `stop` is the client's state: no struct starts at or past it
  defp structs_up_to(_items, _c, k, to, stop, acc) when (to != nil and k >= to) or k >= stop,
    do: :lists.reverse(acc)

  defp structs_up_to(items, c, k, to, stop, acc) do
    case items do
      %{{^c, ^k} => itm(len: len)} -> structs_up_to(items, c, k + len, to, stop, [{c, k} | acc])
      _ -> :hole
    end
  end

  @doc "Clock of the client's first struct, or nil."
  # most clients still have their struct at clock 0 (merges and gc keep it)
  def first_clock(%{items: items}, client) when is_map_key(items, {client, 0}), do: 0

  def first_clock(s, client) do
    case s.index do
      %{^client => idx} -> ClockIndex.min(idx)
      _ -> nil
    end
  end

  # ---------------------------------------------------------------- split

  @doc "Splits item at `diff`; returns {s, left_id, right_id}."
  # a byte offset inside the last character can round up to the item's end: nothing to split
  def split_item(s, itm(len: len) = left, diff) when diff >= len,
    do: {s, itm(left, :id), itm(left, :right)}

  def split_item(s, itm(id: {c, k}) = left, diff) do
    {lc, rc} = Content.split(itm(left, :content), diff)
    s = if broken?(itm(left, :content), lc, rc), do: broke(s, itm(left, :parent)), else: s
    lu = Content.ulen(lc)
    ru = Content.ulen(rc)

    right =
      itm(left,
        id: {c, k + diff},
        len: itm(left, :len) - diff,
        ulen: ru,
        left: itm(left, :id),
        origin: {c, k + diff - 1},
        content: rc,
        redone:
          case itm(left, :redone) do
            nil -> nil
            {rc2, rk2} -> {rc2, rk2 + diff}
          end
      )

    left = itm(left, len: diff, right: itm(right, :id), content: lc, ulen: lu)

    s =
      s
      |> put_item(left)
      |> add_struct_raw(right)

    s =
      case itm(right, :right) do
        nil -> s
        rid -> put_item(s, itm(item(s, rid), left: itm(right, :id)))
      end

    s =
      if itm(right, :parent_sub) != nil and itm(right, :right) == nil and
           itm(right, :parent) != nil do
        update_branch(s, itm(right, :parent), fn b ->
          %{b | map: Map.put(b.map, itm(right, :parent_sub), itm(right, :id))}
        end)
      else
        s
      end

    s = add_merge(s, itm(right, :id))
    {s, itm(left, :id), itm(right, :id)}
  end

  defp broken?({:string, u}, {:string, a}, {:string, b}),
    do: byte_size(u) != byte_size(a) + byte_size(b)

  defp broken?(_, _, _), do: false

  defp broke(s, bid) do
    s = put_marks(%{s | breaks: s.breaks + 1}, bid, [])
    if s.txn, do: put_in(s.txn.marks0, Map.delete(s.txn.marks0, bid)), else: s
  end

  defp add_struct_raw(s, itm(id: {client, clock} = id) = it) do
    idx = Map.get_lazy(s.index, client, &ClockIndex.new/0)

    %{
      s
      | items: Map.put(s.items, id, it),
        index: Map.put(s.index, client, ClockIndex.insert(idx, clock))
    }
  end

  defp add_merge(%{txn: nil} = s, _), do: s
  defp add_merge(%{txn: t} = s, id), do: %{s | txn: %{t | merge: [id | t.merge]}}

  @doc "Returns {s, start_id} of an item that starts exactly at id."
  def clean_start(s, {_c, k} = id) do
    start = find_start(s, id) || raise "missing struct #{inspect(id)}"
    {_, sk} = start

    if sk == k do
      {s, start}
    else
      it = item(s, start)
      {s, _l, r} = split_item(s, it, k - sk)
      {s, r}
    end
  end

  @doc "clean_start/2 that also returns the item: `{s, start_id, item, split?}`."
  def clean_start_item(%{items: items} = s, id) do
    case items do
      %{^id => it} ->
        {s, id, it, false}

      _ ->
        {s, sid} = clean_start(s, id)
        {s, sid, item(s, sid), true}
    end
  end

  @doc "clean_end/2 that also returns the item: `{s, start_id, item}`."
  def clean_end_item(%{items: items} = s, id) do
    case items do
      %{^id => itm(len: 1) = it} ->
        {s, id, it}

      _ ->
        {s, lid} = clean_end(s, id)
        {s, lid, item(s, lid)}
    end
  end

  @doc "Returns {s, start_id} of an item that ends exactly at id."
  def clean_end(s, {_c, k} = id) do
    start = find_start(s, id) || raise "missing struct #{inspect(id)}"
    it = item(s, start)
    {_, sk} = start

    if k != sk + itm(it, :len) - 1 do
      {s, l, _r} = split_item(s, it, k - sk + 1)
      {s, l}
    else
      {s, start}
    end
  end

  # ---------------------------------------------------------------- integrate

  def new_item(id, left, origin, right, right_origin, parent, parent_sub, content, len \\ nil) do
    itm(
      id: id,
      len: len || Content.len(content),
      left: left,
      right: right,
      origin: origin,
      right_origin: right_origin,
      parent: parent,
      parent_sub: parent_sub,
      content: content,
      ulen:
        case content do
          {:string, str} -> byte_size(str)
          _ -> nil
        end
    )
  end

  def countable?(it), do: Content.countable?(itm(it, :content))

  @doc """
  Typing fast path: appends `content` (`{:string, u}` or `{:any, values}`) to `lid`, the
  client's own last struct, instead of integrating a new struct right after it. The
  result is exactly what the commit merge would make of the new struct, minus the
  work. Returns nil when that does not hold (or when observers / undo managers want
  to see the new struct).
  """
  def extend_own(
        %{subs: subs, extra: extra, txn: %{local: true}, client_id: c} = s,
        bid,
        lid,
        right,
        content
      )
      when map_size(subs) == 0 and not is_map_key(extra, :undo) and
             not is_map_key(extra, :no_extend) and lid != nil do
    case s.items do
      %{
        ^lid =>
          itm(
            id: {^c, k},
            len: len,
            deleted: false,
            content: lc,
            redone: nil,
            parent: ^bid,
            parent_sub: nil,
            right: ^right,
            right_origin: ^right
          ) = l
      }
      when elem(lc, 0) in [:string, :any, :any_chunks] ->
        stop = k + len

        if Map.get(s.sv, c, 0) == stop and Content.mergeable?(lc, content) and
             parent_alive?(s, bid) do
          plen = Content.len(content)
          pulen = Content.ulen(content)
          part = itm(content: content, len: plen, ulen: pulen)
          ulen = if is_integer(itm(l, :ulen)) and is_integer(pulen), do: itm(l, :ulen) + pulen
          merged = itm(l, len: len + plen, content: Content.merge(lc, content), ulen: ulen)
          b = branch(s, bid)
          b = %{b | len: b.len + plen, ilen: b.ilen + Yex.Pure.Text.index_len(s, part)}

          %{
            touch(s, c)
            | items: Map.put(s.items, lid, merged),
              sv: Map.put(s.sv, c, stop + plen),
              branches: Map.put(s.branches, bid, b)
          }
        end

      _ ->
        nil
    end
  end

  def extend_own(_s, _bid, _lid, _right, _content), do: nil

  def extend_own_string(s, bid, lid, right, u), do: extend_own(s, bid, lid, right, {:string, u})

  defp parent_alive?(s, bid) do
    case branch(s, bid) do
      %{item: nil} -> true
      %{item: pid} -> not itm(item(s, pid), :deleted)
      _ -> false
    end
  end

  @doc """
  Integrates `it` (with left/right resolved to start ids or nil). Returns {s, id}.
  """
  def integrate(s, it, offset \\ 0)

  def integrate(s, it, offset) when offset > 0 do
    {c, k} = itm(it, :id)
    nk = k + offset
    {s, left} = clean_end(s, {c, nk - 1})
    left_it = item(s, left)
    {_, rc} = Content.split(itm(it, :content), offset)

    it =
      itm(it,
        id: {c, nk},
        left: left,
        origin: last_id(left_it),
        content: rc,
        len: itm(it, :len) - offset,
        ulen: Content.ulen(rc)
      )

    integrate(s, it, 0)
  end

  def integrate(s, itm(parent: nil) = it, 0) do
    gc =
      itm(it,
        content: {:gc},
        left: nil,
        right: nil,
        origin: nil,
        right_origin: nil,
        parent_sub: nil,
        deleted: true
      )

    # like yrs's integrate_gc: the transaction counts it as deleted (its update says so)
    {c, k} = itm(it, :id)
    {s |> add_struct(gc) |> add_to_ds(c, k, itm(it, :len)), itm(it, :id)}
  end

  # A list struct that goes exactly where its left and right neighbours say (no
  # concurrent struct in between): the usual remote insert. Same result as the general
  # clause below, with the store written once.
  def integrate(
        %{items: items, branches: branches} = s,
        itm(parent: parent, parent_sub: nil, left: l, right: r) = it,
        0
      )
      when is_map_key(branches, parent) and
             ((l != nil and is_map_key(items, l)) or (l == nil and r != nil)) do
    left_it = if l, do: Map.fetch!(items, l)
    right_it = if r, do: Map.get(items, r)
    integrate_between(s, it, left_it, right_it, false)
  end

  def integrate(s, it, 0), do: integrate_general(s, it)

  @doc """
  `integrate(s, it, 0)` for a new struct whose left and right neighbours the caller
  has already looked up (`left_it` / `right_it`, the items now at `it`'s left and right
  ids, nil for none).
  """
  def integrate_new(
        %{branches: branches} = s,
        itm(parent: parent, parent_sub: nil, left: l, right: r) = it,
        left_it,
        right_it
      )
      when is_map_key(branches, parent) and (l != nil or r != nil),
      do: integrate_between(s, it, left_it, right_it, true)

  def integrate_new(s, it, _left_it, _right_it), do: integrate(s, it, 0)

  defp integrate_between(%{branches: branches} = s, it, left_it, right_it, new?) do
    itm(id: id, parent: parent, right: r) = it
    b = Map.fetch!(branches, parent)

    if (left_it != nil and itm(left_it, :right) == r) or (left_it == nil and b.start == r) do
      items = s.items

      items =
        if left_it, do: Map.put(items, itm(left_it, :id), itm(left_it, right: id)), else: items

      items = if r, do: Map.put(items, r, itm(right_it, left: id)), else: items
      start = if left_it, do: b.start, else: id

      b =
        case len_add(s, it) do
          nil -> %{b | start: start}
          {l, il} -> %{b | start: start, len: b.len + l, ilen: b.ilen + il}
        end

      {items, index, sv, txn, dsx} = struct_fields(s, items, it, new?)

      marks =
        case s.marks do
          %{^parent => _} = marks -> Map.delete(marks, parent)
          marks -> marks
        end

      s =
        %{
          s
          | items: items,
            index: index,
            sv: sv,
            txn: txn,
            dsx: dsx,
            branches: Map.put(branches, parent, b),
            marks: marks
        }
        |> integrate_content(it)
        |> add_changed(parent, nil)

      parent_deleted =
        case b.item do
          nil -> false
          pid -> itm(item(s, pid), :deleted)
        end

      {if(parent_deleted, do: delete(s, id), else: s), id}
    else
      integrate_general(s, it)
    end
  end

  # what a live struct adds to its list's length and index length, nil when nothing
  defp len_add(_s, itm(deleted: true)), do: nil
  defp len_add(%{offset_kind: :utf16}, itm(content: {:string, _}, len: l)), do: {l, l}

  defp len_add(_s, itm(content: {:string, _}, len: l, ulen: u)) when is_integer(u),
    do: {l, u}

  defp len_add(s, it) do
    if countable?(it), do: {itm(it, :len), Yex.Pure.Text.index_len(s, it)}
  end

  defp integrate_general(%{items: items} = s, it) do
    parent = itm(it, :parent)
    s = if itm(it, :parent_sub) == nil, do: clear_marks(s, parent), else: s
    b = branch(s, parent)

    left_it = if itm(it, :left), do: Map.fetch!(items, itm(it, :left))
    right_it = if itm(it, :right), do: Map.fetch!(items, itm(it, :right))

    needs_conflict =
      if left_it == nil,
        do: right_it == nil or itm(right_it, :left) != nil,
        else: itm(left_it, :right) != itm(it, :right)

    {it, left_it} =
      if needs_conflict do
        o =
          cond do
            left_it != nil -> itm(left_it, :right)
            itm(it, :parent_sub) != nil -> leftmost(s, Map.get(b.map, itm(it, :parent_sub)))
            true -> b.start
          end

        {c, _} = itm(it, :id)

        left =
          resolve_conflicts(
            s.items,
            s,
            o,
            itm(it, :left),
            0,
            0,
            [],
            c,
            itm(it, :origin),
            itm(it, :right_origin),
            itm(it, :right)
          )

        {itm(it, left: left),
         if(left == itm(it, :left), do: left_it, else: left && item(s, left))}
      else
        {it, left_it}
      end

    # reconnect
    {s, it, b} =
      if left_it != nil do
        s = put_item(s, itm(left_it, right: itm(it, :id)))
        {s, itm(it, right: itm(left_it, :right)), b}
      else
        if itm(it, :parent_sub) != nil do
          r = leftmost(s, Map.get(b.map, itm(it, :parent_sub)))
          {s, itm(it, right: r), b}
        else
          r = b.start
          {s, itm(it, right: r), %{b | start: itm(it, :id)}}
        end
      end

    {s, b, delete_left} =
      cond do
        itm(it, :right) != nil ->
          r = item(s, itm(it, :right))
          {put_item(s, itm(r, left: itm(it, :id))), b, false}

        itm(it, :parent_sub) != nil ->
          {s, %{b | map: Map.put(b.map, itm(it, :parent_sub), itm(it, :id))},
           itm(it, :left) != nil}

        true ->
          {s, b, false}
      end

    b =
      if itm(it, :parent_sub) == nil and countable?(it) and not itm(it, :deleted),
        do: %{b | len: b.len + itm(it, :len), ilen: b.ilen + Yex.Pure.Text.index_len(s, it)},
        else: b

    s = put_branch(s, parent, b)
    s = add_struct(s, it)
    s = if delete_left, do: delete(s, itm(it, :left)), else: s
    s = integrate_content(s, it)
    s = add_changed(s, parent, itm(it, :parent_sub))

    parent_deleted =
      case b.item do
        nil -> false
        pid -> itm(item(s, pid), :deleted)
      end

    s =
      if parent_deleted or (itm(it, :parent_sub) != nil and itm(it, :right) != nil) do
        delete(s, itm(it, :id))
      else
        s
      end

    {s, itm(it, :id)}
  end

  defp leftmost(_s, nil), do: nil

  defp leftmost(s, id) do
    case item(s, id) do
      itm(left: nil) -> id
      itm(left: l) -> leftmost(s, l)
    end
  end

  # YATA conflict walk. Visited structs are kept with their step; the
  # "conflicting" set of Yjs is the visited structs with step >= `reset`.
  # `seen` starts as a list (cheap while every struct shares our origin) and
  # becomes a map the first time a membership test is needed.
  defp resolve_conflicts(_items, _s, nil, left, _step, _reset, _seen, _c, _org, _ro, _r),
    do: left

  defp resolve_conflicts(_items, _s, r, left, _step, _reset, _seen, _c, _org, _ro, r), do: left

  defp resolve_conflicts(items, s, o, left, step, reset, seen, c, org, ro, r) do
    %{^o => itm(id: {oc, _}, origin: oorg, right_origin: oro, right: next)} = items
    step1 = step + 1

    cond do
      oorg == org ->
        seen = [{o, step} | seen]

        cond do
          oc < c -> resolve_conflicts(items, s, next, o, step1, step1, seen, c, org, ro, r)
          ro == oro -> left
          true -> resolve_conflicts(items, s, next, left, step1, reset, seen, c, org, ro, r)
        end

      oorg != nil ->
        seen = Map.put(:maps.from_list(seen), o, step)
        conflict_origin(items, s, o, left, step, reset, seen, c, org, ro, r, oorg, next)

      true ->
        left
    end
  end

  defp resolve_conflicts_m(_items, _s, nil, left, _step, _reset, _seen, _c, _org, _ro, _r),
    do: left

  defp resolve_conflicts_m(_items, _s, r, left, _step, _reset, _seen, _c, _org, _ro, r), do: left

  defp resolve_conflicts_m(items, s, o, left, step, reset, seen, c, org, ro, r) do
    %{^o => itm(id: {oc, _}, origin: oorg, right_origin: oro, right: next)} = items
    seen = Map.put(seen, o, step)

    cond do
      oorg == org ->
        step1 = step + 1

        cond do
          oc < c -> resolve_conflicts_m(items, s, next, o, step1, step1, seen, c, org, ro, r)
          ro == oro -> left
          true -> resolve_conflicts_m(items, s, next, left, step1, reset, seen, c, org, ro, r)
        end

      oorg != nil ->
        conflict_origin(items, s, o, left, step, reset, seen, c, org, ro, r, oorg, next)

      true ->
        left
    end
  end

  defp conflict_origin(items, s, o, left, step, reset, seen, c, org, ro, r, oorg, next) do
    step1 = step + 1

    case Map.get(seen, find_start(s, oorg)) do
      nil ->
        left

      idx when idx >= reset ->
        resolve_conflicts_m(items, s, next, left, step1, reset, seen, c, org, ro, r)

      _ ->
        resolve_conflicts_m(items, s, next, o, step1, step1, seen, c, org, ro, r)
    end
  end

  defp integrate_content(s, itm(content: {:type, kind, tag}, id: id)) do
    bid = {:item, id}

    case branch(s, bid) do
      nil -> put_branch(s, bid, new_branch(kind, tag, id))
      _ -> s
    end
  end

  defp integrate_content(s, itm(content: {:doc, guid, opts}, id: id)) do
    Yex.Pure.Subdocs.integrate(s, id, guid, opts)
  end

  defp integrate_content(s, itm(content: {:deleted}, id: {c, k}, len: len)) do
    # ContentDeleted integrates as a deletion
    s = add_to_ds(s, c, k, len) |> note_deleted(c, k, len)
    update_item(s, {c, k}, &itm(&1, deleted: true))
  end

  # like yrs's `has_formatting`: a type that ever held a format is cleaned up after remote
  # changes (Text.cleanup_formatting/1)
  defp integrate_content(s, itm(content: {:format, _, _}, parent: p, id: id)) do
    s =
      case s.branches do
        %{^p => %{fmt: true}} -> s
        %{^p => b} -> put_branch(s, p, Map.put(b, :fmt, true))
        _ -> s
      end

    case s.txn do
      nil -> s
      t -> %{s | txn: %{t | format_cleanup: [id | t.format_cleanup]}}
    end
  end

  defp integrate_content(s, _), do: s

  def update_item(s, id, fun), do: put_item(s, fun.(item(s, id)))

  @doc """
  The struct a redo made of `it`, or nil. yrs keeps that link on the struct, which its
  undo manager keeps from the garbage collection; here the collection may take the
  struct, so the links are also kept aside (extra :redone, client => [{clock, len, id}]).
  """
  def redone(s, it) do
    case itm(it, :redone) do
      nil -> linked_redone(s, itm(it, :id))
      r -> r
    end
  end

  defp linked_redone(%{extra: %{redone: links}}, {c, k}) do
    case links do
      %{^c => l} ->
        Enum.find_value(l, fn {ek, elen, {rc, rk}} ->
          if ek <= k and k < ek + elen, do: {rc, rk + k - ek}
        end)

      _ ->
        nil
    end
  end

  defp linked_redone(_s, _id), do: nil

  def put_redone(s, it, rid) do
    {c, k} = itm(it, :id)
    s = put_item(s, itm(it, redone: rid))
    links = Map.get(s.extra, :redone, %{})
    links = Map.update(links, c, [{k, itm(it, :len), rid}], &[{k, itm(it, :len), rid} | &1])
    %{s | extra: Map.put(s.extra, :redone, links)}
  end

  # ---------------------------------------------------------------- delete

  def delete(s, id) do
    it = item(s, id)

    if itm(it, :deleted) do
      s
    else
      s = if itm(it, :parent_sub) == nil, do: clear_marks(s, itm(it, :parent)), else: s

      s =
        if countable?(it) and itm(it, :parent_sub) == nil do
          update_branch(s, itm(it, :parent), fn b ->
            %{b | len: b.len - itm(it, :len), ilen: b.ilen - Yex.Pure.Text.index_len(s, it)}
          end)
        else
          s
        end

      delete_rest(s, it)
    end
  end

  @doc """
  delete/2 for `it`, a visible struct of a list just read, leaving the branch's lengths
  to the caller, which takes off a whole run of deletions at once.
  """
  def delete_uncounted(s, it) do
    s = clear_marks(s, itm(it, :parent))
    delete_rest(s, it)
  end

  defp delete_rest(s, it) do
    {c, k} = itm(it, :id)
    len = itm(it, :len)
    s = put_item(note_deleted(s, c, k, len), itm(it, deleted: true))
    s = add_to_ds(s, c, k, len)
    s = add_changed(s, itm(it, :parent), itm(it, :parent_sub))
    delete_content(s, it)
  end

  defp delete_content(s, itm(content: {:type, _, _}, id: id)) do
    bid = {:item, id}

    case branch(s, bid) do
      nil ->
        s

      b ->
        s = walk_delete(s, b.start)
        b = branch(s, bid)

        s =
          Enum.reduce(b.map, s, fn {_k, iid}, s ->
            if itm(item(s, iid), :deleted), do: s, else: delete(s, iid)
          end)

        case s.txn do
          nil -> s
          t -> %{s | txn: %{t | changed: Map.delete(t.changed, bid)}}
        end
    end
  end

  defp delete_content(s, itm(content: {:doc, _, _}, id: id)), do: Yex.Pure.Subdocs.delete(s, id)
  defp delete_content(s, _), do: s

  defp walk_delete(s, nil), do: s

  defp walk_delete(s, id) do
    it = item(s, id)
    s = if itm(it, :deleted), do: s, else: delete(s, id)
    walk_delete(s, itm(item(s, id), :right))
  end

  # ---------------------------------------------------------------- transaction bookkeeping

  def add_to_ds(%{txn: nil} = s, _c, _k, _l), do: s

  def add_to_ds(%{txn: t} = s, c, k, len) do
    %{s | txn: %{t | ds: Map.update(t.ds, c, [{k, len}], &[{k, len} | &1])}}
  end

  def add_changed(%{txn: nil} = s, _p, _sub), do: s

  # changed types only feed observers and undo managers: skip the bookkeeping without them
  def add_changed(%{subs: subs, extra: extra} = s, _p, _sub)
      when map_size(subs) == 0 and not is_map_key(extra, :undo),
      do: s

  def add_changed(%{txn: t} = s, parent, sub) do
    # Only record if the parent was not created in this transaction
    if created_here?(s, t, parent) do
      s
    else
      %{
        s
        | txn: %{
            t
            | changed: Map.update(t.changed, parent, MapSet.new([sub]), &MapSet.put(&1, sub))
          }
      }
    end
  end

  @doc "Whether the type `bid` was created (or its item deleted) in transaction `t`."
  def created_here?(s, t, bid) do
    case branch(s, bid) do
      %{item: {c, k} = pid} ->
        (k >= Map.get(t.before_state, c, 0) or
           (find_start(s, pid) && itm(item(s, find_start(s, pid)), :deleted))) || false

      _ ->
        false
    end
  end

  # ---------------------------------------------------------------- delete sets

  @doc "Sorts and merges ranges of a delete set map."
  def normalize_ds(ds) do
    Map.new(ds, fn {c, ranges} -> {c, merge_ranges(ranges)} end)
  end

  def merge_ranges(ranges) do
    if normalized?(ranges), do: ranges, else: do_merge_ranges(ranges)
  end

  defp normalized?([{k, l}, {k2, _} = b | rest]) when l > 0 and k + l < k2,
    do: normalized?([b | rest])

  defp normalized?([{_, l}]) when l > 0, do: true
  defp normalized?([]), do: true
  defp normalized?(_), do: false

  defp do_merge_ranges(ranges), do: ranges |> Enum.sort() |> coalesce()

  # sorted ranges -> merged ranges
  defp coalesce(sorted) do
    sorted
    |> Enum.reduce([], fn
      {k, l}, [{pk, pl} | rest] when k <= pk + pl -> [{pk, max(pl, k + l - pk)} | rest]
      r, acc -> [r | acc]
    end)
    |> Enum.reverse()
  end

  def ds_contains?(ds, {c, k}) do
    Enum.any?(Map.get(ds, c, []), fn {rk, rl} -> k >= rk and k < rk + rl end)
  end

  # The store's delete set is kept incrementally: every path that marks a struct
  # deleted calls note_deleted/4, and commit folds the pending ranges in.
  def note_deleted(%{dsx: {ds, pend}} = s, c, k, len) when len > 0,
    do: %{s | dsx: {ds, [{c, k, len} | pend]}}

  def note_deleted(s, _c, _k, _len), do: s

  # Pending deletions are folded in only once enough pile up: folding costs a pass
  # over the client's whole delete set, too much to pay on every commit.
  @compact_after 64

  def compact_ds(%{dsx: {_, []}} = s), do: s

  def compact_ds(%{dsx: {_, pend}} = s) do
    if length(pend) >= @compact_after, do: %{s | dsx: {ds_from_store(s), []}}, else: s
  end

  @doc "Delete set of the struct store."
  def ds_from_store(%{dsx: {ds, []}}), do: ds

  def ds_from_store(%{dsx: {ds, pend}}) do
    pend
    |> Enum.group_by(&elem(&1, 0), fn {_, k, l} -> {k, l} end)
    |> Enum.reduce(ds, fn {c, ranges}, acc ->
      old = Map.get(acc, c, [])

      merged =
        if normalized?(old),
          do: coalesce(:lists.merge(Enum.sort(ranges), old)),
          else: merge_ranges(ranges ++ old)

      Map.put(acc, c, merged)
    end)
  end

  @doc """
  Folds the store's delete set without building it: for each client with deletions,
  in descending client order, calls `put.(acc, clock, len)` for its ranges in clock
  order (pending deletions merged in on the fly) starting from `client_acc.(client)`,
  and returns `[{client, count, acc}]`. Encoders use it to write the delete set in one
  pass: on a fragmented document the set has thousands of ranges, and a read of a
  `Yex.LocalDoc` cannot keep a folded copy for the next one.
  """
  def reduce_ds(%{dsx: {ds, pend}}, client_acc, put) do
    pend_by =
      case pend do
        [] -> %{}
        _ -> Enum.group_by(pend, &elem(&1, 0), fn {_, k, l} -> {k, l} end)
      end

    # ascending clients, like yrs (a BTreeMap); Yjs writes them descending
    clients = Map.keys(ds) |> Enum.concat(Map.keys(pend_by)) |> Enum.uniq() |> Enum.sort()

    for c <- clients,
        {n, acc} = reduce_client_ds(Map.get(ds, c, []), Map.get(pend_by, c), c, client_acc, put),
        n > 0,
        do: {c, n, acc}
  end

  defp reduce_client_ds(old, pend, c, client_acc, put) do
    added = if pend, do: Enum.sort(pend), else: []

    try do
      fold_ranges(old, added, nil, 0, client_acc.(c), put)
    catch
      # not sorted: a delete set that was never normalized
      :unsorted -> fold_ranges(merge_ranges(old ++ added), [], nil, 0, client_acc.(c), put)
    end
  end

  # Walks two sorted range lists as one, merging overlapping and adjacent ranges; `cur`
  # is the range being built.
  defp fold_ranges([{k, l} | a], [{k2, _} | _] = b, cur, n, acc, put) when k <= k2,
    do: fold_take(k, l, a, b, cur, n, acc, put)

  defp fold_ranges(a, [{k, l} | b], cur, n, acc, put), do: fold_take(k, l, a, b, cur, n, acc, put)

  defp fold_ranges([{k, l} | a], [], cur, n, acc, put),
    do: fold_take(k, l, a, [], cur, n, acc, put)

  defp fold_ranges([], [], nil, n, acc, _put), do: {n, acc}
  defp fold_ranges([], [], {ck, cl}, n, acc, put), do: {n + 1, put.(acc, ck, cl)}

  defp fold_take(_k, l, a, b, cur, n, acc, put) when l <= 0,
    do: fold_ranges(a, b, cur, n, acc, put)

  defp fold_take(k, l, a, b, nil, n, acc, put), do: fold_ranges(a, b, {k, l}, n, acc, put)

  defp fold_take(k, l, a, b, {ck, cl}, n, acc, put) when k >= ck do
    if k <= ck + cl do
      fold_ranges(a, b, {ck, max(cl, k + l - ck)}, n, acc, put)
    else
      fold_ranges(a, b, {k, l}, n + 1, put.(acc, ck, cl), put)
    end
  end

  defp fold_take(_k, _l, _a, _b, _cur, _n, _acc, _put), do: throw(:unsorted)

  @doc "Delete set recomputed by walking every struct (reference for ds_from_store/1)."
  def ds_from_walk(%{items: items} = s) do
    Enum.reduce(s.index, %{}, fn {client, idx}, acc ->
      ranges =
        ClockIndex.fold_desc(idx, nil, [], fn k, acc ->
          case items do
            %{{^client, ^k} => itm(deleted: true, len: len)} ->
              case acc do
                [{pk, pl} | rest] when k + len == pk -> {:cont, [{k, pl + len} | rest]}
                _ -> {:cont, [{k, len} | acc]}
              end

            _ ->
              {:cont, acc}
          end
        end)

      if ranges == [], do: acc, else: Map.put(acc, client, ranges)
    end)
  end

  @doc "Iterates over the structs inside a delete range, splitting as needed, calling fun."
  def iterate_range(s, client, clock, len, fun) do
    if len <= 0 do
      s
    else
      case find_start(s, {client, clock}) do
        nil ->
          s

        _ ->
          {s, sid} = clean_start(s, {client, clock})
          iter_from(s, sid, clock + len, fun)
      end
    end
  end

  defp iter_from(s, {c, k} = sid, end_clock, fun) do
    if k >= end_clock do
      s
    else
      it = item(s, sid)

      s =
        if k + itm(it, :len) > end_clock do
          {s, _l, _r} = split_item(s, it, end_clock - k)
          s
        else
          s
        end

      it = item(s, sid)
      s = fun.(s, it)
      # the struct may have been replaced (gc) but its start stays
      len = itm(Map.get(s.items, sid) || it, :len)
      next = {c, k + len}
      if find_start(s, next) == next, do: iter_from(s, next, end_clock, fun), else: s
    end
  end

  # ---------------------------------------------------------------- gc & merge (commit cleanup)

  def gc_ds(s, ds) do
    Enum.reduce(ds, s, fn {client, ranges}, s ->
      Enum.reduce(ranges, s, fn {clock, len}, s ->
        gc_range(s, client, clock, clock + len)
      end)
    end)
  end

  defp gc_range(s, client, clock, end_clock) do
    case find_start(s, {client, clock}) do
      nil ->
        s

      {_, k} = sid ->
        if k >= end_clock do
          s
        else
          it = item(s, sid)

          s =
            if itm(it, :deleted) and itm(it, :content) != {:gc} and not itm(it, :keep) do
              gc_item(s, it, false)
            else
              s
            end

          next = k + itm(it, :len)
          if next < end_clock, do: gc_range(s, client, next, end_clock), else: s
        end
    end
  end

  def gc_item(s, it, parent_gcd) do
    s = gc_content(s, it)
    it = item(s, itm(it, :id))

    if parent_gcd do
      put_item(
        s,
        itm(it,
          content: {:gc},
          parent: nil,
          parent_sub: nil,
          left: nil,
          right: nil,
          origin: nil,
          right_origin: nil
        )
      )
      |> detach_gc(it)
    else
      put_item(s, itm(it, content: {:deleted}))
    end
  end

  # Replacing an item by GC: the linked list neighbours keep pointing at it in Yjs too
  # (replaceStruct keeps positions), so we leave pointers untouched except the content.
  defp detach_gc(s, _it), do: s

  defp gc_content(s, itm(content: {:type, _, _}, id: id)) do
    bid = {:item, id}

    case branch(s, bid) do
      nil ->
        s

      b ->
        s = gc_chain(s, b.start)

        s =
          Enum.reduce(b.map, s, fn {_k, iid}, s ->
            gc_chain(s, iid, :left)
          end)

        %{s | branches: Map.delete(s.branches, bid)}
    end
  end

  defp gc_content(s, _), do: s

  defp gc_chain(s, id, dir \\ :right)
  defp gc_chain(s, nil, _), do: s

  defp gc_chain(s, id, dir) do
    case Map.get(s.items, id) do
      nil ->
        s

      it ->
        next = if dir == :left, do: itm(it, :left), else: itm(it, :right)

        s =
          cond do
            itm(it, :content) == {:gc} ->
              s

            itm(it, :deleted) ->
              gc_item(s, it, true)

            true ->
              gc_item(
                note_deleted(s, elem(itm(it, :id), 0), elem(itm(it, :id), 1), itm(it, :len)),
                itm(it, deleted: true),
                true
              )
          end

        gc_chain(s, next, dir)
    end
  end

  @doc "Try to merge struct at id with its left neighbours (in client order)."
  def try_merge_left(s, {client, clock} = id) do
    prev = {client, clock - 1}

    case s.items do
      # an item can only merge into its left neighbour if that is its origin (see mergeable?/2)
      %{^id => itm(content: c, origin: o)} when c != {:gc} and o != prev -> s
      %{^id => _} when clock > 0 -> do_try_merge_left(s, id)
      _ -> s
    end
  end

  defp do_try_merge_left(s, {client, clock} = id) do
    # the list neighbour is almost always the clock neighbour: skip the index lookup
    lid =
      case s.items do
        %{^id => itm(left: {^client, lk} = l)} ->
          case s.items do
            %{^l => itm(len: ll)} when lk + ll == clock -> l
            _ -> find_start(s, {client, clock - 1})
          end

        _ ->
          find_start(s, {client, clock - 1})
      end

    case lid do
      nil ->
        s

      lid ->
        left = item(s, lid)
        right = item(s, id)

        if mergeable?(left, right) do
          merged =
            itm(left,
              len: itm(left, :len) + itm(right, :len),
              content: Content.merge(itm(left, :content), itm(right, :content)),
              ulen:
                if(itm(left, :ulen) && itm(right, :ulen),
                  do: itm(left, :ulen) + itm(right, :ulen),
                  else: nil
                ),
              right: itm(right, :right),
              keep: itm(left, :keep) or itm(right, :keep)
            )

          s = s |> remove_struct(id) |> put_item(merged)

          s =
            case itm(right, :right) do
              nil -> s
              rr when itm(merged, :content) != {:gc} -> put_item(s, itm(item(s, rr), left: lid))
              _ -> s
            end

          s =
            if itm(right, :parent_sub) != nil and itm(right, :parent) != nil do
              update_branch(s, itm(right, :parent), fn b ->
                if Map.get(b.map, itm(right, :parent_sub)) == id,
                  do: %{b | map: Map.put(b.map, itm(right, :parent_sub), lid)},
                  else: b
              end)
            else
              s
            end

          try_merge_left(s, lid)
        else
          s
        end
    end
  end

  defp mergeable?(itm(content: {:gc}), itm(content: {:gc})), do: true
  defp mergeable?(itm(content: {:gc}), _), do: false
  defp mergeable?(_, itm(content: {:gc})), do: false

  defp mergeable?(l, r) do
    itm(r, :origin) == last_id(l) and itm(l, :right) == itm(r, :id) and
      itm(l, :right_origin) == itm(r, :right_origin) and
      itm(l, :deleted) == itm(r, :deleted) and itm(l, :redone) == nil and itm(r, :redone) == nil and
      itm(l, :parent) == itm(r, :parent) and itm(l, :parent_sub) == itm(r, :parent_sub) and
      Content.mergeable?(itm(l, :content), itm(r, :content))
  end
end
