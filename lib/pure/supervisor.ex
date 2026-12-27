defmodule Yex.Pure.Supervisor do
  @moduledoc false
  # Supervises the processes all documents share. It owns their ETS tables: what these hold
  # (events not taken yet, for one) outlives a restart of the process that tends them.
  use Supervisor
  alias Yex.Pure.{EventBuffer, Guard}

  @buffers :yex_pure_event_buffers
  @events :yex_pure_events
  # document process => that of the document it is a subdocument of (Yex.Pure.Subdocs)
  @parents :yex_pure_doc_parents

  def start_link(_), do: Supervisor.start_link(__MODULE__, [], name: __MODULE__)

  @doc """
  Makes sure the tables are there. They are while the `:y_ex` application runs, but a
  document works without it too (in a script run with `--no-start`, say).
  """
  def ensure_started do
    if :ets.whereis(@parents) == :undefined, do: start_alone(), else: :ok
  end

  # under a process of its own: the caller may be short-lived
  defp start_alone do
    {pid, mon} =
      spawn_monitor(fn ->
        started = start_link([])
        receive do: ({:wait, from, ref} -> send(from, {ref, :started}))
        with {:ok, _} <- started, do: Process.sleep(:infinity)
      end)

    send(pid, {:wait, self(), mon})
    receive do: ({^mon, :started} -> Process.demonitor(mon, [:flush]))
    :ok
  end

  @impl true
  def init(_) do
    :ets.new(@buffers, [:named_table, :public, read_concurrency: true, write_concurrency: true])
    # (:auto, as it is twice as fast as none with many documents changing at once)
    :ets.new(@events, [:named_table, :public, :ordered_set, write_concurrency: :auto])
    # (the last one, which ensure_started/0 looks for)
    :ets.new(@parents, [:named_table, :public, :set, read_concurrency: true])

    Supervisor.init([EventBuffer | Guard.children()], strategy: :one_for_one)
  end
end

defmodule Yex.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    # (a document made earlier has started it)
    with {:error, {:already_started, pid}} <- Yex.Pure.Supervisor.start_link([]), do: {:ok, pid}
  end
end
