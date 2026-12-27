defmodule Yex.Pure.DocProc do
  @moduledoc false
  # A process around one `Yex.LocalDoc`: this is all a `Yex.Doc` is. The document itself
  # (data, transactions, undo, which events happened) is the LocalDoc's business. The
  # process adds what a shared, mutable document needs: one caller at a time, a transaction
  # that stays open between calls and locks others out, delivery of events as messages, and
  # an end: document, subscriptions and undo managers go when their handles are garbage
  # collected (Yex.Pure.Guard). So a handle must not stay in the state of its own process.
  use GenServer

  # What a call brought along, handles included, stays on the heap until it is collected,
  # and keeps the document. So: after a short pause the young part of the heap, which is
  # cheap however large the document is, and later all of it.
  @pause 100
  @idle 5_000

  alias Yex.LocalDoc
  alias Yex.Pure.{EventBuffer, Guard, Store}

  @doc """
  Starts the process holding `doc` (a LocalDoc or its store). Returns the reference of its
  handles: `{:yex_doc, pid, guard}`. The process stops when the last one is gone.
  """
  def start(%Store{} = store), do: start(%LocalDoc{store: store})

  def start(%LocalDoc{} = doc) do
    ref = make_ref()
    {:ok, pid} = GenServer.start(__MODULE__, {doc, self(), ref})
    # (made there: if this process is killed meanwhile, the guard is gone with the message)
    receive do: ({^ref, guard} -> {:yex_doc, pid, guard})
  end

  @doc "The document process behind a doc reference (that of a document or a subdocument)."
  def proc({:yex_doc, pid, _guard}), do: pid
  def proc({:yex_subdoc, pid, _tag, _guard}), do: pid
  def proc(pid) when is_pid(pid), do: pid

  # (the reference goes along, so that the document stays until the call is handled)
  def call(ref, msg) do
    case GenServer.call(proc(ref), {ref, msg}, :infinity) do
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

  @doc """
  Like `read/3`, but `fun` returns `{reply, doc}`: the caches and search markers of that doc
  are kept.
  """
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
  defp txn_ref({:yex_txn, _doc, ref}), do: ref
  defp txn_ref(_), do: nil

  @impl true
  def init({%{store: s} = doc, starter, ref}) do
    send(starter, {ref, Guard.first({:released, :document})})
    with %{parent: {parent, _id}} <- s.extra, do: Process.monitor(parent)
    {:ok, %{doc | store: %{s | host: self()}}, @pause}
  end

  @impl true
  def handle_info({:DOWN, mon, :process, pid, _}, %{store: s} = doc) do
    case s.txn do
      %{owner_mon: ^mon} ->
        # The owner of the open transaction died: commit it (like the NIF resource being
        # freed) without delivering events, since there is nobody to deliver them for.
        doc = LocalDoc.commit_transaction(%{doc | store: %{s | subs: %{}}})
        {:noreply, put_in(doc.store.subs, s.subs), pause()}

      _ ->
        {:noreply, %{doc | store: drop_parent(s, pid)}, pause()}
    end
  end

  # the last handle of the document, a subscription or an undo manager is gone
  def handle_info({:released, :document}, doc) do
    if is_map_key(doc.store.extra, :parent), do: Yex.Pure.Subdocs.clear_parent(self())
    {:stop, :normal, doc}
  end

  # (what is dropped here can hold handles in turn, so clean up at once)
  def handle_info({:released, {:sub, id}}, %{store: s} = doc),
    do: {:noreply, %{doc | store: %{s | subs: Map.delete(s.subs, id)}}, :hibernate}

  def handle_info({:released, {:undo, ref}}, %{store: s} = doc),
    do: {:noreply, %{doc | store: Yex.Pure.Undo.drop(s, ref)}, :hibernate}

  def handle_info(:timeout, doc), do: {:noreply, doc, paused()}

  def handle_info(_, doc), do: {:noreply, doc, pause()}

  @doc """
  To call when a process that is called with handles has had nothing to do for `:pause` or
  for what this returned last: cleans up, and returns the next timeout.
  """
  def paused do
    if Process.put(:yex_pure_paused, true) do
      :hibernate
    else
      :erlang.garbage_collect(self(), type: :minor)
      @idle
    end
  end

  @doc "The timeout after a call."
  def pause do
    Process.delete(:yex_pure_paused)
    @pause
  end

  @impl true
  def handle_call({_ref, msg}, {pid, _} = from, doc) do
    Process.put(:yex_pure_caller, pid)

    try do
      {r, doc2} = handle(msg, from, doc)
      {:reply, {:ok, r}, %{doc2 | store: flush(doc2.store), handle: nil}, pause()}
    catch
      kind, reason ->
        Yex.Pure.Subdocs.forget_insertions()
        {:reply, {:raise, kind, reason, __STACKTRACE__}, doc, pause()}
    end
  end

  # a subdocument outliving its parent goes on as a document of its own
  defp drop_parent(%{extra: %{parent: {pid, _id}}} = s, pid) do
    Yex.Pure.Subdocs.clear_parent(self())
    %{s | extra: Map.delete(s.extra, :parent)}
  end

  defp drop_parent(s, _pid), do: s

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
    {r, %{doc | store: Store.keep_caches(s, s2)}}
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
    {ref, put_in(doc.store.txn[:owner_mon], Process.monitor(caller))}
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
