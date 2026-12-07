defmodule Yex.Pure.DocProc do
  @moduledoc false
  # Owns the state of one document (what the NIF resource used to hold). Every operation
  # is a function `state -> {reply, state}` run inside this process.
  use GenServer

  @idle 5_000

  alias Yex.Pure.{Store, Txn}

  def start(opts) do
    owner = self()
    {:ok, pid} = GenServer.start(__MODULE__, {opts, owner})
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

  @doc "Runs `fun` as a write. `txn` is the caller's current transaction (or nil)."
  def write(pid, txn, fun), do: call(pid, {:write, txn_ref(txn), fun})
  def read(pid, txn, fun), do: call(pid, {:read, txn_ref(txn), fun})
  def raw(pid, fun), do: call(pid, {:raw, fun})

  defp txn_ref(nil), do: nil
  defp txn_ref({:yex_txn, _pid, ref}), do: ref
  defp txn_ref(_), do: nil

  @impl true
  def init({opts, owner}) do
    Process.monitor(owner)
    {:ok, struct(Store, opts)}
  end

  @impl true
  # A NIF resource lived as long as something referenced it. A process cannot know that,
  # so a document process stays alive after its creator exits (known limitation of the
  # experiment) and only hibernates when idle.
  def handle_info({:DOWN, mon, :process, _, _}, s) do
    case s.txn do
      %{owner_mon: ^mon} ->
        # The owner of the open transaction died: commit it (like the NIF resource being
        # freed) without delivering events, since there is nobody to deliver them for.
        subs = s.subs
        s = Txn.commit(%{s | subs: %{}})
        {:noreply, %{s | subs: subs}, @idle}

      _ ->
        {:noreply, s, @idle}
    end
  end
  def handle_info(:timeout, s), do: {:noreply, s, :hibernate}

  def handle_info(_, s), do: {:noreply, s, @idle}

  @impl true
  def handle_call(msg, {pid, _} = from, s) do
    Process.put(:yex_pure_caller, pid)
    handle(msg, from, s)
  end

  defp handle({:write, ref, fun}, _from, s) do
    guarded(s, fn ->
      cond do
        s.txn != nil and s.txn.ref == ref ->
          fun.(s)

        s.txn != nil ->
          raise Yex.TransactionAcqError, "Failed to acquire transaction: another transaction is in progress"

        true ->
          s = Txn.begin(s, nil, make_ref())
          {r, s} = fun.(s)
          {r, Txn.commit(s)}
      end
    end)
  end

  defp handle({:read, ref, fun}, _from, s) do
    guarded(s, fn ->
      cond do
        s.txn != nil and s.txn.ref != ref ->
          raise Yex.TransactionAcqError, "Failed to acquire transaction: another transaction is in progress"

        true ->
          {r, _} = fun.(s)
          {r, s}
      end
    end)
  end

  defp handle({:raw, fun}, _from, s), do: guarded(s, fn -> fun.(s) end)

  defp handle({:begin, origin}, {caller, _}, s) do
    guarded(s, fn ->
      if s.txn != nil do
        raise Yex.TransactionAcqError, "Failed to acquire transaction: another transaction is in progress"
      end

      ref = make_ref()
      s = Txn.begin(s, origin, ref)
      s = put_in(s.txn[:owner_mon], Process.monitor(caller))
      {{:yex_txn, self(), ref}, s}
    end)
  end

  defp handle({:commit, ref}, _from, s) do
    guarded(s, fn ->
      if s.txn != nil and s.txn.ref == ref do
        if mon = s.txn[:owner_mon], do: Process.demonitor(mon, [:flush])
        {:ok, Txn.commit(s)}
      else
        {:ok, s}
      end
    end)
  end

  defp guarded(s, f) do
    {r, s2} = f.()
    {:reply, {:ok, r}, s2, @idle}
  catch
    kind, reason -> {:reply, {:raise, kind, reason, __STACKTRACE__}, s, @idle}
  end
end
