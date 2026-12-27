defmodule Yex.Pure.EventBuffer do
  @moduledoc false
  # Event buffers live in two public ETS tables, which Yex.Pure.Supervisor owns:
  #
  #   buffers  {ref, owner, notified}
  #   events   {{ref, seq}, event}, in the order of the unique integers `seq`
  #
  # Documents and awarenesses add events from their own processes while the owner takes: each
  # event is a row of its own, so that neither side writes over what the other did.
  #
  # A buffer is `{ref, guard}`: its rows go with the last copy of that (Yex.Pure.Guard) or
  # with the owner. The process here sees to it.
  use GenServer
  alias Yex.Pure.{Guard, Supervisor}

  @buffers :yex_pure_event_buffers
  @events :yex_pure_events
  # where `notified` is in the row
  @notified 3
  # comes before every `seq`
  @first -1.0e300

  def start_link(_), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  # state: owner => monitor
  @impl true
  def init(_) do
    owners = :ets.select(@buffers, [{{:_, :"$1", :_}, [], [:"$1"]}])
    {:ok, Enum.reduce(owners, %{}, &watch(&2, &1))}
  end

  defp watch(st, pid) when is_map_key(st, pid), do: st
  defp watch(st, pid), do: Map.put(st, pid, Process.monitor(pid))

  @impl true
  def handle_call({:watch, pid}, _from, st), do: {:reply, :ok, watch(st, pid)}

  @impl true
  def handle_info({:released, ref}, st) do
    drop(ref)
    {:noreply, st}
  end

  def handle_info({:DOWN, _, :process, pid, _}, st) do
    @buffers |> :ets.select([{{:"$1", pid, :_}, [], [:"$1"]}]) |> Enum.each(&drop/1)
    {:noreply, Map.delete(st, pid)}
  end

  def handle_info(_, st), do: {:noreply, st}

  defp drop(ref) do
    :ets.delete(@buffers, ref)
    delete_events(ref)
  end

  def new do
    Supervisor.ensure_started()
    ref = make_ref()
    :ets.insert(@buffers, {ref, self(), 0})
    GenServer.call(__MODULE__, {:watch, self()})
    {ref, Guard.new(Process.whereis(__MODULE__), {:released, ref})}
  end

  def validate!(nil, _pid), do: :ok

  def validate!(buffer, pid) do
    if not match?({^pid, _}, row(buffer)) do
      raise ArgumentError,
            "a Yex.EventBuffer can only be subscribed with by the process that created it"
    end

    :ok
  end

  # {owner, notified}, nil when there is no such buffer. (The table is there when one is.)
  defp row({ref, _guard}) when is_reference(ref) do
    case :ets.lookup(@buffers, ref) do
      [{_, owner, notified}] -> {owner, notified}
      [] -> nil
    end
  end

  defp row(_), do: nil

  def push({ref, _guard} = buffer, msg) do
    with [{_, owner, _}] <- :ets.lookup(@buffers, ref) do
      :ets.insert(@events, {{ref, System.unique_integer([:monotonic])}, msg})

      # The owner looks after its own calls. For a change made elsewhere it is told, once
      # until it takes.
      if Process.get(:yex_pure_caller) != owner and first_notice?(ref),
        do: send(owner, {:yex_event_buffer, buffer})
    end

    :ok
  end

  # (counts up to 2 only; no row when the buffer was dropped just now)
  defp first_notice?(ref) do
    :ets.update_counter(@buffers, ref, {@notified, 1, 2, 2}) == 1
  rescue
    ArgumentError -> false
  end

  @doc "Takes all events, in order."
  def take({ref, _guard} = buffer) do
    own!(buffer)

    take_next(ref, :ets.next(@events, {ref, @first}), [])
  end

  defp take_next(ref, {ref, _} = key, taken) do
    [{_, msg}] = :ets.take(@events, key)
    take_next(ref, :ets.next(@events, key), [msg | taken])
  end

  defp take_next(_ref, _other, taken), do: Enum.reverse(taken)

  def clear({ref, _guard} = buffer) do
    own!(buffer)
    delete_events(ref)
  end

  def size({ref, _guard}), do: :ets.select_count(@events, [{{{ref, :_}, :_}, [], [true]}])

  defp delete_events(ref), do: :ets.select_delete(@events, [{{{ref, :_}, :_}, [], [true]}])

  # The buffer has to be the caller's. That happens before the events are read: the owner is
  # told again of one that comes later.
  defp own!({ref, _guard} = buffer) do
    me = self()

    case row(buffer) do
      {^me, 0} ->
        :ok

      {^me, _} ->
        :ets.update_element(@buffers, ref, {@notified, 0})

      _ ->
        raise ArgumentError, "a Yex.EventBuffer can only be used by the process that created it"
    end
  end
end
