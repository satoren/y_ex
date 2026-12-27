defmodule Yex.Pure.Guard.Polling do
  @moduledoc false
  # Guards without native code (see Yex.Pure.Guard).
  #
  # A guard is a binary of more than 64 bytes. Such a binary is stored once, outside of
  # the heaps, and counts what refers to it: the heaps and mailboxes of all processes (a
  # closure too), ETS tables, persistent terms. The one process here holds every guard and
  # reads the counts of its own binaries with `Process.info/2`: a count of 1 means that
  # only this process is left. It looks once a second, so the message comes that much
  # later than the garbage collection.
  #
  # A copy sent to another node is not counted, as a resource sent there was not.
  use GenServer

  @size 72
  @content String.pad_trailing("(a Yex handle: tells when it is garbage collected)", @size)
  @interval 1_000
  # so many new guards are not left to the next regular look
  @many 1_000

  @type t :: binary()

  @doc "A term of which the last copy going away sends `message` to `pid`."
  @spec new(pid(), term()) :: t()
  def new(pid, message) do
    guard = :binary.copy(@content)
    server = server()
    # (a process that has no other binary, see hold/4)
    spawn(fn -> hold(server, guard, pid, message) end)
    guard
  end

  @doc "`new/2` for a process that has just started and has no guard yet."
  @spec first(term()) :: t()
  def first(message) do
    guard = :binary.copy(@content)
    hold(server(), guard, self(), message)
    guard
  end

  # The counts come with the address of the binary only. The process that runs this has no
  # other guard, so it knows which address that is.
  defp hold(server, guard, pid, message) do
    {:binary, binaries} = Process.info(self(), :binary)
    {address, _, _} = List.keyfind(binaries, @size, 1)
    send(server, {:hold, address, guard, pid, message})
  end

  @doc "Looks for guards that are gone now instead of at the next regular look (for tests)."
  def sweep, do: GenServer.call(server(), :sweep, :infinity)

  defp server do
    with nil <- Process.whereis(__MODULE__) do
      case GenServer.start(__MODULE__, [], name: __MODULE__, spawn_opt: [fullsweep_after: 10]) do
        {:ok, pid} -> pid
        {:error, {:already_started, pid}} -> pid
      end
    end
  end

  # held: address => {guard, pid, message}; new: how many were not there at the last look
  @impl true
  def init(_), do: {:ok, %{held: %{}, new: 0, timer: nil}}

  @impl true
  def handle_info({:hold, address, guard, pid, message}, st) do
    held = Map.put(st.held, address, {guard, pid, message})
    st = %{st | held: held, new: st.new + 1}

    if st.new >= max(@many, div(map_size(held), 4)) do
      {:noreply, look(st)}
    else
      {:noreply, if(st.timer, do: st, else: wait(st, @interval))}
    end
  end

  def handle_info(:look, st), do: {:noreply, look(st)}
  def handle_info(_, st), do: {:noreply, st}

  @impl true
  def handle_call(:sweep, _from, st), do: {:reply, :ok, look(st)}

  defp look(st) do
    {us, held} = :timer.tc(fn -> drop_unused(st.held) end)
    if st.timer, do: Process.cancel_timer(st.timer)
    st = %{st | held: held, new: 0, timer: nil}
    # (with very many guards, looking takes at most about 2% of the time)
    if held == %{}, do: st, else: wait(st, max(@interval, div(us, 20)))
  end

  defp wait(st, ms), do: %{st | timer: Process.send_after(self(), :look, ms)}

  defp drop_unused(held) do
    {:binary, binaries} = Process.info(self(), :binary)

    Enum.reduce(binaries, held, fn
      {address, @size, 1}, held when is_map_key(held, address) ->
        {{_guard, pid, message}, held} = Map.pop(held, address)
        send(pid, message)
        held

      _, held ->
        held
    end)
  end
end
