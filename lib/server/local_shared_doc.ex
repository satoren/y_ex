defmodule Yex.LocalSharedDoc do
  @moduledoc """
  ### ⚠️ Experimental

  Like `Yex.LocalDoc`, this module may still change in incompatible ways.

  A process that shares one document between its observers, like `Yex.Sync.SharedDoc`,
  but holding it as a `Yex.LocalDoc` (it is a `Yex.LocalDocServer`).

  It takes the same start options, understands the same y-protocols messages and sends
  its observers the same `{:yjs, message, server}`. Two things differ, because the
  document is a value inside the process:

    * To read it, pass `read/3` a function. The function runs in the server, and only its
      result is copied to the caller. `get_doc/1` copies the whole document.
    * The function given to `update_doc/3` returns the new document, and so does the
      `bind` of the persistence module, see `Yex.LocalSharedDoc.Persistence`.

  ## Example

      iex> alias Yex.{LocalDoc, LocalSharedDoc}
      iex> {:ok, server} = LocalSharedDoc.start_link(doc_name: "document_name")
      iex> todo = LocalDoc.array("todo")
      iex> LocalSharedDoc.update_doc(server, &LocalDoc.Array.push(&1, todo, "milk"))
      :ok
      iex> LocalSharedDoc.read(server, &LocalDoc.Array.to_list(&1, todo))
      ["milk"]

  A client process, such as a channel, calls `observe/1` and forwards what it gets:

      def handle_in("yjs", {:binary, message}, socket) do
        LocalSharedDoc.send_yjs_message(socket.assigns.server, message)
        {:noreply, socket}
      end

      def handle_info({:yjs, message, _server}, socket) do
        push(socket, "yjs", {:binary, message})
        {:noreply, socket}
      end

  With `:auto_exit` (the default), the process stops when its last observer is gone.
  """
  use Yex.LocalDocServer

  alias Yex.{LocalAwareness, LocalDoc, LocalDocServer}
  alias Yex.Pure.Protocol

  @default_auto_exit_timeout 5_000
  @auto_exit_check {__MODULE__, :auto_exit_check}
  @delayed_auto_exit {__MODULE__, :delayed_auto_exit}
  @awareness_flush {__MODULE__, :awareness_flush}

  @typedoc """
  Launch Parameters

    * `:doc_name` - The name of the document. Required.
    * `:persistence` - A module implementing `Yex.LocalSharedDoc.Persistence`, or `{module, init_arg}`.
    * `:auto_exit` - Terminate when there is no longer a process observing the document. Defaults to `true`.
    * `:auto_exit_timeout` - With `:auto_exit`, how long (in milliseconds) to wait for the first observer after start before terminating. Defaults to 5000. `:infinity` disables this check.
    * `:auto_exit_delay` - With `:auto_exit`, how long (in milliseconds) to wait after the last observer left before terminating. An observer joining in the meantime cancels it, which avoids reloading the document when a client reconnects. Defaults to 0: terminate immediately.
    * `:awareness_throttle` - Window (in milliseconds) in which awareness updates are batched. The first update is broadcast immediately; the clients updated during the following window are then broadcast together in a single message. Defaults to 0: every update is broadcast immediately.
    * `:trap_exit` - Trap exit signals, so that the persistence's `unbind/3` also runs when the process is shut down by its supervisor, for example when the application stops. Exits of linked processes keep their usual effect: a normal exit is ignored, any other stops the process with the same reason. However, a process started with `start_link` then also stops when its parent process exits normally. Defaults to `false`.
    * `:doc_option` - Options for the document: a keyword list for `Yex.LocalDoc.new/1`, or a `Yex.Doc.Options`.
    * `:max_update_steps` - Drops a client's update that takes more steps than this to apply, see "Updates made to be slow" in `Yex.LocalDocServer`. `1_000_000` is a good value. Defaults to `:infinity`.

  """
  @type launch_param ::
          {:doc_name, String.t()}
          | {:persistence, module() | {module(), init_arg :: term()}}
          | {:auto_exit, boolean()}
          | {:auto_exit_timeout, timeout()}
          | {:auto_exit_delay, non_neg_integer()}
          | {:awareness_throttle, non_neg_integer()}
          | {:trap_exit, boolean()}
          | {:doc_option, keyword() | Yex.Doc.Options.t()}
          | {:max_update_steps, pos_integer() | :infinity}

  # ------------------------------------------------------------------ client side

  @doc """
  Sends a message of a client (sync or awareness, in the format of y-protocols) to the
  server. The replies arrive in the calling process as `{:yjs, reply, server}`.
  """
  @spec send_yjs_message(GenServer.server(), binary()) :: :ok | {:error, term()}
  def send_yjs_message(server, message) when is_binary(message) do
    case process_message_v1(server, message, self()) do
      {:ok, replies} -> Enum.each(replies, &send(self(), {:yjs, &1, server}))
      result -> result
    end
  end

  @doc "Starts the initial state exchange with a client's sync step 1 message."
  @spec start_sync(GenServer.server(), binary()) :: :ok | {:error, term()}
  def start_sync(server, step1_message), do: send_yjs_message(server, step1_message)

  @doc """
  Makes the calling process receive the changes, as `{:yjs, message, server}`.
  """
  @spec observe(GenServer.server()) :: :ok
  def observe(server), do: GenServer.call(server, {:observe, self()})

  @doc """
  Stops what `observe/1` started, and removes the awareness states that came from the
  calling process. With `:auto_exit`, the server stops when no observer is left.
  """
  @spec unobserve(GenServer.server()) :: :ok
  def unobserve(server), do: GenServer.call(server, {:unobserve, self()})

  @doc """
  Runs `fun` with the document in the server and returns its result.

  Only the result is copied to the calling process, so return just what is needed. The
  server handles nothing else while `fun` runs. An error in `fun` is raised in the calling
  process, and the server goes on.

      iex> alias Yex.{LocalDoc, LocalSharedDoc}
      iex> {:ok, server} = LocalSharedDoc.start_link(doc_name: "document_name")
      iex> LocalSharedDoc.read(server, &LocalDoc.Text.to_string(&1, LocalDoc.text("body")))
      ""
  """
  @spec read(GenServer.server(), (LocalDoc.t() -> result), timeout()) :: result
        when result: var
  def read(server, fun, timeout \\ 5000) when is_function(fun, 1) do
    case GenServer.call(server, {:read, fun}, timeout) do
      {:ok, result} -> result
      {kind, reason, stacktrace} -> :erlang.raise(kind, reason, stacktrace)
    end
  end

  @doc """
  The document. This copies all of it to the calling process, which takes time and memory
  with its size: prefer `read/3`. Later changes do not show in the copy.
  """
  @spec get_doc(GenServer.server()) :: LocalDoc.t()
  def get_doc(server), do: GenServer.call(server, :get_doc)

  @doc """
  Changes the document with `fun`, which takes it and returns the new one, in one
  transaction. The change is persisted and sent to every observer.

  If `fun` raises, throws or exits, or returns something else than the document, the
  document stays as it was and `{:error, reason}` is returned: `reason` is the exception,
  or `{kind, value}`.
  """
  @spec update_doc(GenServer.server(), (LocalDoc.t() -> LocalDoc.t()), timeout()) ::
          :ok | {:error, term()}
  def update_doc(server, fun, timeout \\ 5000) when is_function(fun, 1),
    do: GenServer.call(server, {:update_doc, fun}, timeout)

  # ------------------------------------------------------------------ start and stop

  @impl true
  def init(option, state) do
    doc_name = Keyword.fetch!(option, :doc_name)
    auto_exit = Keyword.get(option, :auto_exit, true)

    # Exit signals (e.g. `:shutdown` from the supervisor when the application stops) kill
    # a process that does not trap them, without `terminate/2`.
    # See the `:EXIT` clauses of `handle_info/2` for linked processes.
    if Keyword.get(option, :trap_exit, false), do: Process.flag(:trap_exit, true)

    {persistence, init_arg} =
      case Keyword.get(option, :persistence) do
        {module, init_arg} -> {module, init_arg}
        module -> {module, nil}
      end

    {doc, persistence_state} = bind(persistence, init_arg, doc_name, state.doc)

    state =
      assign(
        %{state | doc: doc, awareness: LocalAwareness.clean_local_state(state.awareness)},
        doc_name: doc_name,
        persistence: persistence,
        persistence_state: persistence_state,
        auto_exit: auto_exit,
        auto_exit_delay: Keyword.get(option, :auto_exit_delay, 0),
        delayed_auto_exit: nil,
        awareness_throttle: Keyword.get(option, :awareness_throttle, 0),
        awareness_pending: nil,
        observers: %{},
        origin_clients: %{}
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

  defp bind(nil, _init_arg, _doc_name, doc), do: {doc, nil}

  defp bind(persistence, init_arg, doc_name, doc) do
    Code.ensure_loaded!(persistence)

    case persistence.bind(init_arg, doc_name, doc) do
      {%LocalDoc{} = doc, persistence_state} ->
        {doc, persistence_state}

      other ->
        raise ArgumentError,
              "#{inspect(persistence)}.bind/3 must return {doc, state} with the loaded " <>
                "Yex.LocalDoc, got: #{inspect(other, limit: 5)}"
    end
  end

  @impl true
  def terminate(_reason, %{assigns: %{persistence: persistence} = assigns} = state) do
    if persistence_exports?(persistence, :unbind, 3),
      do: persistence.unbind(assigns.persistence_state, assigns.doc_name, state.doc)

    :ok
  end

  defp persistence_exports?(nil, _fun, _arity), do: false
  defp persistence_exports?(module, fun, arity), do: function_exported?(module, fun, arity)

  # ------------------------------------------------------------------ requests

  @impl true
  def handle_call({:observe, client}, _from, state) do
    observers =
      Map.put_new_lazy(state.assigns.observers, client, fn -> Process.monitor(client) end)

    {:reply, :ok, assign(state, observers: observers, delayed_auto_exit: nil)}
  end

  def handle_call({:unobserve, client}, _from, state) do
    observed? = Map.has_key?(state.assigns.observers, client)
    state = remove_observer(state, client)

    case state.assigns.auto_exit_delay do
      # A client that was not observing leaves no observer behind: the initial
      # auto_exit_timeout check still waits for the first observer.
      _delay when not observed? ->
        {:reply, :ok, state}

      0 ->
        # Checked by a message, so that one already queued, such as a new observer, is
        # handled first.
        send(self(), @auto_exit_check)
        {:reply, :ok, state}

      _delay ->
        {:reply, :ok, delay_auto_exit(state)}
    end
  end

  def handle_call(:get_doc, _from, state), do: {:reply, state.doc, state}

  def handle_call({:read, fun}, _from, state) do
    reply =
      try do
        {:ok, fun.(state.doc)}
      catch
        kind, reason -> {kind, reason, __STACKTRACE__}
      end

    {:reply, reply, state}
  end

  def handle_call({:update_doc, fun}, from, state) do
    case run_update(state.doc, fun) do
      {:ok, doc, update} ->
        # The reply goes first: persisting and broadcasting do not count in the caller's
        # timeout, and a persistence module may call the caller.
        GenServer.reply(from, :ok)
        {:noreply, LocalDocServer.changed(state, doc, update, nil)}

      error ->
        {:reply, error, state}
    end
  end

  defp run_update(doc, fun) do
    {doc, update} = LocalDoc.transaction_with_update(doc, nil, &check_result(fun.(&1)))
    {:ok, doc, update}
  rescue
    e -> {:error, e}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  # The transaction in it tells the document given to the function, or one made of it,
  # from an unrelated one.
  defp check_result(%LocalDoc{store: %{txn: txn}} = doc) when txn != nil, do: doc

  defp check_result(other) do
    raise ArgumentError,
          "the function given to update_doc/3 must return the document it changed, " <>
            "got: #{inspect(other, limit: 5)}"
  end

  # ------------------------------------------------------------------ messages

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    state = remove_observer(state, pid)

    case state.assigns.auto_exit_delay do
      0 -> maybe_auto_exit(state)
      _delay -> {:noreply, delay_auto_exit(state)}
    end
  end

  # With `:trap_exit`, exits of linked processes keep their usual effect. The parent's exit
  # is handled by GenServer itself.
  def handle_info({:EXIT, _pid, :normal}, state), do: {:noreply, state}
  def handle_info({:EXIT, _pid, reason}, state), do: {:stop, reason, state}

  # Once observers have come and gone, the delayed exit decides, not the initial check.
  def handle_info(@auto_exit_check, %{assigns: %{delayed_auto_exit: ref}} = state)
      when ref != nil,
      do: {:noreply, state}

  def handle_info(@auto_exit_check, state), do: maybe_auto_exit(state)

  # Only the latest delayed exit counts: an observer joining since cleared it, and the next
  # departure scheduled a new one.
  def handle_info({@delayed_auto_exit, ref}, %{assigns: %{delayed_auto_exit: ref}} = state),
    do: maybe_auto_exit(state)

  # End of an awareness window: broadcasts the clients updated during it, in a single
  # message. Updates from different origins are sent to every observer.
  def handle_info(@awareness_flush, %{assigns: %{awareness_pending: {clients, origin}}} = state) do
    if MapSet.size(clients) > 0 do
      origin = if origin in [:mixed, :none], do: nil, else: origin
      broadcast_awareness(state, MapSet.to_list(clients), origin)
    end

    {:noreply, assign(state, :awareness_pending, nil)}
  end

  # a delayed exit cancelled since, or a message that is not for this process
  def handle_info(_msg, state), do: {:noreply, state}

  # An exit already pending is kept: a duplicate departure does not restart it.
  defp delay_auto_exit(%{assigns: %{delayed_auto_exit: ref}} = state) when ref != nil, do: state

  defp delay_auto_exit(state) do
    if unused?(state) do
      ref = make_ref()
      Process.send_after(self(), {@delayed_auto_exit, ref}, state.assigns.auto_exit_delay)
      assign(state, :delayed_auto_exit, ref)
    else
      state
    end
  end

  defp maybe_auto_exit(state),
    do: if(unused?(state), do: {:stop, :normal, state}, else: {:noreply, state})

  defp unused?(%{assigns: %{auto_exit: auto_exit, observers: observers}}),
    do: auto_exit and observers == %{}

  defp remove_observer(state, client) do
    {ref, observers} = Map.pop(state.assigns.observers, client)
    if ref, do: Process.demonitor(ref)

    {clients, origin_clients} = Map.pop(state.assigns.origin_clients, client, [])

    state
    |> assign(observers: observers, origin_clients: origin_clients)
    |> LocalDocServer.remove_awareness_states(clients)
  end

  # ------------------------------------------------------------------ changes

  @impl true
  def handle_update_v1(update, origin, state) do
    state = persist(state, update)
    broadcast(state, Protocol.sync_update(update), origin)
    {:noreply, state}
  end

  defp persist(%{assigns: %{persistence: persistence} = assigns} = state, update) do
    if persistence_exports?(persistence, :update_v1, 4) do
      persistence_state =
        persistence.update_v1(assigns.persistence_state, update, assigns.doc_name, state.doc)

      assign(state, :persistence_state, persistence_state)
    else
      state
    end
  end

  @impl true
  def handle_awareness_update(%{added: added, updated: updated, removed: removed}, origin, state) do
    clients = added ++ updated ++ removed
    state = note_origin(state, origin, added, removed)

    case state.assigns do
      %{awareness_throttle: 0} ->
        broadcast_awareness(state, clients, origin)
        {:noreply, state}

      # A window is open: the update waits for its end.
      %{awareness_pending: {pending, pending_origin}} ->
        origin = if pending_origin in [:none, origin], do: origin, else: :mixed
        pending = MapSet.union(pending, MapSet.new(clients))
        {:noreply, assign(state, :awareness_pending, {pending, origin})}

      %{awareness_throttle: throttle} ->
        broadcast_awareness(state, clients, origin)
        Process.send_after(self(), @awareness_flush, throttle)
        # The window starts empty: the update above was already broadcast, so its origin
        # does not count.
        {:noreply, assign(state, :awareness_pending, {MapSet.new(), :none})}
    end
  end

  # Which awareness clients came from which process, to remove them when it leaves.
  defp note_origin(state, nil, _added, _removed), do: state
  defp note_origin(state, _origin, [], []), do: state

  defp note_origin(state, origin, added, removed) do
    origin_clients =
      Map.update(state.assigns.origin_clients, origin, added, fn clients ->
        Enum.uniq(added ++ clients) -- removed
      end)

    assign(state, :origin_clients, origin_clients)
  end

  defp broadcast_awareness(state, clients, origin),
    do: broadcast(state, LocalDocServer.awareness_message(state, clients), origin)

  defp broadcast(state, message, origin) do
    for {pid, _} <- state.assigns.observers, pid != origin, do: send(pid, {:yjs, message, self()})
  end

  defp assign(state, key, value), do: LocalDocServer.State.assign(state, key, value)
  defp assign(state, attrs), do: LocalDocServer.State.assign(state, attrs)
end

defmodule Yex.LocalSharedDoc.Persistence do
  @moduledoc """
  Loads and saves the document of a `Yex.LocalSharedDoc`.

  A module for `Yex.Sync.SharedDoc.PersistenceBehaviour` needs one change to `bind/3`: the
  document is a value, so it returns the loaded document, together with the state that the
  other callbacks get.

  ## Example

  Keeping the whole document in a file:

      defmodule FilePersistence do
        @behaviour Yex.LocalSharedDoc.Persistence
        alias Yex.LocalDoc

        def bind(dir, doc_name, doc) do
          case File.read(Path.join(dir, doc_name)) do
            {:ok, data} ->
              {:ok, doc} = LocalDoc.apply_update(doc, data)
              {doc, dir}

            {:error, :enoent} ->
              {doc, dir}
          end
        end

        def unbind(dir, doc_name, doc) do
          {:ok, data} = LocalDoc.encode_state_as_update(doc)
          File.write!(Path.join(dir, doc_name), data)
          :ok
        end
      end

      LocalSharedDoc.start_link(doc_name: "note", persistence: {FilePersistence, "docs"})
  """

  alias Yex.LocalDoc

  @doc """
  The server starts: returns the loaded document and the state for the other callbacks.

  `init_arg` is the one of `persistence: {module, init_arg}` (nil without it), and `doc` an
  empty document made with `:doc_option`. `update_v1/4` is not called for what is loaded
  here.
  """
  @callback bind(init_arg :: term(), doc_name :: String.t(), doc :: LocalDoc.t()) ::
              {LocalDoc.t(), state :: term()}

  @doc """
  The document changed: `update` holds the change, and `doc` already includes it. Returns
  the new state.
  """
  @callback update_v1(
              state :: term(),
              update :: binary(),
              doc_name :: String.t(),
              doc :: LocalDoc.t()
            ) :: state :: term()

  @doc """
  The server stops, on its own (e.g. with `:auto_exit`) or because a callback failed.

  To also run it when the server is shut down by its supervisor, for example when the
  application stops, start the server with `trap_exit: true`, and make sure the child's
  `:shutdown` timeout (5000ms by default) leaves enough time to save the document. It
  never runs when the process is killed.
  """
  @callback unbind(state :: term(), doc_name :: String.t(), doc :: LocalDoc.t()) :: term()

  @optional_callbacks update_v1: 4, unbind: 3
end
