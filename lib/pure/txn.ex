defmodule Yex.Pure.Txn do
  @moduledoc false
  import Yex.Pure.Item
  alias Yex.Pure.{Store, Update, Events}

  def begin(%Store{} = s, origin, ref) do
    %{
      s
      | txn: %{
          ref: ref,
          origin: origin,
          before_state: Store.public_sv(s),
          before_sv: s.sv,
          # search markers as they were: events find their way with them (Events)
          marks0: s.marks,
          ds: %{},
          changed: %{},
          # clients whose state or holes changed, see Store.touch/2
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
    ds = if t.ds == %{}, do: %{}, else: Store.normalize_ds(t.ds)
    s = %{s | txn: %{t | ds: ds}}
    after_state = Store.public_sv(s)

    # only the touched clients can differ: comparing those beats comparing the whole maps
    # of a document with many clients
    changed? = ds != %{} or any_changed?(t, s.sv, after_state)

    # observer events (computed before gc)
    quiet = map_size(s.subs) == 0 and not is_map_key(s.extra, :undo)
    # the kinds of subscription there are, looked up once
    kinds = sub_kinds(s.subs)

    s =
      cond do
        quiet -> s
        is_map_key(kinds, :observe) or is_map_key(kinds, :observe_deep) -> Events.emit(s)
        true -> s
      end

    # like yrs: after the observers, formats that a remote change made redundant are
    # deleted in this same transaction (the update and the undo manager see them).
    # extra :no_format_cleanup turns it off (tests: the state the observers saw)
    t = %{t | ds: ds}

    {s, t, ds} =
      if not t.local and not is_map_key(s.extra, :no_format_cleanup) and
           fmt_changed?(s, t, quiet, after_state) do
        s = Yex.Pure.Text.cleanup_formatting(s)
        st = s.txn
        ds = if st.ds == %{}, do: %{}, else: Store.normalize_ds(st.ds)
        t = %{t | ds: ds, merge: st.merge}
        {%{s | txn: %{st | ds: ds}}, t, ds}
      else
        {s, t, ds}
      end

    s = if quiet, do: s, else: Yex.Pure.Undo.after_transaction(s)

    # gc + merge
    s = if s.skip_gc or ds == %{}, do: s, else: Store.gc_ds(s, ds)
    s = merge_all(s, t, ds, after_state)

    # update messages, after gc and merge like yrs: what this transaction removed again
    # goes out as deleted content
    update =
      if changed? and
           (want_update or is_map_key(kinds, :update_v1) or is_map_key(kinds, :update_v2)) do
        Update.encode_txn_update(s, t.before_state, ds, t.touched)
      end

    s = %{s | txn: nil}

    s =
      if changed? and not quiet do
        cleanup = fn ->
          %Yex.TransactionCleanupEvent{
            before_state: t.before_state,
            after_state: after_state,
            delete_set: ds_to_public(ds)
          }
        end

        s
        |> notify_if(kinds, :transaction_cleanup, cleanup, t.origin)
        |> notify_if(kinds, :update_v1, fn -> update end, t.origin)
        |> notify_if(kinds, :update_v2, fn -> Yex.Pure.UpdateV2.from_v1(update) end, t.origin)
      else
        s
      end

    s = Yex.Pure.Subdocs.after_commit(s, t)
    s = Store.compact_ds(s)

    {s, update}
  end

  # whether a type that holds formats changed (yrs: `has_formatting` of a changed type)
  defp fmt_changed?(s, t, false, _after) do
    Enum.any?(t.changed, fn {bid, _} -> match?(%{^bid => %{fmt: true}}, s.branches) end)
  end

  # without observers or an undo manager the changed types are not kept: find them from
  # the structs this transaction added and deleted, only in a document with formats
  defp fmt_changed?(s, t, true, after_state) do
    Enum.any?(s.branches, &match?({_, %{fmt: true}}, &1)) and
      (Enum.any?(after_state, fn {c, stop} ->
         fmt_parent_in?(s, t, c, Map.get(t.before_state, c, 0), stop)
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
           not Store.created_here?(s, t, p)) or fmt_parent_in?(s, t, c, sk + itm(it, :len), stop)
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

  # start ids of the structs covering [k, stop), newest first, when they tile it exactly, else nil
  defp new_structs(_items, _client, k, stop, acc) when k >= stop, do: acc

  defp new_structs(items, client, k, stop, acc) do
    id = {client, k}

    case items do
      %{^id => itm(len: len)} -> new_structs(items, client, k + len, stop, [id | acc])
      _ -> nil
    end
  end

  defp merge_left_each([], s), do: s
  defp merge_left_each([id | rest], s), do: merge_left_each(rest, Store.try_merge_left(s, id))

  defp merge_from(s, client, before) do
    ids = Store.client_structs_from(s, client, max(before - 1, 0))
    Enum.reduce(Enum.reverse(ids), s, fn id, s -> Store.try_merge_left(s, id) end)
  end

  defp merge_deleted(s, t, ds, after_state) do
    Enum.reduce(ds, s, fn {client, ranges}, s ->
      # ranges inside this transaction's new structs are covered by the pass below
      before = Map.get(t.before_state, client, 0)
      fresh? = Map.get(after_state, client, 0) != before

      Enum.reduce(ranges, s, fn
        {k, _l}, s when fresh? and k > before ->
          s

        {k, l}, s ->
          ids = Store.client_structs_between(s, client, k, k + l + 1)
          Enum.reduce(Enum.reverse(ids), s, fn id, s -> Store.try_merge_left(s, id) end)
      end)
    end)
  end

  defp merge_all(s, t, ds, after_state) do
    s = if ds == %{}, do: s, else: merge_deleted(s, t, ds, after_state)

    s =
      :maps.fold(
        fn client, _, s ->
          clock = Map.get(after_state, client, 0)
          before = Map.get(t.before_state, client, 0)

          if before == clock do
            s
          else
            # only the new structs can merge: the one before them keeps its chances
            # (its right neighbour by clock is unchanged). They usually start at
            # `before` back to back.
            case new_structs(s.items, client, before, clock, []) do
              nil when ds == %{} ->
                if only_extended?(s, client, before, clock) do
                  # typing extended one struct in place (Store.extend_own): nothing new
                  # to merge, and that struct's own merge chances did not change
                  s
                else
                  merge_from(s, client, before)
                end

              nil ->
                merge_from(s, client, before)

              ids_desc ->
                merge_left_each(ids_desc, s)
            end
          end
        end,
        s,
        t.touched
      )

    Enum.reduce(t.merge, s, fn {c, k}, s ->
      case Store.find_start(s, {c, k}) do
        nil ->
          s

        start ->
          it = Store.item(s, start)
          {_, sk} = start
          next = {c, sk + itm(it, :len)}
          s = if Map.has_key?(s.items, next), do: Store.try_merge_left(s, next), else: s

          case Store.find_start(s, {c, k}) do
            nil -> s
            st -> Store.try_merge_left(s, st)
          end
      end
    end)
  end

  defp any_changed?(t, sv, after_state) do
    Enum.any?(Map.keys(t.touched), fn c ->
      Map.get(sv, c) != Map.get(t.before_sv, c) or
        Map.get(after_state, c) != Map.get(t.before_state, c)
    end)
  end

  defp sub_kinds(subs) when map_size(subs) == 0, do: %{}

  defp sub_kinds(subs),
    do: :maps.fold(fn _, sub, acc -> Map.put(acc, sub.kind, true) end, %{}, subs)

  defp notify_if(s, kinds, kind, payload_fun, origin) when is_map_key(kinds, kind),
    do: notify(s, kind, payload_fun, origin)

  defp notify_if(s, _kinds, _kind, _payload_fun, _origin), do: s

  def has_subs?(%{subs: subs}, _kinds) when map_size(subs) == 0, do: false
  def has_subs?(s, kinds), do: Enum.any?(s.subs, fn {_, sub} -> sub.kind in kinds end)

  @doc """
  Records an event for every subscription of `kind`. Nothing is sent from here: the events
  wait in the store's outbox for the holder of the document, a document process (which
  delivers them as messages, `DocProc.flush/1`) or, in tests, `Yex.LocalDocEvents`.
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
