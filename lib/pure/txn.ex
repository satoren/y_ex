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
          ds: %{},
          changed: %{},
          merge: [],
          format_cleanup: MapSet.new(),
          subdocs_added: [],
          subdocs_removed: [],
          subdocs_loaded: [],
          local: true
        }
    }
  end

  def commit(%Store{txn: nil} = s), do: s

  def commit(%Store{txn: t} = s) do
    ds = if t.ds == %{}, do: %{}, else: Store.normalize_ds(t.ds)
    s = %{s | txn: %{t | ds: ds}}
    after_state = Store.public_sv(s)

    s = if MapSet.size(t.format_cleanup) > 0, do: Yex.Pure.Text.cleanup_formatting(s), else: s
    t = s.txn
    ds = if t.ds == %{}, do: %{}, else: Store.normalize_ds(t.ds)
    s = %{s | txn: %{t | ds: ds}}

    changed? = after_state != t.before_state or s.sv != t.before_sv or ds != %{}

    # observer events (computed before gc)
    s = Events.emit(s)
    s = Yex.Pure.Undo.after_transaction(s)

    # update messages
    update =
      if changed? and has_subs?(s, [:update_v1, :update_v2]) do
        Update.encode_txn_update(s, t.before_state, ds)
      end

    # gc + merge
    s = if s.skip_gc, do: s, else: Store.gc_ds(s, ds)
    s = merge_all(s, t, ds, after_state)

    s = %{s | txn: nil}

    if changed? do
      if has_subs?(s, [:transaction_cleanup]) do
        ev = %Yex.TransactionCleanupEvent{
          before_state: t.before_state,
          after_state: after_state,
          delete_set: ds_to_public(ds)
        }

        notify(s, :transaction_cleanup, fn -> ev end, t.origin)
      end

      notify(s, :update_v1, fn -> update end, t.origin)
      notify(s, :update_v2, fn -> Yex.Pure.UpdateV2.from_v1(update) end, t.origin)
    end

    s = Yex.Pure.Subdocs.after_commit(s, t)
    s = Store.compact_ds(s)

    s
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
      Enum.reduce(after_state, s, fn {client, clock}, s ->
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

            ids ->
              Enum.reduce(Enum.reverse(ids), s, fn id, s -> Store.try_merge_left(s, id) end)
          end
        end
      end)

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

  def has_subs?(%{subs: subs}, _kinds) when map_size(subs) == 0, do: false
  def has_subs?(s, kinds), do: Enum.any?(s.subs, fn {_, sub} -> sub.kind in kinds end)

  def notify(%{subs: subs}, _kind, _payload_fun, _origin) when map_size(subs) == 0, do: :ok

  def notify(s, kind, payload_fun, origin) do
    subs = Enum.filter(s.subs, fn {_, sub} -> sub.kind == kind end) |> Enum.sort_by(&elem(&1, 0))

    if subs != [] do
      payload = payload_fun.()

      Enum.each(subs, fn {_, sub} ->
        deliver(sub, {kind, payload, origin, sub.metadata})
      end)
    end

    :ok
  end

  def deliver(%{buffer: nil, pid: pid}, msg), do: send(pid, msg)
  def deliver(%{buffer: buffer}, msg), do: Yex.Pure.EventBuffer.push(buffer, msg)
end
