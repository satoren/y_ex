defmodule Yex.Pure.Undo do
  @moduledoc false
  # Port of the yrs (0.28) / Yjs UndoManager. Every manager of a document lives in the
  # document state (`store.extra.undo`), keyed by the reference in `%Yex.UndoManager{}`.
  #
  # A manager: %{struct, scope (MapSet of branch ids), tracked (MapSet of origins),
  # capture_timeout, undo, redo (stacks, top first), undoing, redoing, last_change, seq}.
  # A stack item: %{id, deletions, insertions, meta} where deletions/insertions are
  # delete-set shaped maps %{client => [{clock, len}]}.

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

  # Walks the items of an id set without splitting them.
  defp each_item(s, ids, acc, fun) do
    Enum.reduce(ids, {s, acc}, fn {client, ranges}, sacc ->
      Enum.reduce(ranges, sacc, fn {clock, len}, {s, acc} ->
        case Store.find_start(s, {client, clock}) do
          nil -> {s, acc}
          start -> walk(s, start, clock + len, acc, fun)
        end
      end)
    end)
  end

  defp walk(s, {c, k} = id, end_clock, acc, fun) do
    if k >= end_clock do
      {s, acc}
    else
      case Map.get(s.items, id) do
        nil ->
          {s, acc}

        it ->
          {s, acc} = if gc?(it), do: {s, acc}, else: fun.(s, it, acc)
          walk(s, {c, k + itm(it, :len)}, end_clock, acc, fun)
      end
    end
  end

  # Collects the start ids of the items covering an id set, splitting at the borders.
  defp collect_split(s, ids) do
    Enum.reduce(ids, {s, []}, fn {client, ranges}, sacc ->
      Enum.reduce(ranges, sacc, fn {clock, len}, {s, acc} ->
        ref = make_ref()
        Process.put(ref, [])

        s =
          Store.iterate_range(s, client, clock, len, fn s, it ->
            unless gc?(it), do: Process.put(ref, [itm(it, :id) | Process.get(ref)])
            s
          end)

        got = Process.delete(ref)
        {s, acc ++ Enum.reverse(got)}
      end)
    end)
  end

  def keep(s, id, flag) do
    case Map.get(s.items, id) do
      nil ->
        s

      itm(keep: ^flag) ->
        s

      it ->
        s = Store.put_item(s, itm(it, keep: flag))

        case itm(it, :parent) do
          {:item, pid} -> keep(s, pid, flag)
          _ -> s
        end
    end
  end

  defp keep_in_scope(s, um, ids, flag) do
    {s, _} =
      each_item(s, ids, nil, fn s, it, acc ->
        if in_scope?(s, um, it), do: {keep(s, itm(it, :id), flag), acc}, else: {s, acc}
      end)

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
    if MapSet.member?(acc, bid) do
      acc
    else
      acc = MapSet.put(acc, bid)

      case bid do
        {:item, id} ->
          case Map.get(s.items, id) do
            itm(parent: p) when p != nil -> add_ancestors(s, p, acc)
            _ -> acc
          end

        _ ->
          acc
      end
    end
  end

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

    if not Enum.any?(um.scope, &MapSet.member?(changed, &1)) or not tracked?(um, t.origin) do
      s
    else
      {s, um} =
        cond do
          um.undoing ->
            {s, %{um | last_change: 0}}

          not um.redoing ->
            s =
              Enum.reduce(um.redo, s, fn item, s ->
                keep_in_scope(s, um, item.deletions, false)
              end)

            {s, %{um | redo: []}}

          true ->
            {s, um}
        end

      insertions =
        Enum.reduce(s.sv, %{}, fn {client, clock}, acc ->
          before = Map.get(t.before_state, client, 0)
          if clock > before, do: Map.put(acc, client, [{before, clock - before}]), else: acc
        end)

      ds = t.ds
      now = System.os_time(:millisecond)
      stack = if um.undoing, do: um.redo, else: um.undo

      extend =
        not um.undoing and not um.redoing and stack != [] and um.last_change > 0 and
          now - um.last_change < um.capture_timeout

      stack =
        if extend do
          [top | rest] = stack

          [
            %{
              top
              | deletions: merge_ids(top.deletions, ds),
                insertions: merge_ids(top.insertions, insertions)
            }
            | rest
          ]
        else
          [%{id: next_item_id(), deletions: ds, insertions: insertions, meta: nil} | stack]
        end

      um = if um.undoing, do: %{um | redo: stack}, else: %{um | undo: stack}
      um = if not um.undoing and not um.redoing, do: %{um | last_change: now}, else: um

      s = keep_in_scope(s, um, ds, true)
      s = put(s, ref, um)

      [top | _] = stack
      kind = if um.undoing, do: :redo, else: :undo
      type = if extend, do: :updated, else: :added
      notify(s, ref, item_event(type, kind, top, t.origin), t.origin)
    end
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

    s =
      Enum.reduce(um.undo ++ um.redo, s, fn item, s ->
        keep_in_scope(s, um, item.deletions, false)
      end)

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

    upd = fn stack ->
      Enum.map(stack, fn i -> if i.id == id, do: %{i | meta: value}, else: i end)
    end

    put(s, ref, %{um | undo: upd.(um.undo), redo: upd.(um.redo)})
  end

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
    stack = if undoing, do: um.undo, else: um.redo

    case stack do
      [] ->
        {false, s}

      [item | rest] ->
        um = if undoing, do: %{um | undo: rest}, else: %{um | redo: rest}
        s = put(s, ref, um)
        other = if undoing, do: um.redo, else: um.undo

        s = Txn.begin(s, um.struct, make_ref())
        {performed, s} = try_process(s, um, item, rest, other)
        s = Txn.commit(s)

        if performed do
          kind = if undoing, do: :undo, else: :redo
          {true, notify(s, ref, item_event(:popped, kind, item, um.struct), um.struct)}
        else
          pop_loop(s, ref, undoing)
        end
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
    {s, ins_ids} = collect_split(s, item.insertions)

    to_delete =
      Enum.reduce_while(ins_ids, {s, []}, fn id, {s, acc} ->
        it = Store.item(s, id)

        res =
          if itm(it, :redone) != nil do
            case follow_redone(s, itm(it, :id)) do
              nil -> nil
              {s, rid} -> {s, Store.item(s, rid)}
            end
          else
            {s, it}
          end

        case res do
          nil ->
            {:halt, {:abort, s}}

          {s, it} ->
            if not itm(it, :deleted) and in_scope?(s, um, it),
              do: {:cont, {s, [itm(it, :id) | acc]}},
              else: {:cont, {s, acc}}
        end
      end)

    case to_delete do
      {:abort, s} ->
        {false, s}

      {s, to_delete_rev} ->
        {s, del_ids} = collect_split(s, item.deletions)

        to_redo =
          del_ids
          |> Enum.filter(fn id ->
            it = Store.item(s, id)
            in_scope?(s, um, it) and not Store.ds_contains?(item.insertions, id)
          end)
          |> Enum.uniq()

        redo_set = MapSet.new(to_redo)

        {s, performed} =
          Enum.reduce(to_redo, {s, false}, fn id, {s, perf} ->
            {s, r} = redo_item(s, id, redo_set, item.insertions, s1, s2)
            {s, perf or r != nil}
          end)

        # children before parents
        {s, performed} =
          Enum.reduce(to_delete_rev, {s, performed}, fn id, {s, _} ->
            {Store.delete(s, id), true}
          end)

        {performed, s}
    end
  end

  defp follow_redone(s, {c, k} = id) do
    case Store.find_start(s, id) do
      nil ->
        nil

      {_, sk} = start ->
        it = Store.item(s, start)

        case itm(it, :redone) do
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

    if itm(it, :redone) != nil do
      case clean_start_opt(s, itm(it, :redone)) do
        nil -> {s, nil}
        {s, rid} -> {s, rid}
      end
    else
      parent_block =
        case itm(it, :parent) do
          {:item, pid} -> pid
          _ -> nil
        end

      parent_res =
        if parent_block != nil and itm(Store.item(s, parent_block), :deleted) do
          p = Store.item(s, parent_block)

          redone_ok =
            cond do
              itm(p, :redone) != nil ->
                {s, :ok}

              not MapSet.member?(redo_set, parent_block) ->
                nil

              true ->
                case redo_item(s, parent_block, redo_set, items_to_delete, s1, s2) do
                  {_, nil} -> nil
                  {s, _} -> {s, :ok}
                end
            end

          case redone_ok do
            nil ->
              nil

            {s, :ok} ->
              # follow the redone chain of the parent
              follow_parent(s, parent_block)
          end
        else
          {s, parent_block}
        end

      case parent_res do
        nil ->
          {s, nil}

        {s, parent_block} ->
          parent_bid =
            case parent_block && Store.item(s, parent_block) do
              itm(content: {:type, _, _}, id: pid) -> {:item, pid}
              _ -> itm(it, :parent)
            end

          it = Store.item(s, id)

          if itm(it, :parent_sub) != nil do
            redo_map_item(s, it, parent_bid, items_to_delete, s1, s2)
          else
            redo_list_item(s, it, parent_block, parent_bid)
          end
      end
    end
  end

  defp follow_parent(s, pid) do
    case itm(Store.item(s, pid), :redone) do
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

        if itm(lr, :redone) != nil or Store.ds_contains?(items_to_delete, rid) or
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
    case itm(Store.item(s, id), :redone) do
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
    {s, left} = trace_side(s, itm(it, :left), parent_block, :left)
    {s, right} = trace_side(s, itm(it, :id), parent_block, :right)
    create_redone(s, it, left, right, parent_bid)
  end

  defp trace_side(s, nil, _pb, _dir), do: {s, nil}

  defp trace_side(s, cur, pb, dir) do
    {s, trace} = trace_parent(s, cur, pb)

    if trace != nil and parent_item_of(s, trace) == pb do
      {s, trace}
    else
      trace_side(s, side(Store.item(s, cur), dir), pb, dir)
    end
  end

  defp trace_parent(s, nil, _pb), do: {s, nil}

  defp trace_parent(s, id, pb) do
    if parent_item_of(s, id) != pb do
      it = Store.item(s, id)

      case itm(it, :redone) do
        nil ->
          {s, nil}

        rid ->
          case clean_start_opt(s, rid) do
            nil -> {s, nil}
            {s, nid} -> trace_parent(s, nid, pb)
          end
      end
    else
      {s, id}
    end
  end

  defp create_redone(s, it, left, right, parent_bid) do
    next_id = {s.client_id, Store.get_state(s, s.client_id)}
    origin = if left, do: Store.last_id(Store.item(s, left)), else: nil

    new =
      Store.new_item(
        next_id,
        left,
        origin,
        right,
        right,
        parent_bid,
        itm(it, :parent_sub),
        itm(it, :content),
        itm(it, :len)
      )

    new = itm(new, keep: true)
    s = Store.put_item(s, itm(Store.item(s, itm(it, :id)), redone: next_id))
    {s, nid} = Store.integrate(s, new)
    {s, nid}
  end
end
