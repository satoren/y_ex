defmodule Yex.Pure.Store do
  @moduledoc false
  # Pure functional port of the Yjs block store and the YATA integration algorithm.
  #
  # The state is one struct. Items live in a map keyed by their start id {client, clock};
  # left/right/origin pointers are ids. Each client also has a ClockIndex of the start
  # clocks so that the struct containing any clock can be found in O(log n).

  alias Yex.Pure.{ClockIndex, Content, RowIndex}
  import Yex.Pure.Item
  @compile {:inline, link_between: 4, branch_deleted?: 2, count_in: 3, index_insert: 3}
  @compile {:inline, clock_neighbour: 2, start_covering: 4, uncount: 2, extend_struct: 5}
  @compile {:inline, item: 2, touch: 2, countable?: 1, get_state: 2, branch: 2}
  @compile {:inline, touched_txn: 2, merge_txn: 2, deleted_txn: 4, deleted_dsx: 4, ends_with?: 2}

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
            # what records events, for the tests alone: Yex.LocalDocEvents (test/support) adds them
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
            # names that occur often, each by itself, see Names
            names: %{},
            # how many characters were split in two, see marks/2
            breaks: 0,
            # search markers: bid => [{index, item_id, attrs}], see marker/3
            marks: %{}

  @type t :: %__MODULE__{}

  # ---------------------------------------------------------------- branches

  def new_branch(bid, kind, tag \\ nil),
    do: %{start: nil, map: %{}, len: 0, ilen: 0, kind: kind, tag: tag, bid: bid}

  @doc "The branch of a type that has held formats."
  # (Written out so that all such branches have their keys in common. Map.put/3 would make
  # each one a tuple of its own for them.)
  def with_formats(%{fmt: true} = b), do: b

  def with_formats(%{start: start, map: map, len: len, ilen: ilen} = b) do
    %{
      start: start,
      map: map,
      len: len,
      ilen: ilen,
      kind: b.kind,
      tag: b.tag,
      bid: b.bid,
      fmt: true
    }
  end

  def branch(s, bid), do: Map.get(s.branches, bid)

  @doc "`bid` as the tuple that the branch itself has, for items to keep (see find_start/2)."
  def own_bid(%{branches: branches}, bid) do
    case branches do
      %{^bid => %{bid: own}} -> own
      _ -> bid
    end
  end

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

  defp shift_ins([{vi, id, a} | t], items, at, n, k) when vi > at,
    do: [{vi + n, id, a} | shift_ins(t, items, at, n, k - 1)]

  defp shift_ins([{vi, _, _} = m | t], items, at, n, k) when vi < at,
    do: [m | shift_ins(t, items, at, n, k - 1)]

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

  # (Map.put/3 takes the key it is given for the one it had: that is to stay the tuple that
  # the items have as their parent)
  def put_branch(s, _bid, %{bid: bid} = b), do: %{s | branches: Map.put(s.branches, bid, b)}

  def update_branch(s, bid, fun) do
    case s.branches do
      %{^bid => b} -> put_branch(s, bid, fun.(b))
      _ -> s
    end
  end

  @doc "Gets or creates a root type. `kind` :undefined keeps an existing kind."
  def get_or_create_root(s, name, kind, tag \\ nil) do
    bid = {:root, name}

    case s.branches do
      %{^bid => %{kind: k} = b} ->
        if kind != :undefined and (k == :undefined or k != kind) do
          b = %{b | kind: kind, tag: tag || b.tag}
          {put_branch(s, b.bid, b), b.bid}
        else
          {s, b.bid}
        end

      _ ->
        {put_branch(s, bid, new_branch(bid, kind, tag)), bid}
    end
  end

  # ---------------------------------------------------------------- struct store

  def get_state(s, client), do: Map.get(s.sv, client, 0)

  @doc """
  Notes that the client's state changed in the open transaction, so that a
  commit looks at those clients alone (Txn.merge_all).
  """
  def touch(%{txn: %{touched: t} = txn} = s, c) when not is_map_key(t, c),
    do: %{s | txn: touched_txn(txn, c)}

  def touch(s, _c), do: s

  defp touched_txn(%{touched: t} = txn, c) when not is_map_key(t, c),
    do: %{txn | touched: Map.put(t, c, true)}

  defp touched_txn(txn, _c), do: txn

  @doc """
  The client's structs from `clock` on, the first as `{item, offset}` and the others, which are
  whole, as `item`. The items come along so that encoding looks each one up only once.
  """
  def client_entries_from(s, c, clock) do
    stop = get_state(s, c)

    if clock < stop do
      {_, k} = id = find_start(s, {c, clock})
      itm(len: len) = it = :erlang.map_get(id, s.items)
      [{it, clock - k} | items_up_to(s.items, c, k + len, stop, [])]
    else
      []
    end
  end

  # structs tile the client's clocks: step from one to the next, fetching each once
  defp items_up_to(_items, _c, k, stop, acc) when k >= stop, do: :lists.reverse(acc)

  defp items_up_to(items, c, k, stop, acc) do
    itm(len: len) = it = :erlang.map_get({c, k}, items)
    items_up_to(items, c, k + len, stop, [it | acc])
  end

  def item(s, id), do: Map.fetch!(s.items, id)

  @doc """
  Start id of the struct that contains `{client, clock}`, or nil. It is the tuple that the
  struct itself has as its `id`, not a copy: nearly half of what a struct takes in memory are
  ids of others, and a neighbour that is kept as this very tuple takes none.
  """
  def find_start(%{items: items} = s, {client, clock} = id) do
    case items do
      %{^id => itm(id: own)} -> own
      _ -> find_start_tree(s, client, clock)
    end
  end

  defp find_start_tree(s, client, clock) do
    case s.index do
      %{^client => idx} ->
        start_covering(s.items, client, ClockIndex.floor(idx, clock), clock)

      _ ->
        nil
    end
  end

  defp start_covering(_items, _client, nil, _clock), do: nil

  defp start_covering(items, client, k, clock) do
    itm(id: start, len: len) = Map.fetch!(items, {client, k})
    if k + len > clock, do: start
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
      dsx =
        case s.dsx do
          {ds, pend} when itm(it, :deleted) and len > 0 -> {ds, [{client, clock, len} | pend]}
          dsx -> dsx
        end

      {Map.put(items, id, it), index_insert(s.index, client, clock), sv, txn, dsx}
    end
  end

  defp index_insert(index, client, clock) do
    case index do
      %{^client => idx} -> %{index | client => ClockIndex.insert(idx, clock)}
      _ -> Map.put(index, client, ClockIndex.insert(ClockIndex.new(), clock))
    end
  end

  def last_id(itm(id: id, len: 1)), do: id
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
    case find_start(s, {client, from}) do
      {_, lo} ->
        structs_up_to(s.items, client, lo, to, get_state(s, client), [])

      nil ->
        []
    end
  end

  # `stop` is the client's state: no struct starts at or past it
  defp structs_up_to(_items, _c, k, to, stop, acc) when (to != nil and k >= to) or k >= stop,
    do: :lists.reverse(acc)

  defp structs_up_to(items, c, k, to, stop, acc) do
    itm(len: len) = :erlang.map_get({c, k}, items)
    structs_up_to(items, c, k + len, to, stop, [{c, k} | acc])
  end

  # ---------------------------------------------------------------- limit

  @doc """
  Runs `fun` (a store in, a store out), which takes in an update, and throws once that took
  more than `max` steps. What every update has to do for its size is not counted, but what a
  few of its bytes can make expensive: the structs passed on long conflict walks, looking up
  a place in a tree instead, and finding the place to split a long content at.
  """
  def limited(s, :infinity, fun), do: fun.(s)

  def limited(%{txn: txn} = s, max, fun) do
    s = fun.(%{s | txn: %{txn | steps_left: max}})
    %{s | txn: %{s.txn | steps_left: :infinity}}
  end

  # what a tree operation of RowIndex costs, in structs passed by a walk
  @tree_steps 50
  # the units of a long content that are gone through in the time of a step, and the values
  # of a list in chunks
  @units_per_step 64
  @chunked_per_step 4096

  defp charge(%{txn: %{steps_left: left} = txn} = s, steps) when is_integer(left) do
    if steps > left, do: throw({:plain, :too_many_steps})
    %{s | txn: %{txn | steps_left: left - steps}}
  end

  defp charge(s, _steps), do: s

  # What Content.split/3 goes through: a string from the nearer end (in ASCII the place is
  # known), a list from its start, and chunks from their end.
  defp charge_split(s, itm(len: len, content: u), _diff)
       when is_binary(u) and byte_size(u) == len,
       do: s

  defp charge_split(s, itm(len: len, content: u), diff)
       when is_binary(u) and len > @units_per_step,
       do: charge(s, div(min(diff, len - diff), @units_per_step))

  defp charge_split(s, itm(len: len, content: content), diff)
       when is_tuple(content) and len > @units_per_step do
    case elem(content, 0) do
      kind when kind in [:any, :json] ->
        charge(s, div(diff, @units_per_step))

      kind when kind in [:any_chunks, :json_chunks] ->
        charge(s, div(len - diff, @chunked_per_step))

      _ ->
        s
    end
  end

  defp charge_split(s, _left, _diff), do: s

  # ---------------------------------------------------------------- split

  @doc "Makes a struct start at `{c, k}`, when one holds it."
  def cut(s, c, k) do
    case find_start(s, {c, k}) do
      {_, ^k} -> s
      nil -> s
      {_, sk} = id -> s |> split_item(item(s, id), k - sk) |> elem(0)
    end
  end

  @doc "Splits item at `diff`; returns {s, left_id, right_id}."
  # a byte offset inside the last character can round up to the item's end: nothing to split
  def split_item(s, itm(len: len) = left, diff) when diff >= len,
    do: {s, itm(left, :id), itm(left, :right)}

  # a collected struct is in no list: links between its parts would lead from one collected
  # type into another
  def split_item(s, itm(id: {c, k} = id, len: len, content: {:gc}) = it, diff) do
    rid = {c, k + diff}
    right = itm(it, id: rid, len: len - diff)
    items = s.items |> Map.put(id, itm(it, len: diff)) |> Map.put(rid, right)
    index = index_insert(s.index, c, k + diff)
    {%{s | items: items, index: index, txn: merge_txn(s.txn, rid)}, id, rid}
  end

  def split_item(s, itm(id: {c, k} = id, len: len) = left, diff) do
    s = charge_split(s, left, diff)
    {lc, rc} = Content.split(itm(left, :content), diff, len)
    s = if broken?(itm(left, :content), lc, rc), do: broke(s, left, lc, rc), else: s
    {lc, rc} = {Content.own(lc), Content.own(rc)}
    rid = {c, k + diff}

    right =
      itm(left,
        id: rid,
        len: len - diff,
        left: id,
        origin: if(diff == 1, do: id, else: {c, k + diff - 1}),
        content: rc,
        redone:
          case itm(left, :redone) do
            nil -> nil
            {rc2, rk2} -> {rc2, rk2 + diff}
          end
      )

    left = itm(left, len: diff, right: rid, content: lc)
    itm(right: next, parent: parent, parent_sub: key) = right
    items = s.items |> Map.put(id, left) |> Map.put(rid, right)

    branches =
      case s.branches do
        %{^parent => %{map: map} = b} = branches when key != nil and next == nil ->
          Map.put(branches, b.bid, %{b | map: Map.put(map, key, rid)})

        branches ->
          branches
      end

    # (written once)
    s = %{
      s
      | items: if(next, do: Map.put(items, next, itm(item(s, next), left: rid)), else: items),
        index: index_insert(s.index, c, k + diff),
        branches: branches,
        txn: merge_txn(s.txn, rid)
    }

    {index_split(s, left, right), id, rid}
  end

  defp broken?(u, a, b) when is_binary(u),
    do: byte_size(u) != byte_size(a) + byte_size(b)

  defp broken?(_, _, _), do: false

  # a character cut in two became two U+FFFD, which are longer in bytes
  defp broke(s, itm(parent: bid, content: u) = it, a, b) do
    grown = Yex.Pure.Text.str_len(s, a <> b) - Yex.Pure.Text.str_len(s, u)

    s =
      if grown == 0 or itm(it, :deleted) or itm(it, :parent_sub) != nil,
        do: s,
        else: update_branch(s, bid, &%{&1 | ilen: &1.ilen + grown})

    s = put_marks(%{s | breaks: s.breaks + 1}, bid, [])
    if s.txn, do: put_in(s.txn.marks0, Map.delete(s.txn.marks0, bid)), else: s
  end

  defp merge_txn(nil, _id), do: nil
  defp merge_txn(t, id), do: %{t | merge: [id | t.merge]}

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
      %{^id => itm(id: own) = it} ->
        {s, own, it, false}

      _ ->
        {s, sid} = clean_start(s, id)
        {s, sid, item(s, sid), true}
    end
  end

  @doc "clean_end/2 that also returns the item: `{s, start_id, item}`."
  def clean_end_item(%{items: items} = s, id) do
    case items do
      %{^id => itm(id: own, len: 1) = it} ->
        {s, own, it}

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

  def countable?(it), do: Content.countable?(itm(it, :content))

  defguardp extendable(content)
            when is_binary(content) or elem(content, 0) in [:any, :any_chunks]

  @doc """
  Typing fast path: appends `content` (text or `{:any, values}`) to `lid`, the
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
      when extendable(lc) ->
        b = branch(s, bid)

        if get_state(s, c) == k + len and Content.mergeable?(lc, content) and alive?(s, b),
          do: extend_struct(s, s.marks, b, l, content)

      _ ->
        nil
    end
  end

  def extend_own(_s, _bid, _lid, _right, _content), do: nil

  @doc """
  extend_own/5 for the only struct of an update without deletions, as typing sends them: the
  client goes on right after its last struct. `clock` is the client's state, and also where
  the struct says that it starts and what follows its origin. Returns nil when it cannot be.
  """
  def extend_received(%{subs: subs, extra: extra} = s, c, clock, right, content)
      when map_size(subs) == 0 and not is_map_key(extra, :undo) and
             not is_map_key(extra, :no_extend) do
    with {_, k} = lid <- find_start(s, {c, clock - 1}),
         itm(
           deleted: false,
           content: lc,
           redone: nil,
           origin: origin,
           parent: bid,
           parent_sub: nil,
           right: ^right,
           right_origin: ^right
         ) = l
         when extendable(lc) <- item(s, lid),
         b = branch(s, bid),
         true <- Content.mergeable?(lc, content) and alive?(s, b) do
      s = extend_struct(s, Map.delete(s.marks, bid), b, l, content)
      # (what took something in looks at the struct before it again, see try_merge_left/2)
      if origin == {c, k - 1}, do: try_merge_left(s, lid), else: s
    else
      _ -> nil
    end
  end

  def extend_received(_s, _c, _clock, _right, _content), do: nil

  # `content` goes onto the end of struct `l`, the last of its client, in the branch `b`
  defp extend_struct(s, marks, b, itm(id: {c, k} = id, len: len) = l, content) do
    plen = Content.len(content)
    merged = Content.merge(itm(l, :content), content)
    units = if is_binary(content), do: Yex.Pure.Text.str_len(s, content), else: plen
    b = %{b | len: b.len + plen, ilen: b.ilen + units}

    %{
      s
      | txn: touched_txn(s.txn, c),
        marks: marks,
        items: Map.put(s.items, id, itm(l, len: len + plen, content: merged)),
        sv: Map.put(s.sv, c, k + len + plen),
        branches: Map.put(s.branches, b.bid, b)
    }
  end

  # whether the type of a branch is there
  defp alive?(_s, nil), do: false
  defp alive?(s, b), do: not branch_deleted?(s, b)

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
        content: Content.own(rc),
        len: itm(it, :len) - offset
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

    {add_struct(s, gc), itm(it, :id)}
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
      items = link_between(s.items, id, left_it, right_it)
      start = if left_it, do: b.start, else: id

      b = count_in(%{b | start: start}, s, it)

      {items, index, sv, txn, dsx} = struct_fields(s, items, it, new?)

      s =
        %{
          s
          | items: items,
            index: index,
            sv: sv,
            txn: txn,
            dsx: dsx,
            marks: Map.delete(s.marks, parent),
            branches: Map.put(branches, parent, b)
        }
        |> indexed(it)
        |> integrate_content(it)
        |> add_changed(parent, nil)

      {if(branch_deleted?(s, b), do: delete(s, id), else: s), id}
    else
      integrate_general(s, it)
    end
  end

  # what a live struct adds to its list's length and index length, nil when nothing
  defp len_add(_s, itm(deleted: true)), do: nil
  defp len_add(%{offset_kind: :utf16}, itm(content: u, len: l)) when is_binary(u), do: {l, l}

  defp len_add(_s, itm(content: u, len: l)) when is_binary(u), do: {l, byte_size(u)}

  defp len_add(s, it) do
    if countable?(it), do: {itm(it, :len), Yex.Pure.Text.index_len(s, it)}
  end

  defp link_between(items, id, left_it, right_it) do
    items =
      if left_it, do: Map.put(items, itm(left_it, :id), itm(left_it, right: id)), else: items

    if right_it, do: Map.put(items, itm(right_it, :id), itm(right_it, left: id)), else: items
  end

  defp branch_deleted?(_s, %{bid: {:root, _}}), do: false
  defp branch_deleted?(s, %{bid: {:item, pid}}), do: itm(item(s, pid), :deleted)

  defp integrate_general(%{items: items} = s, it) do
    itm(id: id, parent: parent, parent_sub: key) = it
    s = if key == nil, do: clear_marks(s, parent), else: s
    b = branch(s, parent)

    left_it = if itm(it, :left), do: Map.fetch!(items, itm(it, :left))
    right_it = if itm(it, :right), do: Map.fetch!(items, itm(it, :right))

    {s, it, left_it} = place(s, it, left_it, right_it, b)
    {s, items, it, b} = link_left(s, items, it, left_it, b)
    {items, b, replaced} = link_right(items, it, b)

    b = if key == nil, do: count_in(b, s, it), else: b
    {items, index, sv, txn, dsx} = struct_fields(s, items, it, false)
    branches = Map.put(s.branches, b.bid, b)

    # (written once)
    s =
      indexed(
        %{s | items: items, index: index, sv: sv, txn: txn, dsx: dsx, branches: branches},
        it
      )

    s = if replaced, do: delete(s, replaced), else: s
    s = s |> integrate_content(it) |> add_changed(parent, key)

    if branch_deleted?(s, b) or (key != nil and itm(it, :right) != nil),
      do: {delete(s, id), id},
      else: {s, id}
  end

  @doc "The branch with what the new struct adds to its lengths."
  def count_in(b, s, it) do
    case len_add(s, it) do
      nil -> b
      {l, il} -> %{b | len: b.len + l, ilen: b.ilen + il}
    end
  end

  # is there anything between the neighbours the item came with?
  defp conflict?(_it, nil, nil), do: true
  defp conflict?(_it, nil, right_it), do: itm(right_it, :left) != nil
  defp conflict?(it, left_it, _right_it), do: itm(left_it, :right) != itm(it, :right)

  defp first_conflict(s, itm(parent_sub: nil), nil, b), do: {s, b.start}
  defp first_conflict(s, itm(parent: p, parent_sub: k), nil, b), do: first_entry(s, k, {p, k}, b)
  defp first_conflict(s, _it, left_it, _b), do: {s, itm(left_it, :right)}

  # (in structs)
  @long_walk 16

  # settles the item's left neighbour
  defp place(s, it, left_it, right_it, b) do
    if conflict?(it, left_it, right_it) do
      {s, left} = left_among(s, it, left_it, b)

      cond do
        left == itm(it, :left) -> {s, it, left_it}
        left == nil -> {s, itm(it, left: nil), nil}
        true -> {s, itm(it, left: left), item(s, left)}
      end
    else
      {s, it, left_it}
    end
  end

  # finds it among the conflicting ones
  defp left_among(s, it, left_it, b) do
    row = {itm(it, :parent), itm(it, :parent_sub)}

    case s.txn do
      %{rows: %{^row => %RowIndex{} = index}} ->
        {charge(s, @tree_steps), RowIndex.left_of(index, s, it)}

      _ ->
        {s, first} = first_conflict(s, it, left_it, b)
        {left, steps} = walk(s, it, first)
        {if(steps > @long_walk, do: note_walk(s, row, steps, b), else: s), left}
    end
  end

  defp walk(s, it, o) do
    case pass_siblings(s.items, o, itm(it, :left), it, 0) do
      {left, nil, steps} -> {left, steps}
      {left, nested, _} -> pass_nested(s, nested, left, visited(s.items, o, nested, %{}), it)
    end
  end

  # The long walks of an update are counted by row. When building the index of a row (see
  # RowIndex) would cost little beside them, `rows` of the transaction has it from then on
  # instead of `{steps so far, steps to try at}`. It only lives while the structs of one
  # update go in: until then every change of a row goes through indexed/2 or split_item/3.
  @many_steps 4096

  defp note_walk(%{txn: nil} = s, _row, _steps, _b), do: s

  defp note_walk(s, {_, key} = row, steps, b) do
    %{txn: txn} = s = charge(s, steps)
    {sum, try_at} = Map.get(txn.rows, row, {0, @many_steps})
    sum = sum + steps

    noted =
      if sum >= try_at do
        {s, first} = if key == nil, do: {s, b.start}, else: first_entry(s, key, row, b)
        RowIndex.build(s, first, sum) || {sum, 2 * sum}
      else
        {sum, try_at}
      end

    %{s | txn: %{txn | rows: Map.put(txn.rows, row, noted)}}
  end

  # adds a struct that is in its place now to the index of its row
  defp indexed(%{txn: %{rows: rows}} = s, _it) when rows == %{}, do: s

  defp indexed(%{txn: %{rows: rows} = txn} = s, itm(parent: parent, parent_sub: key, id: id)) do
    row = {parent, key}

    case rows do
      %{^row => %RowIndex{} = index} ->
        index = RowIndex.add(index, s, item(s, id))
        charge(%{s | txn: %{txn | rows: %{rows | row => index}}}, @tree_steps)

      _ ->
        s
    end
  end

  defp indexed(s, _it), do: s

  defp index_split(%{txn: %{rows: rows}} = s, _left, _right) when rows == %{}, do: s

  defp index_split(%{txn: %{rows: rows} = txn} = s, itm(id: id, parent: parent) = left, right) do
    row = {parent, itm(left, :parent_sub)}

    case rows do
      %{^row => %RowIndex{} = index} ->
        index = RowIndex.split(index, s, id, right)
        charge(%{s | txn: %{txn | rows: %{rows | row => index}}}, @tree_steps)

      _ ->
        s
    end
  end

  defp index_split(s, _left, _right), do: s

  @doc "To be called when the structs of an update are in."
  def forget_rows(%{txn: %{rows: rows} = txn} = s) when rows != %{},
    do: %{s | txn: %{txn | rows: %{}}}

  def forget_rows(s), do: s

  defp link_left(s, items, itm(id: id, parent_sub: nil) = it, nil, b),
    do: {s, items, itm(it, right: b.start), %{b | start: id}}

  defp link_left(s, items, it, nil, b) do
    itm(parent: parent, parent_sub: key) = it
    {s, first} = first_entry(s, key, {parent, key}, b)
    {s, items, itm(it, right: first), b}
  end

  defp link_left(s, items, itm(id: id) = it, itm(id: lid, right: right) = left_it, b),
    do: {s, Map.put(items, lid, itm(left_it, right: id)), itm(it, right: right), b}

  # also returns the entry that `it` takes the place of, if it is its key's last now
  defp link_right(items, itm(right: nil, parent_sub: nil), b), do: {items, b, nil}

  defp link_right(items, itm(id: id, left: left, right: nil, parent_sub: key), b),
    do: {items, %{b | map: Map.put(b.map, key, id)}, left}

  defp link_right(items, itm(id: id, right: r), b),
    do: {Map.put(items, r, itm(Map.fetch!(items, r), left: id)), b, nil}

  # The first of all entries that the item's key has had. The branch knows the last one, and
  # from there it is a walk over all of them. An update can hold any number of entries that
  # name no other, each of which needs the first: the transaction keeps where a long walk
  # ended, and the next one starts there. (Entries never leave the row within a transaction,
  # so the first one is always to the left of any other.)
  defp first_entry(s, key, row, b) do
    case s.txn do
      %{firsts: %{^row => id}} ->
        {first, steps} = leftmost(s.items, id, 0)
        {if(steps > 0, do: keep_first(s, row, first), else: s), first}

      _ ->
        {first, steps} = leftmost(s.items, Map.get(b.map, key), 0)
        {if(steps > @long_walk, do: keep_first(s, row, first), else: s), first}
    end
  end

  defp keep_first(%{txn: nil} = s, _row, _first), do: s

  defp keep_first(%{txn: txn} = s, row, first),
    do: %{s | txn: %{txn | firsts: Map.put(txn.firsts, row, first)}}

  defp leftmost(_items, nil, steps), do: {nil, steps}

  defp leftmost(items, id, steps) do
    case items do
      %{^id => itm(left: nil)} -> {id, steps}
      %{^id => itm(left: l)} -> leftmost(items, l, steps + 1)
    end
  end

  # The YATA conflict walk goes right from `o`, up to the item's right neighbour, and gives
  # the neighbour on the left, `left` so far. Most conflicts are among structs inserted at
  # the same place, which the walk settles by itself. It stops at the first one inserted
  # after another struct: `{left, that one, steps}`.
  defp pass_siblings(_items, nil, left, _it, steps), do: {left, nil, steps}
  defp pass_siblings(_items, o, left, itm(right: o), steps), do: {left, nil, steps}

  defp pass_siblings(items, o, left, it, steps) do
    %{^o => itm(right: next) = other} = items

    case against(other, it) do
      :pass -> pass_siblings(items, next, o, it, steps + 1)
      :look_on -> pass_siblings(items, next, left, it, steps + 1)
      :stop -> {left, nil, steps}
      :nested -> {left, o, steps}
    end
  end

  # From there on, a struct whose origin was met past `left` belongs to it and says nothing
  # yet, one whose origin was met before goes to the left of the item, and one whose origin
  # was not met ends the walk. `seen`: the structs met, with their order.
  # Gives the neighbour on the left and the number of steps.
  defp pass_nested(_s, nil, left, seen, _it), do: {left, map_size(seen)}
  defp pass_nested(_s, o, left, seen, itm(right: o)), do: {left, map_size(seen)}

  defp pass_nested(s, o, left, seen, it) do
    itm(right: next) = other = item(s, o)

    step =
      case against(other, it) do
        :nested -> against_origin(Map.get(seen, find_start(s, itm(other, :origin))), left, seen)
        step -> step
      end

    case step do
      :pass -> pass_nested(s, next, o, Map.put(seen, o, map_size(seen)), it)
      :look_on -> pass_nested(s, next, left, Map.put(seen, o, map_size(seen)), it)
      :stop -> {left, map_size(seen)}
    end
  end

  @compile {:inline, against: 2, against_origin: 3}
  defp against(itm(id: {oc, _}, origin: org, right_origin: oro), itm(origin: org) = it) do
    itm(id: {c, _}, right_origin: ro) = it

    cond do
      oc < c -> :pass
      ro == oro -> :stop
      true -> :look_on
    end
  end

  defp against(itm(origin: nil), _it), do: :stop
  defp against(_other, _it), do: :nested

  defp against_origin(nil, _left, _seen), do: :stop

  defp against_origin(at, left, seen) do
    case seen do
      %{^left => left_at} when at <= left_at -> :pass
      _ -> :look_on
    end
  end

  defp visited(_items, stop, stop, seen), do: seen

  defp visited(items, o, stop, seen),
    do:
      visited(
        items,
        itm(:erlang.map_get(o, items), :right),
        stop,
        Map.put(seen, o, map_size(seen))
      )

  defp integrate_content(s, itm(content: {:type, kind, tag}, id: id)) do
    bid = {:item, id}

    case branch(s, bid) do
      nil -> s |> put_branch(bid, new_branch(bid, kind, tag)) |> note_weak(kind, bid)
      _ -> s
    end
  end

  defp integrate_content(s, itm(content: {:doc, guid, opts}, id: id)) do
    Yex.Pure.Subdocs.integrate(s, id, guid, opts)
  end

  defp integrate_content(s, itm(content: {:deleted}, id: id)) do
    # ContentDeleted integrates as a deletion
    mark_deleted(s, item(s, id))
  end

  # like yrs's `has_formatting`: a type that ever held a format is cleaned up after remote
  # changes (Text.cleanup_formatting/1)
  defp integrate_content(s, itm(content: {:format, _, _}, parent: p, id: id)) do
    s =
      case s.branches do
        %{^p => %{fmt: true}} -> s
        %{^p => b} -> s |> put_branch(p, with_formats(b)) |> note_formats()
        _ -> s
      end

    case s.txn do
      nil -> s
      t -> %{s | txn: %{t | format_cleanup: [id | t.format_cleanup]}}
    end
  end

  defp integrate_content(s, _), do: s

  @doc "Keeps the ids of the weak links in extra :weak, for the events about what they refer to."
  def note_weak(s, :weak_link, bid),
    do: %{s | extra: Map.update(s.extra, :weak, [bid], &[bid | &1])}

  def note_weak(s, _kind, _bid), do: s

  @doc "Notes that some type of the document has held formats (`fmt` of its branch)."
  def note_formats(%{extra: %{fmt: true}} = s), do: s
  def note_formats(s), do: %{s | extra: Map.put(s.extra, :fmt, true)}

  def update_item(s, id, fun), do: put_item(s, fun.(item(s, id)))

  @doc """
  The struct a redo made of `it`, or nil. yrs keeps that link on the struct, which its
  undo manager keeps from the garbage collection; here the collection may take the
  struct, so the links are also kept aside: extra :redone, client => {ClockIndex of the
  clocks they start at, %{clock => {len, id}}}.
  """
  def redone(s, it) do
    case itm(it, :redone) do
      nil -> linked_redone(s, itm(it, :id))
      r -> r
    end
  end

  defp linked_redone(%{extra: %{redone: links}}, {c, k}) do
    with %{^c => {starts, links}} <- links,
         at when at != nil <- ClockIndex.floor(starts, k),
         %{^at => {len, {rc, rk}}} when k < at + len <- links do
      {rc, rk + k - at}
    else
      _ -> nil
    end
  end

  defp linked_redone(_s, _id), do: nil

  def put_redone(s, it, rid) do
    {c, k} = itm(it, :id)
    s = put_item(s, itm(it, redone: rid))
    links = Map.get(s.extra, :redone, %{})
    of_client = Map.get_lazy(links, c, fn -> {ClockIndex.new(), %{}} end)
    links = Map.put(links, c, put_link(of_client, k, itm(it, :len), rid))
    %{s | extra: Map.put(s.extra, :redone, links)}
  end

  # a new link takes the place of what others say about its clocks
  defp put_link({starts, links} = of_client, k, len, id) do
    at = ClockIndex.floor(starts, k + len - 1)

    case links do
      %{^at => {alen, {c, ak}}} when at + alen > k ->
        after_ = at + alen - (k + len)

        {ClockIndex.delete(starts, at), Map.delete(links, at)}
        |> add_link(at, k - at, {c, ak})
        |> add_link(k + len, after_, {c, ak + k + len - at})
        |> put_link(k, len, id)

      _ ->
        add_link(of_client, k, len, id)
    end
  end

  defp add_link(of_client, _k, len, _id) when len <= 0, do: of_client

  defp add_link({starts, links}, k, len, id),
    do: {ClockIndex.insert(starts, k), Map.put(links, k, {len, id})}

  # ---------------------------------------------------------------- delete

  def delete(s, id) do
    it = item(s, id)

    if itm(it, :deleted) do
      s
    else
      s = if itm(it, :parent_sub) == nil, do: uncount(s, it), else: s
      delete_rest(s, it)
    end
  end

  # takes a list item that goes away off its branch's lengths
  defp uncount(s, itm(parent: parent, len: len) = it) do
    case s.branches do
      %{^parent => b} = branches ->
        if countable?(it) do
          b = %{b | len: b.len - len, ilen: b.ilen - Yex.Pure.Text.index_len(s, it)}
          %{s | marks: Map.delete(s.marks, parent), branches: Map.put(branches, b.bid, b)}
        else
          clear_marks(s, parent)
        end

      _ ->
        clear_marks(s, parent)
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
    s
    |> mark_deleted(it)
    |> add_changed(itm(it, :parent), itm(it, :parent_sub))
    |> delete_content(it)
  end

  # `it` is deleted now, which also goes to the delete sets of the transaction and the store
  defp mark_deleted(s, itm(id: {c, k} = id, len: len) = it) do
    %{
      s
      | items: Map.put(s.items, id, itm(it, deleted: true)),
        txn: deleted_txn(s.txn, c, k, len),
        dsx: deleted_dsx(s.dsx, c, k, len)
    }
  end

  defp delete_content(s, itm(content: {:type, _, _}, id: id)) do
    bid = {:item, id}

    case branch(s, bid) do
      nil ->
        s

      b ->
        s = delete_list(s, bid, b.start)
        # (delete/2 leaves alone what is deleted already)
        s = Enum.reduce(branch(s, bid).map, s, fn {_k, iid}, s -> delete(s, iid) end)

        case s.txn do
          nil -> s
          t -> %{s | txn: %{t | changed: Map.delete(t.changed, bid)}}
        end
    end
  end

  defp delete_content(s, itm(content: {:doc, _, _}, id: id)), do: Yex.Pure.Subdocs.delete(s, id)
  defp delete_content(s, _), do: s

  # everything in the list of a type that goes away
  defp delete_list(s, _bid, nil), do: s

  defp delete_list(s, bid, start) do
    {s, len, ilen} = walk_delete(clear_marks(s, bid), bid, start, 0, 0)

    if len == 0 and ilen == 0,
      do: s,
      else: update_branch(s, bid, &%{&1 | len: &1.len - len, ilen: &1.ilen - ilen})
  end

  # `len` and `ilen`: what the type's lengths have to go down by, once for all of it
  defp walk_delete(s, _bid, nil, len, ilen), do: {s, len, ilen}

  defp walk_delete(s, bid, id, len, ilen) do
    case item(s, id) do
      itm(deleted: true, right: right) ->
        walk_delete(s, bid, right, len, ilen)

      itm(parent: ^bid, parent_sub: nil, len: l) = it ->
        {len, ilen} =
          if countable?(it),
            do: {len + l, ilen + Yex.Pure.Text.index_len(s, it)},
            else: {len, ilen}

        s = delete_rest(s, it)
        walk_delete(s, bid, itm(item(s, id), :right), len, ilen)

      # (from a malformed update)
      _ ->
        s = delete(s, id)
        walk_delete(s, bid, itm(item(s, id), :right), len, ilen)
    end
  end

  # ---------------------------------------------------------------- transaction bookkeeping

  defp deleted_txn(nil, _c, _k, _len), do: nil

  defp deleted_txn(%{ds: ds} = t, c, k, len) do
    case ds do
      %{^c => ranges} -> %{t | ds: %{ds | c => [{k, len} | ranges]}}
      _ -> %{t | ds: Map.put(ds, c, [{k, len}]), ds_order: [c | t.ds_order]}
    end
  end

  def add_changed(%{txn: nil} = s, _p, _sub), do: s

  # changed types only feed observers and undo managers: skip the bookkeeping without them
  def add_changed(%{subs: subs, extra: extra} = s, _p, _sub)
      when map_size(subs) == 0 and not is_map_key(extra, :undo),
      do: s

  def add_changed(%{txn: t} = s, parent, sub) do
    # Only record if the parent was not created in this transaction
    if created_here?(s, t.before_state, parent) do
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

  @doc "Whether the type `bid` was created since the state vector `before`, or is deleted."
  def created_here?(s, before, bid) do
    case branch(s, bid) do
      %{bid: {:item, {c, k} = pid}} ->
        k >= Map.get(before, c, 0) or
          case find_start(s, pid) do
            nil -> false
            start -> itm(item(s, start), :deleted)
          end

      _ ->
        false
    end
  end

  # ---------------------------------------------------------------- delete sets

  @doc "Sorts and merges ranges of a delete set map."
  def normalize_ds(ds) do
    if ds |> Map.values() |> all_normalized?(),
      do: ds,
      else: Map.new(ds, fn {c, ranges} -> {c, merge_ranges(ranges)} end)
  end

  defp all_normalized?([]), do: true
  defp all_normalized?([ranges | rest]), do: normalized?(ranges) and all_normalized?(rest)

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

  @doc "A normalized delete set to look up many ids in, with ds_covers?/2."
  def ds_lookup(ds), do: Map.new(ds, fn {c, ranges} -> {c, List.to_tuple(ranges)} end)

  def ds_covers?(lookup, {c, k}) do
    case lookup do
      %{^c => ranges} -> covered?(ranges, k, 1, tuple_size(ranges))
      _ -> false
    end
  end

  defp covered?(_ranges, _k, lo, hi) when lo > hi, do: false

  defp covered?(ranges, k, lo, hi) do
    mid = div(lo + hi, 2)

    case :erlang.element(mid, ranges) do
      {start, _} when k < start -> covered?(ranges, k, lo, mid - 1)
      {start, len} when k >= start + len -> covered?(ranges, k, mid + 1, hi)
      _ -> true
    end
  end

  # The store's delete set is kept incrementally: every path that marks a struct
  # deleted adds it there, and commit folds the pending ranges in.
  defp deleted_dsx({ds, pend}, c, k, len) when len > 0, do: {ds, [{c, k, len} | pend]}
  defp deleted_dsx(dsx, _c, _k, _len), do: dsx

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
      ranges = merge_ranges(ranges)

      case acc do
        %{^c => old} -> %{acc | c => add_ranges(ranges, old)}
        _ -> Map.put(acc, c, ranges)
      end
    end)
  end

  # merge_ranges/1 of two lists that are merged already. What comes after the last of the
  # first list is shared with the second, which can be long.
  defp add_ranges([], old), do: old
  defp add_ranges(new, []), do: new

  defp add_ranges([{k, l} = n | rest] = new, [{ok, ol} = o | old_rest] = old) do
    cond do
      ok + ol < k ->
        [o | add_ranges(new, old_rest)]

      k + l < ok ->
        [n | add_ranges(rest, old)]

      true ->
        from = min(k, ok)
        joined = {from, max(k + l, ok + ol) - from}
        add_ranges(join_first(joined, rest), old_rest)
    end
  end

  defp join_first({k, l}, [{k2, l2} | rest]) when k2 <= k + l,
    do: join_first({k, max(l, k2 + l2 - k)}, rest)

  defp join_first(range, rest), do: [range | rest]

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

    # the highest client first, as in every update
    clients = Map.keys(ds) |> Enum.concat(Map.keys(pend_by)) |> Enum.uniq() |> Enum.sort(:desc)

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
        ClockIndex.fold_desc(idx, nil, [], &{:cont, add_deleted(items, {client, &1}, &2)})

      if ranges == [], do: acc, else: Map.put(acc, client, ranges)
    end)
  end

  defp add_deleted(items, {_, k} = id, acc) do
    case {items, acc} do
      {%{^id => itm(deleted: true, len: len)}, [{pk, pl} | rest]} when k + len == pk ->
        [{k, pl + len} | rest]

      {%{^id => itm(deleted: true, len: len)}, _} ->
        [{k, len} | acc]

      _ ->
        acc
    end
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
      {_, k} = sid when k < end_clock ->
        it = item(s, sid)

        s =
          if itm(it, :deleted) and itm(it, :content) not in [{:gc}, {:deleted}],
            do: gc_item(s, it, false),
            else: s

        next = k + itm(it, :len)
        if next < end_clock, do: gc_range(s, client, next, end_clock), else: s

      _ ->
        s
    end
  end

  def gc_item(s, it, parent_gcd) do
    {s, it} = gc_content(s, it)

    if parent_gcd do
      # (what was redone is in extra :redone: on the struct, the link would spread to the
      # others that the struct merges with)
      s
      |> forget_entry(it)
      |> put_item(
        itm(it,
          content: {:gc},
          parent: nil,
          parent_sub: nil,
          left: nil,
          right: nil,
          origin: nil,
          right_origin: nil,
          redone: nil
        )
      )
    else
      put_item(s, itm(it, content: {:deleted}))
    end
  end

  # A malformed update can put an entry of one map into the list of another type. When that
  # type is collected, the map must not name the entry any more.
  defp forget_entry(s, itm(parent_sub: nil)), do: s

  defp forget_entry(s, itm(id: id, parent: parent, parent_sub: key)) do
    case s.branches do
      %{^parent => %{map: %{^key => ^id}}} ->
        update_branch(s, parent, &%{&1 | map: Map.delete(&1.map, key)})

      _ ->
        s
    end
  end

  defp gc_content(s, itm(content: {:type, _, _}, id: id)) do
    bid = {:item, id}

    case branch(s, bid) do
      nil ->
        {s, item(s, id)}

      b ->
        s = gc_chain(%{s | branches: Map.delete(s.branches, bid)}, b.start)
        s = Enum.reduce(b.map, s, fn {_k, iid}, s -> gc_chain(s, iid, :left) end)
        # (its neighbours in the list can have changed)
        {s, item(s, id)}
    end
  end

  defp gc_content(s, it), do: {s, it}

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

            # (only a malformed update puts one that is still there into a type that is gone)
            true ->
              {c, k} = itm(it, :id)
              it = itm(it, deleted: true)
              s = %{s | dsx: deleted_dsx(s.dsx, c, k, itm(it, :len))}
              s |> put_item(it) |> gc_item(it, true)
          end

        gc_chain(s, next, dir)
    end
  end

  @doc """
  try_merge_left/2 for the structs of the client in `[k, stop)`, the first of which starts at
  `k`. The oldest goes first, so that a long run grows at its end.
  """
  def merge_new(s, client, k, stop), do: merge_new(s, client, k, stop, nil)

  # `prev`: the struct before the one at `k`, when that was one of these too. It can merge
  # into the one before it no better for what it took in, so one look at each is enough.
  defp merge_new(s, _client, k, stop, _prev) when k >= stop, do: s

  defp merge_new(%{items: items} = s, client, k, stop, prev) do
    itm(id: id, len: len, content: content, origin: o) = it = :erlang.map_get({client, k}, items)

    # (as in try_merge_left/2)
    candidate =
      case o do
        {^client, ok} when ok == k - 1 -> true
        _ -> content == {:gc}
      end

    cond do
      not candidate ->
        merge_new(s, client, k + len, stop, it)

      prev == nil ->
        s = try_merge_left(s, id)
        merge_new(s, client, k + len, stop, Map.get(s.items, id))

      mergeable?(prev, it) ->
        s = merge_right(s, prev, it)
        merge_new(s, client, k + len, stop, item(s, itm(prev, :id)))

      true ->
        merge_new(s, client, k + len, stop, it)
    end
  end

  @doc """
  try_merge_left/2, the oldest first, for the structs of the client that hold clocks from
  `from` on and start before `to` (`nil` = no bound).
  """
  def merge_between(s, client, from, to) do
    case find_start(s, {client, from}) do
      {_, k} ->
        stop = get_state(s, client)
        stop = if to, do: min(to, stop), else: stop
        {ids, runs, gone} = collected_runs(s.items, client, k, stop, [], [], [])
        ids |> :lists.reverse() |> merge_left_each(join_runs(s, client, runs, gone))

      nil ->
        s
    end
  end

  defp merge_left_each([], s), do: s
  defp merge_left_each([id | rest], s), do: merge_left_each(rest, try_merge_left(s, id))

  # A deleted type leaves as many collected structs as there was in it, and these always
  # merge: each run goes into its first struct at once. `runs` are those structs, `gone` the
  # starts that they took in and `ids` (descending) the structs that are left.
  defp collected_runs(_items, _c, k, stop, ids, runs, gone) when k >= stop,
    do: {ids, runs, gone}

  defp collected_runs(items, c, k, stop, ids, runs, gone) do
    case :erlang.map_get({c, k}, items) do
      itm(content: {:gc}, len: len) = it ->
        case collected_run(items, c, k + len, stop, it, gone) do
          {^it, next, gone} ->
            collected_runs(items, c, next, stop, [{c, k} | ids], runs, gone)

          {it, next, gone} ->
            collected_runs(items, c, next, stop, [{c, k} | ids], [it | runs], gone)
        end

      itm(len: len) ->
        collected_runs(items, c, k + len, stop, [{c, k} | ids], runs, gone)
    end
  end

  defp collected_run(_items, _c, k, stop, left, gone) when k >= stop, do: {left, k, gone}

  defp collected_run(items, c, k, stop, left, gone) do
    case :erlang.map_get({c, k}, items) do
      itm(content: {:gc}, len: len) = it ->
        collected_run(items, c, k + len, stop, merged(left, it), [k | gone])

      _ ->
        {left, k, gone}
    end
  end

  defp join_runs(s, _c, [], []), do: s

  defp join_runs(s, c, runs, gone) do
    items = Enum.reduce(gone, s.items, &Map.delete(&2, {c, &1}))
    items = Enum.reduce(runs, items, fn itm(id: id) = it, items -> %{items | id => it} end)
    index = %{s.index | c => ClockIndex.delete_all(:erlang.map_get(c, s.index), gone)}
    %{s | items: items, index: index}
  end

  @doc "Try to merge struct at id with its left neighbours (in client order)."
  def try_merge_left(s, {client, clock} = id) do
    case s.items do
      # an item can only merge into its left neighbour if that is its origin (see mergeable?/2)
      %{^id => itm(content: c, origin: o)}
      when c != {:gc} and (o == nil or elem(o, 1) != clock - 1 or elem(o, 0) != client) ->
        s

      %{^id => _} when clock > 0 ->
        do_try_merge_left(s, id)

      _ ->
        s
    end
  end

  defp do_try_merge_left(s, id) do
    case clock_neighbour(s, id) do
      nil ->
        s

      lid ->
        left = item(s, lid)
        right = item(s, id)

        if mergeable?(left, right),
          do: s |> merge_right(left, right) |> try_merge_left(lid),
          else: s
    end
  end

  defp clock_neighbour(%{items: items} = s, {client, clock} = id) do
    # the list neighbour is almost always the clock neighbour: skip the index lookup
    with %{^id => itm(left: {^client, lk} = l)} <- items,
         %{^l => itm(len: ll)} when lk + ll == clock <- items do
      l
    else
      _ -> find_start(s, {client, clock - 1})
    end
  end

  # `right` becomes part of `left`
  defp merge_right(s, itm(id: lid) = left, itm(id: id, right: rr, parent: parent) = right) do
    itm(content: content) = merged = merged(left, right)
    {client, clock} = id
    items = s.items |> Map.delete(id) |> Map.put(lid, merged)

    items =
      if rr != nil and content != {:gc},
        do: Map.put(items, rr, itm(:erlang.map_get(rr, items), left: lid)),
        else: items

    %{
      s
      | items: items,
        index: %{s.index | client => ClockIndex.delete(:erlang.map_get(client, s.index), clock)},
        branches: move_entry(s.branches, parent, itm(right, :parent_sub), id, lid)
    }
  end

  defp merged(left, right) do
    itm(left,
      len: itm(left, :len) + itm(right, :len),
      content: Content.merge(itm(left, :content), itm(right, :content)),
      right: itm(right, :right)
    )
  end

  # the entry `from` of a map goes on as part of `to`
  defp move_entry(branches, _parent, nil, _from, _to), do: branches

  defp move_entry(branches, parent, key, from, to) do
    case branches do
      %{^parent => %{map: %{^key => ^from} = map} = b} ->
        Map.put(branches, b.bid, %{b | map: %{map | key => to}})

      _ ->
        branches
    end
  end

  # `last_id(it) == id`, without making that id
  defp ends_with?(itm(id: {c, k}, len: len), {c, last}), do: k + len - 1 == last
  defp ends_with?(_it, _id), do: false

  defp mergeable?(itm(content: {:gc}), itm(content: {:gc})), do: true
  defp mergeable?(itm(content: {:gc}), _), do: false
  defp mergeable?(_, itm(content: {:gc})), do: false

  defp mergeable?(l, r) do
    ends_with?(l, itm(r, :origin)) and itm(l, :right) == itm(r, :id) and
      itm(l, :right_origin) == itm(r, :right_origin) and
      itm(l, :deleted) == itm(r, :deleted) and itm(l, :redone) == nil and itm(r, :redone) == nil and
      itm(l, :parent) == itm(r, :parent) and itm(l, :parent_sub) == itm(r, :parent_sub) and
      Content.mergeable?(itm(l, :content), itm(r, :content))
  end
end
