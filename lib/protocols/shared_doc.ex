defmodule Yex.Sync.SharedDoc do
  @moduledoc """
  This process handles messages for yjs protocol sync and awareness.
  https://github.com/yjs/y-protocols

  Persistence is supported by passing persistence module.
  see Yex.Sync.SharedDoc.PersistenceBehaviour

  If the observer process does not exist, it will automatically terminate.
  """
  use Yex.DocServer

  require Logger
  alias Yex.{Sync, Doc, Awareness}

  @default_auto_exit_timeout 5_000
  @auto_exit_check {__MODULE__, :auto_exit_check}
  @delayed_auto_exit {__MODULE__, :delayed_auto_exit}
  @awareness_flush {__MODULE__, :awareness_flush}
  @flush {__MODULE__, :flush}

  @typedoc """
  Launch Parameters

    * `:doc_name` - The name of the document.
    * `:persistence` - Persistence module that implements PersistenceBehaviour.
    * `:auto_exit` - Automatically terminate the SharedDoc process when there is no longer a process to receive update notifications.
    * `:auto_exit_timeout` - With `:auto_exit`, how long (in milliseconds) to wait for the first observer after start before terminating. Defaults to 5000. `:infinity` disables this check.
    * `:auto_exit_delay` - With `:auto_exit`, how long (in milliseconds) to wait after the last observer left before terminating. An observer joining in the meantime cancels it, which avoids reloading the document when a client reconnects. Defaults to 0: terminate immediately.
    * `:awareness_throttle` - Window (in milliseconds) in which awareness updates are batched. The first update is broadcast immediately; the clients updated during the following window are then broadcast together in a single message. This bounds the number of messages when clients move their cursor quickly. Defaults to 0: every update is broadcast immediately.
    * `:flush_interval` - With a persistence implementing `c:PersistenceBehaviour.flush/3`, how long (in milliseconds) a change to the document waits before `flush/3` is called. The changes made in the meantime are flushed together, and nothing is flushed while the document does not change. Changes still pending are flushed when the SharedDoc stops; pass `trap_exit: true` so this also runs on a supervisor's shutdown (within the child's `:shutdown` timeout). Defaults to `nil`: `flush/3` is never called.
    * `:trap_exit` - Trap exit signals, so that `terminate/2`, and with it the persistence's `unbind/3`, also runs when the SharedDoc is shut down by its supervisor, for example when the application stops. Without it, the shutdown kills the process and `unbind/3` is not called. Exits of linked processes keep their usual effect: a normal exit is ignored, any other stops the SharedDoc with the same reason. However, a SharedDoc started with `start_link` then also stops when its parent process exits normally. Defaults to `false`.
    * `:doc_option` - Options for the document.

  """
  @type launch_param ::
          {:doc_name, String.t()}
          | {:persistence, {module() | {module(), init_arg :: term()}}}
          | {:auto_exit, boolean()}
          | {:auto_exit_timeout, timeout()}
          | {:auto_exit_delay, non_neg_integer()}
          | {:awareness_throttle, non_neg_integer()}
          | {:flush_interval, pos_integer() | nil}
          | {:trap_exit, boolean()}
          | {:doc_option, Yex.Doc.Options.t()}

  @doc """
  Send a message to the SharedDoc process.
  message mus be represented in the Yjs protocol default format.
  type supports sync and awareness.
  """
  @spec send_yjs_message(GenServer.server(), binary()) :: :ok | {:error, term()}
  def send_yjs_message(server, message) when is_binary(message) do
    process_message_v1(server, message, self())
    |> handle_process_message_result(server)
  end

  @doc """
  Start the initial state exchange.

  """
  @spec start_sync(GenServer.server(), binary()) :: :ok | {:error, term()}
  def start_sync(server, step1_message) do
    process_message_v1(server, step1_message, self())
    |> handle_process_message_result(server)
  end

  defp handle_process_message_result(result, server) do
    case result do
      {:ok, replies} ->
        Enum.each(replies, fn reply ->
          send(self(), {:yjs, reply, server})
        end)

        :ok

      error ->
        error
    end
  end

  @doc """
  Receive doc update notifications in the calling process.
  """
  @spec observe(GenServer.server()) :: :ok
  def observe(server) do
    GenServer.call(server, {:observe, self()})
  end

  @doc """
  Stop receiving doc update notifications in the calling process.

  If auto_exit is started with true(default), the SharedDoc process will automatically stop when there is no longer a process to receive update notifications.
  """
  @spec unobserve(GenServer.server()) :: :ok
  def unobserve(server) do
    GenServer.call(server, {:unobserve, self()})
  end

  @doc """
  Get the current state of the document.

  Returns the Doc struct that represents the current state of the shared document.
  Note: If you manipulate the structure obtained with this function from a different Node (Erlang VM node), some features may not work (e.g., observe). Please be careful.
  """
  @spec get_doc(GenServer.server()) :: Doc.t()
  def get_doc(server), do: GenServer.call(server, :get_doc)

  @doc """
  Update the document with the given function.

  The function should take a Doc struct as its argument and modify it as needed.
  The timeout parameter specifies how long to wait for the update to complete (defaults to 5000ms).

  Returns :ok on success or {:error, reason} on failure.

  If the function raises, throws, or exits, the SharedDoc process keeps running and
  `{:error, reason}` is returned. The update is not atomic: changes the function made
  to the document before failing are kept and synced to observers, so retrying the
  same function may apply those changes twice.

  ## Examples
      iex> {:ok, shared_doc} = SharedDoc.start_link(doc_name: "document_name")
      iex> SharedDoc.update_doc(shared_doc, fn doc -> Yex.Doc.get_array(doc, "array") |> Array.insert(0, "updated_data") end) # update the document
      :ok
      iex> SharedDoc.get_doc(shared_doc) |> Yex.Doc.get_array("array") |> Yex.Array.to_json() # check the update
      ["updated_data"]
  """
  @spec update_doc(GenServer.server(), (Doc.t() -> term()), timeout()) ::
          :ok | {:error, term()}
  def update_doc(server, fun, timeout \\ 5000) do
    GenServer.call(server, {:update_doc, fun}, timeout)
  end

  @impl true
  def init(option, %{doc: doc, awareness: awareness} = state) do
    doc_name = Keyword.fetch!(option, :doc_name)
    auto_exit = Keyword.get(option, :auto_exit, true)

    {persistence, persistence_init_arg} =
      case Keyword.get(option, :persistence) do
        {module, init_arg} -> {module, init_arg}
        module -> {module, nil}
      end

    Code.ensure_loaded(persistence)

    # Exit signals (e.g. `:shutdown` from the supervisor when the application
    # stops) kill a process that does not trap them, without `terminate/2`.
    # See the `:EXIT` clauses of `handle_info/2` for linked processes.
    if Keyword.get(option, :trap_exit, false) do
      Process.flag(:trap_exit, true)
    end

    Awareness.clean_local_state(awareness)

    persistence_state =
      if function_exported?(persistence, :bind, 3) do
        persistence.bind(persistence_init_arg, doc_name, doc)
      else
        persistence_init_arg
      end

    state =
      assign(
        state,
        %{
          doc_name: doc_name,
          persistence: persistence,
          persistence_state: persistence_state,
          auto_exit: auto_exit,
          auto_exit_delay: Keyword.get(option, :auto_exit_delay, 0),
          delayed_auto_exit: nil,
          awareness_throttle: Keyword.get(option, :awareness_throttle, 0),
          awareness_pending: nil,
          flush_interval: Keyword.get(option, :flush_interval),
          flush_scheduled: false,
          observer_process: %{},
          origin_client_map: %{}
        }
      )

    # With auto_exit, stop if no process has observed the document by the timeout.
    case Keyword.get(option, :auto_exit_timeout, @default_auto_exit_timeout) do
      timeout when auto_exit and is_integer(timeout) ->
        Process.send_after(self(), @auto_exit_check, timeout)

      _ ->
        :ok
    end

    {:ok, state}
  end

  @impl true
  def handle_call({:observe, client}, _from, state) do
    observer_process =
      Map.put_new_lazy(state.assigns.observer_process, client, fn -> Process.monitor(client) end)

    state =
      state
      |> assign(:observer_process, observer_process)
      |> assign(:delayed_auto_exit, nil)

    {:reply, :ok, state}
  end

  @impl true
  def handle_call({:unobserve, client}, _from, state) do
    observed? = Map.has_key?(state.assigns.observer_process, client)
    state = do_remove_observer_process(client, state)

    case state.assigns.auto_exit_delay do
      # A client that was not observing leaves no observer behind: the
      # initial auto_exit_timeout check still waits for the first observer.
      _delay when not observed? ->
        {:reply, :ok, state}

      0 ->
        # An explicit check instead of a 0 timeout, which any other message
        # (e.g. a trapped exit of a linked process) would cancel. A message
        # already queued, such as a new observer, is still handled first.
        send(self(), @auto_exit_check)
        {:reply, :ok, state}

      _delay ->
        {:reply, :ok, delay_auto_exit(state)}
    end
  end

  @impl true
  def handle_call(:get_doc, _from, %{doc: doc} = state) do
    {:reply, doc, state}
  end

  @impl true
  def handle_call({:update_doc, fun}, _from, state) do
    reply =
      try do
        fun.(state.doc)
        :ok
      rescue
        e -> {:error, e}
      catch
        kind, reason -> {:error, {kind, reason}}
      end

    {:reply, reply, state}
  end

  defp do_remove_observer_process(client, state) do
    {ref, observer_process} = Map.pop(state.assigns.observer_process, client)

    if ref != nil do
      Process.demonitor(ref)
    end

    assign(state, :observer_process, observer_process)
    |> remove_awareness_clients_by_origin(client)
  end

  defp remove_awareness_clients_by_origin(state, origin) do
    Awareness.remove_states(state.awareness, Map.get(state.assigns.origin_client_map, origin, []))

    assign(state, :origin_client_map, Map.delete(state.assigns.origin_client_map, origin))
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    state = do_remove_observer_process(pid, state)

    case state.assigns.auto_exit_delay do
      0 -> maybe_auto_exit(state)
      _delay -> {:noreply, delay_auto_exit(state)}
    end
  end

  # With `:trap_exit`, exit signals are trapped to run `terminate/2` on
  # shutdown. Exits of linked
  # processes keep their usual effect: a normal one is ignored, any other
  # stops the SharedDoc with the same reason. The parent's exit is handled by
  # GenServer itself.
  def handle_info({:EXIT, _pid, :normal}, state), do: {:noreply, state}
  def handle_info({:EXIT, _pid, reason}, state), do: {:stop, reason, state}

  # Once observers have come and gone, the delayed exit decides, not the
  # initial check.
  def handle_info(@auto_exit_check, %{assigns: %{delayed_auto_exit: ref}} = state)
      when ref != nil,
      do: {:noreply, state}

  def handle_info(@auto_exit_check, state), do: maybe_auto_exit(state)

  # Only the latest delayed exit counts: an observer joining since cleared it,
  # and the next departure scheduled a new one.
  def handle_info({@delayed_auto_exit, ref}, %{assigns: %{delayed_auto_exit: ref}} = state),
    do: maybe_auto_exit(state)

  def handle_info({@delayed_auto_exit, _stale_ref}, state), do: {:noreply, state}

  # Nothing returns a callback timeout: a stray `:timeout` message is ignored.
  def handle_info(:timeout, state), do: {:noreply, state}

  # End of an awareness window: broadcasts the clients updated during it, in a
  # single message. Updates from different origins are sent to every observer.
  def handle_info(@awareness_flush, %{assigns: %{awareness_pending: {clients, origin}}} = state) do
    if MapSet.size(clients) > 0 do
      origin = if origin in [:mixed, :none], do: nil, else: origin
      broadcast_awareness(state.awareness, MapSet.to_list(clients), origin, state)
    end

    {:noreply, assign(state, :awareness_pending, nil)}
  end

  # A failing flush, say a storage outage, must not stop the document: it is
  # logged and retried after another interval.
  def handle_info(@flush, state) do
    case safe_flush(state) do
      {:ok, persistence_state} ->
        {:noreply, assign(state, %{persistence_state: persistence_state, flush_scheduled: false})}

      :error ->
        Process.send_after(self(), @flush, state.assigns.flush_interval)
        {:noreply, state}
    end
  end

  defp safe_flush(%{assigns: assigns} = state) do
    {:ok, assigns.persistence.flush(assigns.persistence_state, assigns.doc_name, state.doc)}
  catch
    kind, reason ->
      Logger.error(
        "Failed to flush #{inspect(assigns.doc_name)}: " <>
          Exception.format(kind, reason, __STACKTRACE__)
      )

      :error
  end

  # An exit already pending is kept: a duplicate departure does not restart it.
  defp delay_auto_exit(%{assigns: %{delayed_auto_exit: ref}} = state) when ref != nil, do: state

  defp delay_auto_exit(state) do
    if state.assigns.auto_exit and state.assigns.observer_process === %{} do
      ref = make_ref()
      Process.send_after(self(), {@delayed_auto_exit, ref}, state.assigns.auto_exit_delay)
      assign(state, :delayed_auto_exit, ref)
    else
      state
    end
  end

  defp maybe_auto_exit(state) do
    if state.assigns.auto_exit and state.assigns.observer_process === %{} do
      {:stop, :normal, state}
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_awareness_update(
        awareness,
        %{removed: removed, added: added, updated: updated} = event,
        origin,
        state
      ) do
    updated_clients = added ++ updated ++ removed
    state = update_origin_client_map(state, origin, event)

    case state.assigns do
      %{awareness_throttle: 0} ->
        broadcast_awareness(awareness, updated_clients, origin, state)
        {:noreply, state}

      # A window is open: the update waits for its end.
      %{awareness_pending: {clients, pending_origin}} ->
        pending = {
          MapSet.union(clients, MapSet.new(updated_clients)),
          if(pending_origin in [:none, origin], do: origin, else: :mixed)
        }

        {:noreply, assign(state, :awareness_pending, pending)}

      %{awareness_throttle: throttle} ->
        broadcast_awareness(awareness, updated_clients, origin, state)
        Process.send_after(self(), @awareness_flush, throttle)
        # The window starts empty: the update above was already broadcast, so
        # its origin does not count.
        {:noreply, assign(state, :awareness_pending, {MapSet.new(), :none})}
    end
  end

  defp broadcast_awareness(awareness, clients, origin, state) do
    with {:ok, update} <- Awareness.encode_update(awareness, clients),
         {:ok, message} <- Sync.message_encode({:awareness, update}) do
      broadcast_to_users(message, origin, state)
    else
      error -> Logger.warning("Failed to broadcast awareness update: #{inspect(error)}")
    end
  end

  defp update_origin_client_map(
         state,
         nil,
         _event
       ) do
    state
  end

  defp update_origin_client_map(
         state,
         origin,
         %{removed: removed, added: added, updated: _updated}
       ) do
    # state.assigns.origin_client_map
    removed = MapSet.new(removed)

    origin_client_map =
      Map.update(state.assigns.origin_client_map, origin, added, fn prev ->
        (added ++ prev)
        |> Enum.uniq()
        |> Enum.reject(&MapSet.member?(removed, &1))
      end)

    assign(state, :origin_client_map, origin_client_map)
  end

  @impl true
  def handle_update_v1(_doc, update, origin, %{assigns: assigns} = state) do
    state =
      if function_exported?(assigns.persistence, :update_v1, 4) do
        persistence_state =
          assigns.persistence.update_v1(
            state.assigns.persistence_state,
            update,
            state.assigns.doc_name,
            state.doc
          )

        assign(state, :persistence_state, persistence_state)
      else
        state
      end

    state = schedule_flush(state)

    with {:ok, s} <- Sync.get_update(update),
         {:ok, message} <- Sync.message_encode({:sync, s}) do
      broadcast_to_users(message, origin, state)
    else
      error ->
        Logger.warning("Failed to broadcast document update: #{inspect(error)}")
    end

    {:noreply, state}
  end

  # Flushes once per interval at most, and only after a change.
  defp schedule_flush(%{assigns: %{flush_interval: interval, flush_scheduled: false}} = state)
       when is_integer(interval) and interval > 0 do
    if function_exported?(state.assigns.persistence, :flush, 3) do
      Process.send_after(self(), @flush, interval)
      assign(state, :flush_scheduled, true)
    else
      state
    end
  end

  defp schedule_flush(state), do: state

  @impl true
  def terminate(_reason, %{assigns: assigns} = state) do
    # Changes still waiting for their flush are not lost on exit. A failing
    # flush must not prevent unbind/3.
    assigns =
      with true <- assigns.flush_scheduled,
           {:ok, persistence_state} <- safe_flush(state) do
        %{assigns | persistence_state: persistence_state}
      else
        _ -> assigns
      end

    if function_exported?(assigns.persistence, :unbind, 3) do
      assigns.persistence.unbind(assigns.persistence_state, assigns.doc_name, state.doc)
    end

    :ok
  end

  defp broadcast_to_users(message, origin, state) do
    state.assigns.observer_process
    |> Enum.filter(fn {pid, _} -> pid != origin end)
    |> Enum.each(fn {pid, _} ->
      send(pid, {:yjs, message, self()})
    end)
  end

  defmodule PersistenceBehaviour do
    @moduledoc """
    Persistence behavior for SharedDoc
    """

    @doc """
    Invoked to handle SharedDoc bind.
    Mainly used to read and set the initial values of SharedDoc


    ## Examples save the state to the filesystem
      def bind(state, doc_name, doc) do
        case File.read("path/to/" <> doc_name, [:read, :binary]) do
          {:ok, data} ->
            Yex.apply_update(doc, data)

          {:error, _} ->
            :ok
        end
      end
    """
    @callback bind(state :: term(), doc_name :: String.t(), doc :: Doc.t()) :: term()

    @doc """
    Invoked to handle SharedDoc terminate.

    It is executed when SharedDoc stops on its own (e.g. with `:auto_exit`)
    or when a callback fails. To also run it when SharedDoc is shut down by
    its supervisor, for example when the application stops, start SharedDoc
    with `trap_exit: true`, and make sure the child's `:shutdown` timeout
    (5000ms by default) leaves enough time to persist the document.
    It is never executed when the process is killed (`:brutal_kill`, or
    `Process.exit(pid, :kill)`).

    ## Examples save the state to the filesystem
        def unbind(state, doc_name, doc) do
          case Yex.encode_state_as_update(doc) do
            {:ok, update} ->
              File.write!("path/to/" <> doc_name, update, [:write, :binary])
            error ->
              error
          end

          :ok
        end
    """
    @callback unbind(state :: term(), doc_name :: String.t(), doc :: Doc.t()) :: :ok

    @doc """
    Invoked to handle all doc updates.
    """
    @callback update_v1(
                state :: term(),
                update :: binary(),
                doc_name :: String.t(),
                doc :: Doc.t()
              ) :: term()

    @doc """
    Invoked periodically while the document changes, with the `:flush_interval`
    launch parameter: at most once per interval, and only if the document
    changed since the previous call.

    Use it to save the document regularly instead of only at `unbind/3`. Changes
    still waiting for their flush when the SharedDoc stops are flushed before
    `unbind/3`, which is still invoked on exit. To also run that final flush
    when the SharedDoc is shut down by its supervisor, start SharedDoc with
    `trap_exit: true`, and make sure the child's `:shutdown` timeout (5000ms by
    default) leaves enough time for both `flush/3` and `unbind/3`.

    A periodic flush that raises, throws or exits is logged and retried after
    another interval; the SharedDoc keeps running. The final flush, when the
    SharedDoc stops, is not retried: its failure is logged and `unbind/3` is
    invoked with the state from before that flush.

    `flush/3` runs in the SharedDoc process, so a process it links to keeps the
    effect of a link: if it crashes, the SharedDoc stops, even when `flush/3`
    caught the error. To have such failures retried, run the work with
    `Task.Supervisor.async_nolink/3` rather than `Task.async/1`.

    ## Examples save the state to the filesystem
        def flush(state, doc_name, doc) do
          path = "path/to/" <> doc_name

          # Written aside then renamed: a process killed mid-write, say past
          # the shutdown timeout, leaves the previous save intact.
          File.write!(path <> ".tmp", Yex.encode_state_as_update!(doc))
          File.rename!(path <> ".tmp", path)
          state
        end
    """
    @callback flush(state :: term(), doc_name :: String.t(), doc :: Doc.t()) :: term()

    @optional_callbacks update_v1: 4, unbind: 3, flush: 3
  end
end
