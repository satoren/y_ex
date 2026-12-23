defmodule Yex.Pure.DocProc do
  @moduledoc false
  # A process around one `Yex.LocalDoc`: this is all a `Yex.Doc` is. The document itself
  # (data, transactions, undo, which events happened) is the LocalDoc's business. The
  # process adds what a shared, mutable document needs: one caller at a time, a transaction
  # that stays open between calls and locks others out, delivery of events as messages, and
  # tying subscriptions and undo managers to the life of the process that made them.
  use GenServer

  @idle 5_000

  alias Yex.LocalDoc
  alias Yex.Pure.{EventBuffer, Store}

  @doc "Starts the process holding `doc` (a LocalDoc or its store)."
  def start(%Store{} = store), do: start(%LocalDoc{store: store})

  def start(%LocalDoc{} = doc) do
    {:ok, pid} = GenServer.start(__MODULE__, {doc, self()})
    pid
  end

  @doc "The document process behind a doc reference (a pid, or a subdocument wrapper)."
  def proc({:yex_subdoc, pid, _tag}), do: pid
  def proc(pid), do: pid

  def call(ref, msg) do
    case GenServer.call(proc(ref), msg, :infinity) do
      {:ok, r} -> r
      {:raise, kind, reason, stack} -> :erlang.raise(kind, reason, stack)
    end
  catch
    :exit, {:noproc, _} -> raise ArgumentError, "document is no longer alive"
  end

  @doc """
  Runs `fun.(doc)`, which returns `{reply, doc}`, and keeps the document it returns.
  `txn` is the caller's current transaction (or nil); raises when another one is open.
  """
  def write(pid, txn, fun), do: call(pid, {:write, txn_ref(txn), fun})

  @doc "Runs `fun.(doc)`, which returns the reply. Raises like `write/3`."
  def read(pid, txn, fun), do: call(pid, {:read, txn_ref(txn), fun})

  @doc "Like `read/3`, but `fun` returns `{reply, doc}` and the caches of that doc are kept."
  def read_cached(pid, txn, fun), do: call(pid, {:read_cached, txn_ref(txn), fun})

  @doc "Like `write/3`, whether or not a transaction is open."
  def any(pid, fun), do: call(pid, {:any, fun})

  @doc "Like `write/3` on the bare store, whether or not a transaction is open."
  def raw(pid, fun), do: call(pid, {:raw, fun})

  # ------------------------------------------------------------------ events

  @doc "Delivers the events waiting in the store as messages, oldest first."
  def flush(%Store{outbox: []} = s), do: s

  def flush(%Store{} = s) do
    s.outbox
    |> Enum.reverse()
    |> Enum.each(fn {sub, event, origin} -> deliver(sub, message(sub, event, origin)) end)

    %{s | outbox: []}
  end

  defp message(%{kind: :observe} = sub, event, origin),
    do: {:observe_event, sub.ref, event, origin, sub.metadata}

  defp message(%{kind: :observe_deep} = sub, events, origin),
    do: {:observe_deep_event, sub.ref, events, origin, sub.metadata}

  defp message(%{kind: :undo_manager} = sub, event, _origin),
    do: {:undo_manager_event, sub.ref, event, sub.metadata}

  defp message(%{kind: :destroy} = sub, _event, _origin), do: {:destroy, sub.metadata}
  defp message(sub, event, origin), do: {sub.kind, event, origin, sub.metadata}

  def deliver(%{buffer: nil, pid: pid}, msg), do: send(pid, msg)
  def deliver(%{buffer: buffer}, msg), do: EventBuffer.push(buffer, msg)

  # ------------------------------------------------------------------ process

  defp txn_ref(nil), do: nil
  defp txn_ref({:yex_txn, _pid, ref}), do: ref
  defp txn_ref(_), do: nil

  @impl true
  def init({doc, owner}) do
    Process.monitor(owner)
    {:ok, put_in(doc.store.host, self())}
  end

  @impl true
  # A NIF resource lived as long as something referenced it. A process cannot know that,
  # so a document process stays alive after its creator exits (known limitation of the
  # experiment) and only hibernates when idle.
  def handle_info({:DOWN, mon, :process, pid, _}, doc) do
    s = drop_owner(doc.store, pid)

    case s.txn do
      %{owner_mon: ^mon} ->
        # The owner of the open transaction died: commit it (like the NIF resource being
        # freed) without delivering events, since there is nobody to deliver them for.
        doc = LocalDoc.commit_transaction(%{doc | store: %{s | subs: %{}}})
        {:noreply, put_in(doc.store.subs, s.subs), @idle}

      _ ->
        {:noreply, %{doc | store: s}, @idle}
    end
  end

  def handle_info(:timeout, doc), do: {:noreply, doc, :hibernate}

  def handle_info(_, doc), do: {:noreply, doc, @idle}

  @impl true
  def handle_call(msg, {pid, _} = from, doc) do
    Process.put(:yex_pure_caller, pid)

    try do
      {r, doc2} = handle(msg, from, doc)
      s = doc2.store |> flush() |> track_owner(doc.store, pid)
      {:reply, {:ok, r}, %{doc2 | store: s}, @idle}
    catch
      kind, reason -> {:reply, {:raise, kind, reason, __STACKTRACE__}, doc, @idle}
    end
  end

  # most calls register nothing: the maps are then the very same terms (compared in O(1))
  defp track_owner(s2, s, pid) do
    ums = Yex.Pure.Undo.managers(s)

    if s2.subs == s.subs and Yex.Pure.Undo.managers(s2) == ums,
      do: s2,
      else: track_owner(s2, pid, Map.keys(s.subs), Map.keys(ums))
  end

  # NIF subscriptions and undo managers were freed with the last term referencing them,
  # usually when the process that made them exited. Approximate that: whatever a call
  # registers belongs to the caller. When the caller goes down its subscriptions are
  # dropped and its undo managers are orphaned (see Yex.Pure.Undo.orphan/2).
  defp track_owner(s, pid, subs0, ums0) do
    new_subs = Map.keys(s.subs) -- subs0
    new_ums = Map.keys(Yex.Pure.Undo.managers(s)) -- ums0

    if new_subs == [] and new_ums == [] do
      s
    else
      owners = Map.get(s.extra, :owners, %{})

      {mon, old_subs, old_ums} =
        case owners do
          %{^pid => e} -> e
          _ -> {Process.monitor(pid), [], []}
        end

      e = {mon, new_subs ++ old_subs, new_ums ++ old_ums}
      %{s | extra: Map.put(s.extra, :owners, Map.put(owners, pid, e))}
    end
  end

  defp drop_owner(s, pid) do
    owners = Map.get(s.extra, :owners, %{})

    case owners do
      %{^pid => {_mon, subs, ums}} ->
        s = Yex.Pure.Undo.orphan(s, ums)

        %{
          s
          | subs: Map.drop(s.subs, subs),
            extra: Map.put(s.extra, :owners, Map.delete(owners, pid))
        }

      _ ->
        s
    end
  end

  defp handle({:write, ref, fun}, _from, doc) do
    check_lock!(doc, ref)
    fun.(doc)
  end

  defp handle({:read, ref, fun}, _from, doc) do
    check_lock!(doc, ref)
    {fun.(doc), doc}
  end

  defp handle({:read_cached, ref, fun}, _from, %{store: s} = doc) do
    check_lock!(doc, ref)
    {r, %{store: s2}} = fun.(doc)
    {r, %{doc | store: %{s | strs: s2.strs, dsb: s2.dsb}}}
  end

  defp handle({:any, fun}, _from, doc), do: fun.(doc)

  defp handle({:raw, fun}, _from, doc) do
    {r, s} = fun.(doc.store)
    {r, %{doc | store: s}}
  end

  defp handle({:begin, origin}, {caller, _}, doc) do
    LocalDoc.check_no_transaction!(doc)
    ref = make_ref()
    doc = LocalDoc.begin_transaction(doc, origin, ref)
    {{:yex_txn, self(), ref}, put_in(doc.store.txn[:owner_mon], Process.monitor(caller))}
  end

  defp handle({:commit, ref}, _from, %{store: %{txn: %{ref: ref} = txn}} = doc) do
    Process.demonitor(txn.owner_mon, [:flush])
    {:ok, LocalDoc.commit_transaction(doc)}
  end

  defp handle({:commit, _ref}, _from, doc), do: {:ok, doc}

  defp check_lock!(%{store: %{txn: nil}}, _ref), do: :ok
  defp check_lock!(%{store: %{txn: %{ref: ref}}}, ref), do: :ok
  defp check_lock!(doc, _ref), do: LocalDoc.check_no_transaction!(doc)
end
