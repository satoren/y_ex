defmodule Yex.Pure.Undo do
  @moduledoc false
  # Port of the yrs (0.28) / Yjs UndoManager. Every manager of a document lives in the
  # document state (`store.extra.undo`), keyed by the reference in `%Yex.UndoManager{}`.
  #
  # A manager: %{struct, scope (MapSet of branch ids), tracked (MapSet of origins),
  # capture_timeout, undo, redo (stacks, top first), undoing, redoing, last_change, seq}.
  # A stack item: %{id, deletions, insertions, order, saved, meta} where deletions/insertions
  # are delete-set shaped maps %{client => [{clock, len}]}, `order` the clients of the
  # deletions in the order they are brought back in, and `saved` see Yex.Pure.Revert.

  import Yex.Pure.Item
  alias Yex.Pure.{Store, Txn}

  # ------------------------------------------------------------------ manager state

  def managers(s), do: Map.get(s.extra, :undo, %{})

  def get(s, ref), do: Map.fetch!(managers(s), ref)

  @doc """
  A manager whose creating process exited is orphaned: it keeps its stacks but
  stops capturing changes (the NIF freed it once nothing referenced it). Using it
  again from any process adopts it back.
  """
  def orphan(s, refs) do
    ums =
      Enum.reduce(refs, managers(s), fn ref, acc ->
        case acc do
          %{^ref => um} -> Map.put(acc, ref, Map.put(um, :orphan, true))
          _ -> acc
        end
      end)

    %{s | extra: Map.put(s.extra, :undo, ums)}
  end

  def adopt(s, ref) do
    case managers(s) do
      %{^ref => %{orphan: true} = um} -> put(s, ref, Map.delete(um, :orphan))
      _ -> s
    end
  end

  def put(s, ref, um), do: %{s | extra: Map.put(s.extra, :undo, Map.put(managers(s), ref, um))}

  def new(s, struct, scope_bid, capture_timeout, tracked) do
    seq = Map.get(s.extra, :undo_seq, 0) + 1

    um = %{
      struct: struct,
      scope: MapSet.new([scope_bid]),
      tracked: MapSet.new(tracked),
      capture_timeout: capture_timeout,
      undo: [],
      redo: [],
      undoing: false,
      redoing: false,
      last_change: 0,
      seq: seq
    }

    s = %{s | extra: Map.put(s.extra, :undo_seq, seq)}
    put(s, struct.reference, um)
  end

  def expand_scope(s, ref, bid),
    do: put(s, ref, %{get(s, ref) | scope: MapSet.put(get(s, ref).scope, bid)})

  def include_origin(s, ref, origin),
    do: put(s, ref, %{get(s, ref) | tracked: MapSet.put(get(s, ref).tracked, origin)})

  def exclude_origin(s, ref, origin),
    do: put(s, ref, %{get(s, ref) | tracked: MapSet.delete(get(s, ref).tracked, origin)})

  def stop_capturing(s, ref), do: put(s, ref, %{get(s, ref) | last_change: 0})

  defp next_item_id, do: System.unique_integer([:positive, :monotonic])

  # ------------------------------------------------------------------ helpers

  defp in_scope?(s, um, it), do: parent_in_scope?(s, um.scope, itm(it, :parent))

  defp parent_in_scope?(_s, _scope, nil), do: false

  defp parent_in_scope?(s, scope, bid) do
    cond do
      MapSet.member?(scope, bid) ->
        true

      match?({:item, _}, bid) ->
        {:item, pid} = bid

        case Map.get(s.items, pid) do
          nil -> false
          p -> parent_in_scope?(s, scope, itm(p, :parent))
        end

      true ->
        false
    end
  end

  defp gc?(it), do: itm(it, :content) == {:gc}

  # The ids of the structs over an id set, split at its borders, in the order `clients`.
  defp collect_split(s, ids, clients) do
    for client <- clients, {clock, len} <- Map.fetch!(ids, client), reduce: {s, []} do
      {s, acc} ->
        ref = make_ref()
        Process.put(ref, [])
        s = Store.iterate_range(s, client, clock, len, &note_struct(&1, &2, ref))
        {s, acc ++ Enum.reverse(Process.delete(ref))}
    end
  end

  # (a collected struct counts when a redo made something of it, as yrs keeps it)
  defp note_struct(s, it, ref) do
    if not gc?(it) or Store.redone(s, it) != nil,
      do: Process.put(ref, [itm(it, :id) | Process.get(ref)])

    s
  end

  defp merge_ids(a, b) do
    Map.merge(a, b, fn _c, x, y -> x ++ y end) |> Store.normalize_ds()
  end

  defp stack_deleted?(stack, id), do: Enum.any?(stack, &Store.ds_contains?(&1.deletions, id))

  defp changed_parent_types(s, t) do
    Enum.reduce(Map.keys(t.changed), MapSet.new(), fn bid, acc -> add_ancestors(s, bid, acc) end)
  end

  defp add_ancestors(s, bid, acc) do
    if MapSet.member?(acc, bid),
      do: acc,
      else: add_parents(s, bid, MapSet.put(acc, bid))
  end

  defp add_parents(s, {:item, id}, acc) do
    case s.items do
      %{^id => itm(parent: p)} when p != nil -> add_ancestors(s, p, acc)
      _ -> acc
    end
  end

  defp add_parents(_s, _bid, acc), do: acc

  defp tracked?(um, origin) do
    cond do
      match?(%Yex.UndoManager{}, origin) and origin.reference == um.struct.reference -> true
      origin == nil -> MapSet.size(um.tracked) == 0
      true -> MapSet.member?(um.tracked, origin)
    end
  end

  # ------------------------------------------------------------------ after transaction

  @doc "Runs every manager's after-transaction handler. Called by Txn.commit before gc."
  def after_transaction(s) do
    ums = managers(s)

    if map_size(ums) == 0 do
      s
    else
      t = s.txn
      changed = changed_parent_types(s, t)

      ums
      |> Enum.reject(fn {_, um} -> Map.get(um, :orphan, false) end)
      |> Enum.sort_by(fn {_, um} -> um.seq end)
      |> Enum.reduce(s, fn {ref, _}, s -> handle_after(s, ref, t, changed) end)
    end
  end

  defp handle_after(s, ref, t, changed) do
    um = get(s, ref)

    if Enum.any?(um.scope, &MapSet.member?(changed, &1)) and tracked?(um, t.origin),
      do: record(s, ref, um, t),
      else: s
  end

  defp record(s, ref, um, t) do
    # what this deleted, as it was: the garbage collection takes the content at commit
    change = %{
      deletions: t.ds,
      order: Enum.reverse(t.ds_order),
      insertions: insertions(s, t),
      saved: Yex.Pure.Revert.save(s, t.ds, &in_scope?(s, um, &1))
    }

    {um, kind, type, top} = put_change(um, change, System.os_time(:millisecond))
    s |> put(ref, um) |> notify(ref, item_event(type, kind, top, t.origin), t.origin)
  end

  defp insertions(s, t) do
    for {client, clock} <- s.sv,
        before = Map.get(t.before_state, client, 0),
        clock > before,
        into: %{},
        do: {client, [{before, clock - before}]}
  end

  # {the manager, which stack changed, how, its top item}
  defp put_change(%{undoing: true} = um, change, _now) do
    item = new_stack_item(change)
    {%{um | redo: [item | um.redo], last_change: 0}, :redo, :added, item}
  end

  defp put_change(%{redoing: true} = um, change, _now) do
    item = new_stack_item(change)
    {%{um | undo: [item | um.undo]}, :undo, :added, item}
  end

  defp put_change(um, change, now) do
    {type, [top | _] = stack} =
      case um.undo do
        [top | rest] when um.last_change > 0 and now - um.last_change < um.capture_timeout ->
          {:updated, [join_change(top, change) | rest]}

        stack ->
          {:added, [new_stack_item(change) | stack]}
      end

    {%{um | undo: stack, redo: [], last_change: now}, :undo, type, top}
  end

  defp new_stack_item(change), do: Map.merge(change, %{id: next_item_id(), meta: nil})

  defp join_change(item, change) do
    %{
      item
      | deletions: merge_ids(item.deletions, change.deletions),
        order: item.order ++ (change.order -- item.order),
        insertions: merge_ids(item.insertions, change.insertions),
        saved: %{
          items: Map.merge(item.saved.items, change.saved.items),
          branches: Map.merge(item.saved.branches, change.saved.branches)
        }
    }
  end

  defp item_event(type, kind, item, origin) do
    %Yex.UndoManager.StackItemEvent{
      type: type,
      kind: kind,
      item: item.id,
      origin: origin,
      meta: item.meta
    }
  end

  defp notify(s, ref, event, origin \\ nil) do
    Txn.subs_of(s, &(&1.kind == :undo_manager and &1.um == ref))
    |> Enum.reduce(s, &Txn.post(&2, &1, event, origin))
  end

  # ------------------------------------------------------------------ clear

  def clear(s, ref) do
    um = get(s, ref)

    undo_cleared = um.undo != []
    redo_cleared = um.redo != []
    s = put(s, ref, %{um | undo: [], redo: []})

    if undo_cleared or redo_cleared do
      notify(s, ref, %Yex.UndoManager.StackClearedEvent{
        undo_stack_cleared: undo_cleared,
        redo_stack_cleared: redo_cleared
      })
    else
      s
    end
  end

  # ------------------------------------------------------------------ meta

  def find_item(s, ref, id) do
    um = get(s, ref)
    Enum.find(um.undo ++ um.redo, &(&1.id == id))
  end

  def put_meta(s, ref, id, value) do
    um = get(s, ref)

    put(s, ref, %{
      um
      | undo: Enum.map(um.undo, &item_meta(&1, id, value)),
        redo: Enum.map(um.redo, &item_meta(&1, id, value))
    })
  end

  defp item_meta(%{id: id} = item, id, value), do: %{item | meta: value}
  defp item_meta(item, _id, _value), do: item

  # ------------------------------------------------------------------ undo / redo

  @doc "Pops the undo (undoing = true) or redo stack. Returns {changed?, s}."
  def pop(s, ref, undoing) do
    um = %{get(s, ref) | undoing: undoing, redoing: not undoing}
    {changed, s} = pop_loop(put(s, ref, um), ref, undoing)
    um = get(s, ref)
    {changed, put(s, ref, %{um | undoing: false, redoing: false})}
  end

  defp pop_loop(s, ref, undoing) do
    um = get(s, ref)
    {from, to} = if undoing, do: {:undo, :redo}, else: {:redo, :undo}

    case Map.fetch!(um, from) do
      [] ->
        {false, s}

      [item | rest] ->
        um = %{um | from => rest}
        s = put(s, ref, um)
        s = Yex.Pure.Revert.restore(s, item.saved, item.deletions)
        s = Txn.begin(s, um.struct, make_ref())
        {performed, s} = try_process(s, um, item, rest, Map.fetch!(um, to))
        s = Txn.commit(s)
        # what was put back and stayed deleted goes again
        s = if s.skip_gc, do: s, else: Store.gc_ds(s, item.deletions)

        if performed,
          do: {true, notify(s, ref, item_event(:popped, from, item, um.struct), um.struct)},
          else: pop_loop(s, ref, undoing)
    end
  end

  @doc """
  Undoes `item` (`%{insertions: ds, deletions: ds}`) for the types under `scope` (a
  MapSet of branch ids) inside the open transaction: `{performed?, s}`. Yex.Pure.Revert.
  """
  def process_item(s, scope, item, s1 \\ [], s2 \\ []),
    do: try_process(s, %{scope: scope}, item, s1, s2)

  @doc "The types the open transaction changed, with their ancestors."
  def changed_types(s), do: changed_parent_types(s, s.txn)

  defp try_process(s, um, item, s1, s2) do
    {s, ins_ids} = collect_split(s, item.insertions, Map.keys(item.insertions))

    case to_delete(s, um, ins_ids, []) do
      {s, nil} ->
        {false, s}

      {s, to_delete_rev} ->
        order = Map.get_lazy(item, :order, fn -> Map.keys(item.deletions) end)
        {s, del_ids} = collect_split(s, item.deletions, order)

        to_redo =
          del_ids
          |> Enum.filter(&redo?(s, um, item, &1))
          |> Enum.uniq()
          |> redo_order(s)

        redo_set = MapSet.new(to_redo)

        {s, performed} =
          Enum.reduce(to_redo, {s, false}, fn id, {s, perf} ->
            {s, r} = redo_item(s, id, redo_set, item.insertions, s1, s2)
            {s, perf or r != nil}
          end)

        # children before parents
        s = Enum.reduce(to_delete_rev, s, &Store.delete(&2, &1))
        {performed or to_delete_rev != [], s}
    end
  end

  # what the insertions `ids` are now and still show, last first; nil when one that was
  # redone cannot be followed
  defp to_delete(s, _um, [], acc), do: {s, acc}

  defp to_delete(s, um, [id | rest], acc) do
    case current(s, Store.item(s, id)) do
      nil ->
        {s, nil}

      {s, it} ->
        show? = not itm(it, :deleted) and in_scope?(s, um, it)
        to_delete(s, um, rest, if(show?, do: [itm(it, :id) | acc], else: acc))
    end
  end

  defp current(s, it) do
    if Store.redone(s, it) == nil do
      {s, it}
    else
      with {s, rid} <- follow_redone(s, itm(it, :id)), do: {s, Store.item(s, rid)}
    end
  end

  defp redo?(s, um, item, id),
    do: in_scope?(s, um, Store.item(s, id)) and not Store.ds_contains?(item.insertions, id)

  # yrs takes the items of one step in the order of a HashSet of pointers, which changes
  # from run to run: the order decides the clocks of what comes back. Tests comparing with
  # yrs put a function here to follow the order a recorded run took.
  defp redo_order(ids, %{extra: %{redo_order: f}} = s), do: f.(s, ids)
  defp redo_order(ids, _s), do: ids

  defp follow_redone(s, {c, k} = id) do
    case Store.find_start(s, id) do
      nil ->
        nil

      {_, sk} = start ->
        it = Store.item(s, start)

        case Store.redone(s, it) do
          nil ->
            {s, rid} = Store.clean_start(s, {c, k})
            {s, rid}

          {rc, rk} ->
            follow_redone(s, {rc, rk + (k - sk)})
        end
    end
  end

  defp clean_start_opt(s, id) do
    case Store.find_start(s, id) do
      nil -> nil
      _ -> Store.clean_start(s, id)
    end
  end

  defp parent_item_of(s, id) do
    case itm(Store.item(s, id), :parent) do
      {:item, pid} -> pid
      {:root, _} -> nil
      nil -> :gc
    end
  end

  # Port of yrs ItemPtr::redo / Yjs redoItem. Returns {s, new_id | nil}.
  defp redo_item(s, id, redo_set, items_to_delete, s1, s2) do
    it = Store.item(s, id)
    redone = Store.redone(s, it)

    if redone != nil do
      clean_start_opt(s, redone) || {s, nil}
    else
      ctx = {redo_set, items_to_delete, s1, s2}

      case redo_parent(s, itm(it, :parent), ctx) do
        nil -> {s, nil}
        # (redoing the parent may have cut the item)
        {s, parent_block} -> redo_in(s, Store.item(s, id), parent_block, ctx)
      end
    end
  end

  # the item the redone one goes into, brought back too if it is deleted; nil inside
  # `{s, nil}` for a root type, nil when it cannot come back
  defp redo_parent(s, {:item, pid}, ctx) do
    p = Store.item(s, pid)

    if itm(p, :deleted) do
      # follow the redone chain of the parent
      with {:ok, s} <- bring_back(s, p, ctx), do: follow_parent(s, pid)
    else
      {s, pid}
    end
  end

  defp redo_parent(s, _parent, _ctx), do: {s, nil}

  defp bring_back(s, itm(id: pid) = p, {redo_set, items_to_delete, s1, s2}) do
    cond do
      Store.redone(s, p) != nil ->
        {:ok, s}

      MapSet.member?(redo_set, pid) ->
        {s, rid} = redo_item(s, pid, redo_set, items_to_delete, s1, s2)
        if rid, do: {:ok, s}

      true ->
        nil
    end
  end

  defp redo_in(s, it, parent_block, {_redo_set, items_to_delete, s1, s2}) do
    parent_bid =
      case parent_block && Store.item(s, parent_block) do
        itm(content: {:type, _, _}, id: pid) -> {:item, pid}
        _ -> itm(it, :parent)
      end

    if itm(it, :parent_sub) != nil,
      do: redo_map_item(s, it, parent_bid, items_to_delete, s1, s2),
      else: redo_list_item(s, it, parent_block, parent_bid)
  end

  defp follow_parent(s, pid) do
    case Store.redone(s, Store.item(s, pid)) do
      nil ->
        {s, pid}

      rid ->
        case clean_start_opt(s, rid) do
          nil -> {s, nil}
          {s, nid} -> follow_parent(s, nid)
        end
    end
  end

  defp redo_map_item(s, it, parent_bid, items_to_delete, s1, s2) do
    sub = itm(it, :parent_sub)

    res =
      if itm(it, :right) != nil do
        {s, left} = map_left(s, itm(it, :id), items_to_delete, s1, s2)

        if left != nil and itm(Store.item(s, left), :right) != nil do
          nil
        else
          {s, left}
        end
      else
        {s, map_entry(s, parent_bid, sub)}
      end

    case res do
      nil ->
        {s, nil}

      {s, left} ->
        left =
          if left != nil and itm(Store.item(s, left), :parent) != parent_bid,
            do: map_entry(s, parent_bid, sub),
            else: left

        create_redone(s, it, left, nil, parent_bid)
    end
  end

  defp map_entry(s, bid, sub) do
    case Store.branch(s, bid) do
      nil -> nil
      b -> Map.get(b.map, sub)
    end
  end

  defp map_left(s, left, items_to_delete, s1, s2) do
    l = Store.item(s, left)

    case itm(l, :right) do
      nil ->
        {s, left}

      rid ->
        lr = Store.item(s, rid)

        if Store.redone(s, lr) != nil or Store.ds_contains?(items_to_delete, rid) or
             stack_deleted?(s1, rid) or
             stack_deleted?(s2, rid) do
          {s, nl} = chase_redone_keep(s, rid)
          map_left(s, nl, items_to_delete, s1, s2)
        else
          {s, left}
        end
    end
  end

  # like chase_redone, but stops at the last found item when an id is missing
  defp chase_redone_keep(s, id) do
    case Store.redone(s, Store.item(s, id)) do
      nil ->
        {s, id}

      rid ->
        case clean_start_opt(s, rid) do
          nil -> {s, id}
          {s, nid} -> chase_redone_keep(s, nid)
        end
    end
  end

  defp redo_list_item(s, it, parent_block, parent_bid) do
    {s, left} = trace_side(s, neighbour(s, it, :left), parent_block, :left)
    {s, right} = trace_side(s, itm(it, :id), parent_block, :right)
    create_redone(s, it, left, right, parent_bid)
  end

  defp trace_side(s, nil, _pb, _dir), do: {s, nil}

  defp trace_side(s, cur, pb, dir) do
    {s, trace} = trace_parent(s, cur, pb)

    if trace != nil and parent_item_of(s, trace) == pb do
      {s, trace}
    else
      trace_side(s, neighbour(s, Store.item(s, cur), dir), pb, dir)
    end
  end

  # The struct next to `it`. The garbage collection may have merged it into the one before
  # it, and what was collected with its type has no neighbours any more.
  defp neighbour(_s, itm(content: {:gc}), _dir), do: nil

  defp neighbour(s, it, dir) do
    case side(it, dir) do
      nil -> nil
      id -> Store.find_start(s, id)
    end
  end

  defp trace_parent(s, nil, _pb), do: {s, nil}

  defp trace_parent(s, id, pb) do
    if parent_item_of(s, id) == pb do
      {s, id}
    else
      rid = Store.redone(s, Store.item(s, id))

      case rid && clean_start_opt(s, rid) do
        nil -> {s, nil}
        {s, nid} -> trace_parent(s, nid, pb)
      end
    end
  end

  defp create_redone(s, it, left, right, parent_bid) do
    next_id = {s.client_id, Store.get_state(s, s.client_id)}
    origin = if left, do: Store.last_id(Store.item(s, left)), else: nil

    new =
      itm(
        id: next_id,
        len: itm(it, :len),
        left: left,
        right: right,
        origin: origin,
        right_origin: right,
        parent: parent_bid,
        parent_sub: itm(it, :parent_sub),
        content: itm(it, :content),
        ulen: Store.string_bytes(itm(it, :content))
      )

    s = Store.put_redone(s, Store.item(s, itm(it, :id)), next_id)
    {s, nid} = Store.integrate(s, new)
    {s, nid}
  end
end
