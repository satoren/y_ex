defmodule Yex.Pure.EventBuffer do
  @moduledoc false
  # Event buffers live in a public ETS table owned by a long-lived process, keyed by a
  # reference: {ref, owner, events (reversed), notified?}. A buffer is `{ref, guard}`: its
  # entry goes with the last copy of that (Yex.Pure.Guard) or with the owner.
  use GenServer

  @table :yex_pure_event_buffers
  @parents :yex_pure_doc_parents

  # (the name is taken before the tables are there, the last of which this looks for)
  def ensure_started do
    if :ets.whereis(@parents) == :undefined do
      case GenServer.start(__MODULE__, [], name: __MODULE__) do
        {:ok, _} -> :ok
        {:error, {:already_started, pid}} -> GenServer.call(pid, :started)
      end
    else
      :ok
    end
  end

  @impl true
  def init(_) do
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      write_concurrency: true,
      read_concurrency: true
    ])

    :ets.new(@parents, [:named_table, :public, :set, read_concurrency: true])
    {:ok, %{}}
  end

  @impl true
  def handle_call(:started, _from, st), do: {:reply, :ok, st}

  def handle_call({:watch, pid}, _from, st) do
    st = if Map.has_key?(st, pid), do: st, else: Map.put(st, pid, Process.monitor(pid))
    {:reply, :ok, st}
  end

  @impl true
  def handle_info({:released, ref}, st) do
    :ets.delete(@table, ref)
    {:noreply, st}
  end

  def handle_info({:DOWN, _, :process, pid, _}, st) do
    :ets.match_delete(@table, {:_, pid, :_, :_})
    {:noreply, Map.delete(st, pid)}
  end

  def new do
    ensure_started()
    ref = make_ref()
    :ets.insert(@table, {ref, self(), [], false})
    GenServer.call(__MODULE__, {:watch, self()})
    {ref, Yex.Pure.Guard.new(Process.whereis(__MODULE__), {:released, ref})}
  end

  def lookup({ref, _guard}) when is_reference(ref) do
    ensure_started()

    case :ets.lookup(@table, ref) do
      [{^ref, owner, events, notified}] -> {owner, events, notified}
      [] -> nil
    end
  end

  def lookup(_), do: nil

  def validate!(nil, _pid), do: :ok

  def validate!(buffer, pid) do
    case lookup(buffer) do
      {^pid, _, _} ->
        :ok

      {_other, _, _} ->
        raise ArgumentError,
              "a Yex.EventBuffer can only be subscribed with by the process that created it"

      nil ->
        raise ArgumentError,
              "a Yex.EventBuffer can only be subscribed with by the process that created it"
    end
  end

  def push({ref, _guard} = buffer, msg) do
    case :ets.lookup(@table, ref) do
      [{^ref, owner, events, notified}] ->
        caller = Process.get(:yex_pure_caller)
        notify = caller != owner and not notified
        :ets.insert(@table, {ref, owner, [msg | events], notified or notify})
        if notify, do: send(owner, {:yex_event_buffer, buffer})
        :ok

      [] ->
        :ok
    end
  end

  def take({ref, _guard} = buffer) do
    check_owner!(buffer)
    [{^ref, owner, events, _}] = :ets.lookup(@table, ref)
    :ets.insert(@table, {ref, owner, [], false})
    Enum.reverse(events)
  end

  def clear({ref, _guard} = buffer) do
    check_owner!(buffer)
    [{^ref, owner, events, _}] = :ets.lookup(@table, ref)
    :ets.insert(@table, {ref, owner, [], false})
    length(events)
  end

  def size(buffer) do
    case lookup(buffer) do
      {_, events, _} -> length(events)
      nil -> 0
    end
  end

  defp check_owner!(buffer) do
    me = self()

    case lookup(buffer) do
      {^me, _, _} ->
        :ok

      _ ->
        raise ArgumentError, "a Yex.EventBuffer can only be used by the process that created it"
    end
  end
end
