defmodule Yex.Pure.Bulk do
  @moduledoc false
  # Takes in structs of one client that need nothing but to be put in their place, as nearly
  # all of a stored document do: both neighbours are there, nothing was inserted between
  # them, and nothing has to be split. `Store.integrate/3` writes the store for each struct.
  # Here what they change is carried along and written once, at the end of the run. Whatever
  # is not that simple ends the run and is left to the caller, which takes it in as usual.
  import Yex.Pure.Item
  alias Yex.Pure.{ClockIndex, Store}

  @compile {:inline, own_left: 4, ends_at: 2, content?: 1}

  @doc """
  Takes in decoded structs from the front of `structs`, all of one client, and returns
  `{store, those left, the clock of the last one taken}`, or nil when it took none. The first
  of those left has yet to be looked at.
  """
  # (one struct is no run: a keystroke)
  def take(
        %Store{txn: %{rows: rows}, subs: subs, marks: marks, extra: extra} = s,
        [%{id: {client, _}}, _ | _] = structs
      )
      when rows == %{} and subs == %{} and marks == %{} and not is_map_key(extra, :undo) do
    state = Store.get_state(s, client)
    ctx = {s, client, state}
    # what the run adds, the last first: the starts of its structs, deletions as `{clock, len}`,
    # these together with collected structs, and formats
    acc = {[], [], [], []}

    case run(structs, ctx, s.items, s.branches, state, nil, nil, acc) do
      {_items, _branches, ^state, _acc, _left} ->
        nil

      {items, branches, state, {[last | _], _, _, _} = acc, left} ->
        {write(s, client, items, branches, state, acc), left, last}
    end
  end

  def take(_s, _structs), do: nil

  # `k`: the client's state. `b`: the branch `bid`, newer than the one in `branches`.
  defp run(
         [%{kind: :item, id: {_, k} = id, len: len} = st | rest] = q,
         ctx,
         items,
         branches,
         k,
         bid,
         b,
         acc
       )
       when len > 0 do
    %{origin: o, right_origin: ro, content: content} = st

    with true <- content?(content),
         {:ok, left} <- left_item(o, ctx, items, k, acc),
         {:ok, right} <- right_item(ro, ctx, items, k),
         {:ok, parent, key} <- parent(left, right, st),
         # equal ids as one tuple (see Store.find_start/2)
         parent = if(parent == bid, do: bid, else: parent),
         {branches, b} <-
           if(parent == bid, do: {branches, b}, else: switch(branches, bid, b, parent, items)),
         true <- fits?(key, left, right, ro, b) do
      lid = if left != nil, do: itm(left, :id)
      o = if o == lid, do: lid, else: o
      ro = if right != nil, do: itm(right, :id)
      ulen = Store.string_bytes(content)

      it =
        itm(
          id: id,
          len: len,
          left: lid,
          right: ro,
          origin: o,
          right_origin: ro,
          parent: parent,
          parent_sub: key,
          content: content,
          ulen: ulen
        )

      b = place(b, key, it, lid, elem(ctx, 0))
      items = if left != nil, do: Map.put(items, lid, itm(left, right: id)), else: items
      items = if right != nil, do: Map.put(items, ro, itm(right, left: id)), else: items
      {it, branches, b, acc} = add_content(content, it, branches, b, acc)
      run(rest, ctx, Map.put(items, id, it), branches, k + len, parent, b, acc)
    else
      _ -> stop(q, items, branches, k, bid, b, acc)
    end
  end

  defp run(
         [%{kind: :gc, id: {client, k} = id, len: len} | rest],
         ctx,
         items,
         branches,
         k,
         bid,
         b,
         acc
       )
       when len > 0 do
    {starts, dels, gone, formats} = acc
    items = Map.put(items, id, itm(id: id, len: len, content: {:gc}, deleted: true))
    acc = {[k | starts], dels, [{client, k, len} | gone], formats}
    run(rest, ctx, items, branches, k + len, bid, b, acc)
  end

  defp run(q, _ctx, items, branches, k, bid, b, acc), do: stop(q, items, branches, k, bid, b, acc)

  defp stop(q, items, branches, k, nil, _b, acc), do: {items, branches, k, acc, q}
  defp stop(q, items, branches, k, bid, b, acc), do: {items, Map.put(branches, bid, b), k, acc, q}

  # (a document in the document, and a weak link, are more than an entry)
  defp content?({:doc, _, _}), do: false
  defp content?({:type, :weak_link, _}), do: false
  defp content?(_), do: true

  # ------------------------------------------------------------------ neighbours

  # the struct that ends with the origin
  defp left_item(nil, _ctx, _items, _k, _acc), do: {:ok, nil}

  defp left_item({c, ok} = o, {s, client, first}, items, k, {starts, _, _, _}) do
    case items do
      %{^o => itm(len: 1) = it} ->
        {:ok, it}

      _ when c == client and ok >= first and ok < k ->
        own_left(starts, items, c, ok)

      _ ->
        with %{^c => index} <- s.index,
             start when start != nil <- ClockIndex.floor(index, ok),
             do: ends_at(:erlang.map_get({c, start}, items), ok),
             else: (_ -> nil)
    end
  end

  # Mostly the struct before this one. Further back the index is faster, once it knows them.
  defp own_left(starts, items, c, ok), do: own_left(starts, items, c, ok, 16)

  defp own_left(_starts, _items, _c, _ok, 0), do: nil

  defp own_left([k | starts], items, c, ok, n) when k > ok,
    do: own_left(starts, items, c, ok, n - 1)

  defp own_left([k | _], items, c, ok, _n), do: ends_at(:erlang.map_get({c, k}, items), ok)

  defp ends_at(itm(id: {_, k}, len: len) = it, clock) when k + len == clock + 1, do: {:ok, it}
  defp ends_at(_it, _clock), do: nil

  defp right_item(nil, _ctx, _items, _k), do: {:ok, nil}

  defp right_item(ro, _ctx, items, _k) do
    case items do
      %{^ro => it} -> {:ok, it}
      _ -> nil
    end
  end

  # ------------------------------------------------------------------ parent

  defp parent(nil, nil, %{parent: {:root, _} = bid, parent_sub: key}), do: {:ok, bid, key}
  defp parent(nil, nil, %{parent: {:id, id}, parent_sub: key}), do: {:ok, {:item, id}, key}

  defp parent(left, right, %{parent: nil}) when left != nil or right != nil do
    itm(parent: parent, parent_sub: key, content: content) = left || right

    # (a neighbour that is collected takes the struct with it)
    if parent != nil and content != {:gc} and (right == nil or itm(right, :content) != {:gc}),
      do: {:ok, parent, key}
  end

  defp parent(_left, _right, _st), do: nil

  # nil when it is deleted, or not there yet
  defp switch(branches, bid, b, parent, items) do
    branches = if bid != nil, do: Map.put(branches, bid, b), else: branches

    case branches do
      %{^parent => %{item: nil} = b} -> {branches, b}
      %{^parent => %{item: id} = b} -> if alive?(items, id), do: {branches, b}
      _ -> nil
    end
  end

  defp alive?(items, id) do
    case items do
      %{^id => itm(deleted: deleted)} -> not deleted
      _ -> false
    end
  end

  # Whether there is nothing between the neighbours. An entry of a map goes behind the last
  # one of its key, which has to be deleted by then.
  defp fits?(nil, nil, _right, ro, b), do: b.start == ro
  defp fits?(nil, itm(right: r), _right, ro, _b), do: r == ro
  defp fits?(key, nil, nil, nil, b), do: not is_map_key(b.map, key)
  defp fits?(_key, itm(right: nil, deleted: true), nil, nil, _b), do: true
  defp fits?(_key, _left, _right, _ro, _b), do: false

  # ------------------------------------------------------------------ what a struct changes

  defp place(b, nil, itm(id: id) = it, left, s),
    do: Store.count_in(if(left == nil, do: %{b | start: id}, else: b), s, it)

  defp place(%{map: map} = b, key, itm(id: id), _left, _s), do: %{b | map: Map.put(map, key, id)}

  defp add_content({:deleted}, itm(id: {c, k}, len: len) = it, branches, b, acc) do
    {starts, dels, gone, formats} = acc
    acc = {[k | starts], [{k, len} | dels], [{c, k, len} | gone], formats}
    {itm(it, deleted: true), branches, b, acc}
  end

  defp add_content({:format, _, _}, itm(id: {_, k} = id) = it, branches, b, acc) do
    {starts, dels, gone, formats} = acc
    b = if is_map_key(b, :fmt), do: b, else: Map.put(b, :fmt, true)
    {it, branches, b, {[k | starts], dels, gone, [id | formats]}}
  end

  defp add_content({:type, kind, tag}, itm(id: {_, k} = id) = it, branches, b, acc) do
    branches = Map.put_new(branches, {:item, id}, Store.new_branch(kind, tag, id))
    {it, branches, b, put_elem(acc, 0, [k | elem(acc, 0)])}
  end

  defp add_content(_content, itm(id: {_, k}) = it, branches, b, {starts, dels, gone, formats}),
    do: {it, branches, b, {[k | starts], dels, gone, formats}}

  defp write(s, client, items, branches, state, {starts, dels, gone, formats}) do
    %{txn: txn, dsx: {ds, pend}} = s
    index = Map.get_lazy(s.index, client, &ClockIndex.new/0)

    txn =
      if formats == [],
        do: txn,
        else: %{txn | format_cleanup: formats ++ txn.format_cleanup}

    s = %{
      s
      | items: items,
        branches: branches,
        index: Map.put(s.index, client, ClockIndex.append(index, starts)),
        sv: Map.put(s.sv, client, state),
        txn: add_deleted(txn, client, dels),
        dsx: {ds, gone ++ pend}
    }

    s = Store.touch(s, client)
    if formats == [], do: s, else: Store.note_formats(s)
  end

  defp add_deleted(txn, _client, []), do: txn

  defp add_deleted(%{ds: ds} = txn, client, dels) do
    case ds do
      %{^client => ranges} -> %{txn | ds: %{ds | client => dels ++ ranges}}
      _ -> %{txn | ds: Map.put(ds, client, dels), ds_order: [client | txn.ds_order]}
    end
  end
end
