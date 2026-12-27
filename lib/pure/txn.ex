defmodule Yex.Pure.Txn do
  @moduledoc false
  import Yex.Pure.Item
  @compile {:inline, normalized: 1, collect: 2, wanted?: 3, merge_new: 5}
  alias Yex.Pure.{Store, Update, Events}

  def begin(%Store{} = s, origin, ref) do
    %{
      s
      | txn: %{
          ref: ref,
          origin: origin,
          before_state: s.sv,
          # search markers as they were: events find their way with them (Events)
          marks0: s.marks,
          ds: %{},
          # the clients in `ds`, the last to get there first
          ds_order: [],
          changed: %{},
          # clients whose state changed, see Store.touch/2
          touched: %{},
          merge: [],
          # formats integrated (ids), see Text.cleanup_formatting/1
          format_cleanup: [],
          subdocs_added: [],
          subdocs_removed: [],
          subdocs_loaded: [],
          local: true
        }
    }
  end

  def commit(%Store{} = s), do: s |> commit(false) |> elem(0)

  @doc "Commits and returns `{store, update}`: what the transaction changed (v1), nil when nothing."
  def commit_with_update(%Store{} = s), do: commit(s, true)

  defp commit(%Store{txn: nil} = s, _want_update), do: {s, nil}

  defp commit(%Store{txn: t} = s, want_update) do
    ds = normalized(t.ds)
    t = %{t | ds: ds}
    s = %{s | txn: t}
    after_state = s.sv

    # only the touched clients can differ: comparing those beats comparing the whole maps
    # of a document with many clients
    changed? = ds != %{} or any_changed?(t, after_state)

    # observer events (computed before gc)
    quiet = map_size(s.subs) == 0 and not is_map_key(s.extra, :undo)
    # the kinds of subscription there are, looked up once
    kinds = sub_kinds(s.subs)

    s = if wanted?(kinds, :observe, :observe_deep), do: Events.emit(s), else: s
    s = if quiet, do: s, else: Yex.Pure.Undo.after_transaction(s)
    {s, cleanup} = cleanup_formats(s, t, quiet, after_state)

    s = s |> collect(ds) |> merge_all(t, ds, after_state)

    # update messages, after gc and merge: what this transaction removed again
    # goes out as deleted content
    update =
      if changed? and (want_update or wanted?(kinds, :update_v1, :update_v2)),
        do: Update.encode_txn_update(s, t.before_state, ds, t.touched)

    s = %{s | txn: nil}

    # (without subscriptions this does nothing)
    s = if changed?, do: notify_committed(s, kinds, t, after_state, update), else: s
    s = s |> Yex.Pure.Subdocs.after_commit(t) |> Store.compact_ds()
    commit_cleanup(s, cleanup, t, want_update, update)
  end

  defp commit_cleanup(s, nil, _t, _want_update, update), do: {s, update}

  # commits the formatting cleanup; the update wanted is that of both transactions
  defp commit_cleanup(s, cleanup, t, want_update, _update) do
    {s, _} = commit(%{s | txn: cleanup}, false)
    ds = Map.merge(t.ds, cleanup.ds, fn _, a, b -> a ++ b end)

    {s,
     if(want_update, do: Update.encode_txn_update(s, t.before_state, normalized(ds), t.touched))}
  end

  defp collect(s, ds) when ds == %{} or s.skip_gc, do: s
  defp collect(s, ds), do: Store.gc_ds(s, ds)

  defp wanted?(kinds, a, b), do: is_map_key(kinds, a) or is_map_key(kinds, b)

  defp normalized(ds) when ds == %{}, do: ds
  defp normalized(ds), do: Store.normalize_ds(ds)

  # Like Yjs: after the observers, formats that a remote change made redundant are deleted,
  # in a transaction of its own (local, without an origin) that is committed next. Returns
  # that transaction, nil when there was nothing to do.
  # extra :no_format_cleanup turns it off (tests: the state the observers saw)
  defp cleanup_formats(s, %{local: false} = t, quiet, after_state)
       when not is_map_key(s.extra, :no_format_cleanup) do
    if fmt_changed?(s, t, quiet, after_state) do
      s = s |> begin(nil, make_ref()) |> Yex.Pure.Text.cleanup_formatting(t)
      {%{s | txn: t}, if(s.txn.ds != %{}, do: s.txn)}
    else
      {s, nil}
    end
  end

  defp cleanup_formats(s, _t, _quiet, _after_state), do: {s, nil}

  @doc """
  The formatting cleanup that follows a load in one native pass (Update.load_into_empty/3),
  where every struct is new: all texts with formats are cleaned, when one of them is a root.
  """
  def cleanup_loaded(%Store{branches: branches} = s) do
    texts = for {bid, %{fmt: true}} <- branches, do: bid
    s = if texts == [], do: s, else: Store.note_formats(s)

    if not is_map_key(s.extra, :no_format_cleanup) and Enum.any?(texts, &match?({:root, _}, &1)) do
      s = s |> begin(nil, make_ref()) |> Yex.Pure.Text.cleanup_formats(texts)
      s |> commit(false) |> elem(0)
    else
      s
    end
  end

  defp notify_committed(s, kinds, t, after_state, update) do
    cleanup = fn ->
      %Yex.TransactionCleanupEvent{
        before_state: t.before_state,
        after_state: after_state,
        delete_set: ds_to_public(t.ds)
      }
    end

    s
    |> notify_if(kinds, :transaction_cleanup, cleanup, t.origin)
    |> notify_if(kinds, :update_v1, fn -> update end, t.origin)
    |> notify_if(kinds, :update_v2, fn -> Yex.Pure.UpdateV2.from_v1(update) end, t.origin)
  end

  # whether a type that holds formats changed (yrs: `has_formatting` of a changed type)
  defp fmt_changed?(s, t, false, _after) do
    Enum.any?(t.changed, fn {bid, _} -> match?(%{^bid => %{fmt: true}}, s.branches) end)
  end

  # without observers or an undo manager the changed types are not kept: find them from
  # the structs this transaction added and deleted, only in a document with formats
  defp fmt_changed?(s, t, true, after_state) do
    is_map_key(s.extra, :fmt) and
      (Enum.any?(t.touched, fn {c, _} ->
         fmt_parent_in?(s, t, c, Map.get(t.before_state, c, 0), Map.get(after_state, c, 0))
       end) or
         Enum.any?(t.ds, fn {c, ranges} ->
           Enum.any?(ranges, fn {k, l} -> fmt_parent_in?(s, t, c, k, k + l) end)
         end))
  end

  defp fmt_parent_in?(_s, _t, _c, k, stop) when k >= stop, do: false

  defp fmt_parent_in?(s, t, c, k, stop) do
    case Store.find_start(s, {c, k}) do
      nil ->
        false

      {_, sk} = id ->
        it = Store.item(s, id)
        p = itm(it, :parent)

        (itm(it, :content) != {:gc} and match?(%{^p => %{fmt: true}}, s.branches) and
           not Store.created_here?(s, t.before_state, p)) or
          fmt_parent_in?(s, t, c, sk + itm(it, :len), stop)
    end
  end

  def ds_to_public(ds),
    do: Map.new(ds, fn {c, r} -> {c, Enum.map(r, fn {k, l} -> {k, l} end)} end)

  defp only_extended?(_s, _client, 0, _clock), do: false

  defp only_extended?(s, client, before, clock) do
    case Store.find_start(s, {client, before - 1}) do
      {_, k} = id -> k + itm(Store.item(s, id), :len) == clock
      nil -> false
    end
  end

  # start ids of the structs covering [k, stop) when they tile it exactly, else nil
  defp new_structs(_items, _client, k, stop, acc) when k >= stop, do: :lists.reverse(acc)

  defp new_structs(items, client, k, stop, acc) do
    id = {client, k}

    case items do
      %{^id => itm(len: len)} -> new_structs(items, client, k + len, stop, [id | acc])
      _ -> nil
    end
  end

  # The oldest goes first, so that a long run grows at its end: the other way round every
  # step would copy what was merged so far.
  defp merge_left_each([], s), do: s
  defp merge_left_each([id | rest], s), do: merge_left_each(rest, Store.try_merge_left(s, id))

  defp merge_from(s, client, before) do
    s |> Store.client_structs_from(client, max(before - 1, 0)) |> merge_left_each(s)
  end

  defp merge_deleted(s, t, ds, after_state) do
    Enum.reduce(ds, s, fn {client, ranges}, s ->
      # ranges inside this transaction's new structs are covered by the pass below
      before = Map.get(t.before_state, client, 0)
      fresh? = Map.get(after_state, client, 0) != before
      Enum.reduce(ranges, s, &merge_deleted_range(&2, client, &1, fresh?, before))
    end)
  end

  defp merge_deleted_range(s, _client, {k, _l}, true, before) when k > before, do: s

  defp merge_deleted_range(s, client, {k, l}, _fresh?, _before) do
    s
    |> Store.client_structs_between(client, k, k + l + 1)
    |> merge_left_each(s)
  end

  defp merge_all(s, t, ds, after_state) do
    s = if ds == %{}, do: s, else: merge_deleted(s, t, ds, after_state)

    s =
      :maps.fold(
        fn client, _, s ->
          clock = Map.get(after_state, client, 0)
          merge_new(s, client, Map.get(t.before_state, client, 0), clock, ds)
        end,
        s,
        t.touched
      )

    Enum.reduce(t.merge, s, &merge_around(&2, &1))
  end

  defp merge_new(s, _client, clock, clock, _ds), do: s

  defp merge_new(s, client, before, clock, ds) do
    # only the new structs can merge: the one before them keeps its chances (its right
    # neighbour by clock is unchanged). They usually start at `before` back to back.
    case new_structs(s.items, client, before, clock, []) do
      nil ->
        # typing extended one struct in place (Store.extend_own): nothing new to merge,
        # and that struct's own merge chances did not change
        if ds == %{} and only_extended?(s, client, before, clock),
          do: s,
          else: merge_from(s, client, before)

      ids ->
        merge_left_each(ids, s)
    end
  end

  # tries the struct after the one at `id`, then that one
  defp merge_around(s, id) do
    case Store.find_start(s, id) do
      nil ->
        s

      {c, sk} = start ->
        next = {c, sk + itm(Store.item(s, start), :len)}
        s = if is_map_key(s.items, next), do: Store.try_merge_left(s, next), else: s

        Store.try_merge_left(s, start)
    end
  end

  defp any_changed?(t, after_state) do
    Enum.any?(Map.keys(t.touched), fn c ->
      Map.get(after_state, c) != Map.get(t.before_state, c)
    end)
  end

  defp sub_kinds(subs) when map_size(subs) == 0, do: %{}

  defp sub_kinds(subs),
    do: :maps.fold(fn _, sub, acc -> Map.put(acc, sub.kind, true) end, %{}, subs)

  defp notify_if(s, kinds, kind, payload_fun, origin) when is_map_key(kinds, kind),
    do: notify(s, kind, payload_fun, origin)

  defp notify_if(s, _kinds, _kind, _payload_fun, _origin), do: s

  @doc """
  Records an event for every subscription of `kind`. Nothing is sent from here: the events
  wait in the store's outbox. `Yex.LocalDoc` has no subscriptions: they are there for the tests,
  which compare the events of `changes/3` with these (`Yex.LocalDocEvents`).
  """
  def notify(%{subs: subs} = s, _kind, _payload_fun, _origin) when map_size(subs) == 0, do: s

  def notify(s, kind, payload_fun, origin) do
    case subs_of(s, &(&1.kind == kind)) do
      [] ->
        s

      subs ->
        payload = payload_fun.()
        Enum.reduce(subs, s, &post(&2, &1, payload, origin))
    end
  end

  @doc "The subscriptions `fun` accepts, oldest first."
  def subs_of(s, fun) do
    s.subs
    |> Enum.filter(fn {_, sub} -> fun.(sub) end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  def post(s, sub, event, origin), do: %{s | outbox: [{sub, event, origin} | s.outbox]}
end
