defmodule Yex.DocServer.Worker do
  @moduledoc false
  use GenServer, restart: :temporary
  require Logger

  alias Yex.DocServer.State

  alias Yex.{Doc, Awareness}
  import Yex.Doc, only: [cur_txn: 1]

  # MSG_QUERY_AWARENESS (<<3>>) — bypass message_decode NIF
  @query_awareness_call :__yex_query_awareness
  @sync_step1_raw_call :__yex_sync_step1_raw
  @sync_update_raw_cast :__yex_sync_update_raw

  # Process dictionary key of the worker's `Yex.EventBuffer`, if its module handles events.
  @buffer {__MODULE__, :event_buffer}
  # Process dictionary key of the events a failing handler left undispatched, for
  # terminate/2 to handle before those still in the buffer.
  @undispatched {__MODULE__, :undispatched}
  @init_events {__MODULE__, :init_events}
  @awareness_flush {__MODULE__, :awareness_flush}
  @awareness_throttle {__MODULE__, :awareness_throttle}
  @awareness_pending {__MODULE__, :awareness_pending}
  @monitor_awareness_origins {__MODULE__, :monitor_awareness_origins}
  @awareness_origin_clients {__MODULE__, :awareness_origin_clients}
  @awareness_origin_monitors {__MODULE__, :awareness_origin_monitors}

  # A timeout or :hibernate an event handler may return with its state.
  defguardp is_valid_extra(extra)
            when extra == :hibernate or extra == :infinity or
                   (is_integer(extra) and extra >= 0)

  @query_awareness_message <<3>>
  def process_message_v1(server, @query_awareness_message, _origin) do
    GenServer.call(server, @query_awareness_call)
  end

  # MSG_SYNC (0) + MSG_SYNC_STEP_1 (0) — bypass message_decode NIF, pass sv_payload directly
  def process_message_v1(server, <<0, 0, sv_payload::binary>>, _origin) do
    GenServer.call(server, {@sync_step1_raw_call, sv_payload})
  end

  # MSG_SYNC (0) + MSG_SYNC_UPDATE (2) — bypass decode NIF and pass raw payload directly
  def process_message_v1(server, <<0, 2, update_payload::binary>>, origin) do
    GenServer.cast(server, {@sync_update_raw_cast, update_payload, origin})
  end

  def process_message_v1(server, message, origin) do
    case Yex.Nif.sync_message_decode_v1(message) do
      {:ok, message} ->
        message_v1(server, message, origin)

      error ->
        error
    end
  end

  defp message_v1(server, {:sync, {:sync_step2, encoded_diff}}, origin) do
    GenServer.cast(server, {__MODULE__, :document_update, encoded_diff, origin})
  end

  defp message_v1(server, {:awareness, awareness}, origin) do
    GenServer.cast(server, {__MODULE__, :awareness_update, awareness, origin})
  end

  defp message_v1(_server, _message, _origin) do
    {:error, :unknown_message}
  end

  ## Callbacks
  #
  # The events a callback causes (document updates, awareness changes) go to the worker's
  # event buffer rather than its mailbox, and their handlers run when the callback returns,
  # before the worker takes its next message: a client's update is persisted and broadcast
  # before a DOWN or a shutdown queued behind it is handled, wherever the change came from
  # (a client message, `update_doc`, another process through `{Yex.Doc, :run, fun}`, the
  # module's own callbacks). A call's reply is sent before them, so that a handler can call
  # the caller and the caller's timeout does not include them.

  @impl true
  def init(arg) do
    module = Keyword.fetch!(arg, :module)
    option = Keyword.get(arg, :doc_option, nil)
    assigns = Keyword.get(arg, :assigns, %{})
    doc = if option, do: Doc.with_options(option), else: Doc.new()

    awareness = monitor_events(doc, module)
    init_awareness_tracking(arg)

    # The events of changes made in the module's init are handled right after it, before
    # any message, but in handle_continue/2: a handler stopping the worker there still runs
    # terminate/2, which GenServer skips after a failed init.
    case module.init(arg, %State{assigns: assigns, doc: doc, awareness: awareness, module: module}) do
      {:ok, state} -> {:ok, state, {:continue, {@init_events, nil}}}
      {:ok, state, extra} -> {:ok, state, {:continue, {@init_events, extra}}}
      other -> other
    end
  end

  # Subscribes the worker's event buffer to the events its module handles, and returns the
  # awareness if it handles awareness events.
  defp monitor_events(doc, module) do
    handles_update = function_exported?(module, :handle_update_v1, 4)
    handles_change = function_exported?(module, :handle_awareness_change, 4)
    handles_awareness_update = function_exported?(module, :handle_awareness_update, 4)

    if handles_update or handles_change or handles_awareness_update do
      Process.put(@buffer, Yex.EventBuffer.new())
    end

    monitor = [buffer: Process.get(@buffer), metadata: __MODULE__]

    if handles_update do
      {:ok, _ref} = Doc.monitor_update_v1(doc, monitor)
    end

    if handles_change or handles_awareness_update do
      {:ok, awareness} = Awareness.new(doc)
      if handles_change, do: Awareness.monitor_change(awareness, monitor)
      if handles_awareness_update, do: Awareness.monitor_update(awareness, monitor)
      awareness
    end
  end

  @impl true
  def handle_continue({@init_events, extra}, state), do: settle(state, extra)

  # The worker's own read-only requests change nothing, so they have no events to handle.
  @impl true
  def handle_call({@sync_step1_raw_call, _} = request, from, state),
    do: call(request, from, state)

  def handle_call(@query_awareness_call, from, state),
    do: call(@query_awareness_call, from, state)

  def handle_call(request, from, state) do
    case call(request, from, state) do
      {:reply, reply, state} ->
        GenServer.reply(from, reply)
        settle({:noreply, state})

      {:reply, reply, state, extra} ->
        GenServer.reply(from, reply)
        settle({:noreply, state, extra})

      {:stop, reason, reply, state} ->
        GenServer.reply(from, reply)
        settle({:stop, reason, state})

      result ->
        settle(result)
    end
  end

  @impl true
  def handle_cast(request, state), do: request |> cast(state) |> settle()

  # An event of a change made in another process, through a subdocument reference held by
  # another document's worker: the worker's buffer tells it so that it handles it. A buffer
  # of the module's own sends the module the same message.
  @impl true
  def handle_info({:yex_event_buffer, buffer} = msg, %{module: module} = state) do
    if buffer == Process.get(@buffer),
      do: settle({:noreply, state}),
      else: msg |> module.handle_info(state) |> settle()
  end

  def handle_info(@awareness_flush, state) do
    flush_pending_awareness(state) |> settle()
  end

  def handle_info({:DOWN, ref, :process, pid, _reason} = msg, %{module: module} = state) do
    if consume_awareness_monitor(pid, ref) do
      remove_tracked_awareness(state, pid)
      settle({:noreply, state})
    else
      msg |> module.handle_info(state) |> settle()
    end
  end

  def handle_info(msg, %{module: module} = state),
    do: msg |> module.handle_info(state) |> settle()

  @impl true
  def terminate(reason, %{module: module} = state) do
    # Events of the change that ended the worker, a failed callback's included: the change
    # stays in the document, so it is still persisted and broadcast.
    state = handle_events_stopping(state)

    if function_exported?(module, :terminate, 2) do
      module.terminate(reason, state)
    else
      :ok
    end
  end

  defp call({@sync_step1_raw_call, sv_payload}, _from, %{doc: doc, awareness: awareness} = state) do
    reply =
      case Yex.Nif.encode_sync_step1_response_v1(
             doc,
             nil,
             sv_payload,
             awareness,
             Yex.Nif.dirty_encode_items()
           ) do
        :dirty -> Yex.Nif.encode_sync_step1_response_v1_dirty(doc, nil, sv_payload, awareness)
        result -> result
      end

    {:reply, reply, state}
  end

  defp call(@query_awareness_call, _from, %{awareness: nil} = state) do
    {:reply, {:ok, []}, state}
  end

  defp call(@query_awareness_call, _from, %{awareness: awareness} = state) do
    {:reply, Yex.Nif.encode_awareness_reply_v1(awareness), state}
  end

  defp call({Yex.Doc, :run, fun}, _from, state) do
    {:reply, fun.(), state}
  end

  defp call(request, from, %{module: module} = state) do
    module.handle_call(request, from, state)
  end

  defp cast({@sync_update_raw_cast, update_payload, origin}, %{doc: doc} = state) do
    Doc.transaction(doc, origin, fn ->
      result =
        if byte_size(update_payload) > Yex.Nif.dirty_cutoff(),
          do: Yex.Nif.apply_sync_update_payload_v1_dirty(doc, cur_txn(doc), update_payload),
          else: Yex.Nif.apply_sync_update_payload_v1(doc, cur_txn(doc), update_payload)

      case result do
        :ok ->
          :ok

        {:error, reason} ->
          log_update_failure(reason, origin, state)
          :ok
      end
    end)

    {:noreply, state}
  end

  defp cast({__MODULE__, :document_update, update, origin}, %{doc: doc} = state) do
    Doc.transaction(doc, origin, fn ->
      case Yex.apply_update(doc, update) do
        :ok ->
          :ok

        {:error, reason} ->
          log_update_failure(reason, origin, state)
          :ok
      end
    end)

    {:noreply, state}
  end

  defp cast({__MODULE__, :awareness_update, _message, _origin}, %{awareness: nil} = state) do
    {:noreply, state}
  end

  defp cast({__MODULE__, :awareness_update, message, origin}, %{awareness: awareness} = state) do
    Awareness.apply_update(awareness, message, origin)
    {:noreply, state}
  end

  defp cast(request, %{module: module} = state) do
    module.handle_cast(request, state)
  end

  defp log_update_failure(reason, origin, %{module: module, assigns: assigns}) do
    doc_name = Map.get(assigns, :doc_name)

    Logger.warning(
      "Failed to apply document update: #{inspect(reason)} " <>
        "(module: #{inspect(module)}, doc_name: #{inspect(doc_name)}, " <>
        "origin: #{inspect(origin)})"
    )
  end

  # Runs the handlers of the events in the buffer, then returns the callback's result with the
  # state they leave. A handler that stops the worker turns the result into a stop. A
  # handler's timeout or :hibernate applies to the result, the last one given winning.
  defp settle({:noreply, state}), do: settle(state, nil)
  defp settle({:noreply, state, extra}), do: settle(state, extra)

  # The worker stops with the callback's reason and state either way.
  defp settle({:stop, reason, state}), do: {:stop, reason, handle_events_stopping(state)}

  defp settle(result), do: result

  defp settle(state, extra) do
    case handle_events(state, extra) do
      {:ok, state, nil} -> {:noreply, state}
      {:ok, state, extra} -> {:noreply, state, extra}
      {:stop, reason, state} -> {:stop, reason, state}
    end
  end

  # Handles the events in the buffer in the order they happened, until it is empty: a
  # handler may change the document again. A handler that stops the worker drops the
  # events left, those its own changes caused included. One that fails leaves them to
  # terminate/2: the events of the batch after it, then the buffer's.
  defp handle_events(state, extra) do
    case Process.get(@buffer) do
      nil -> {:ok, state, extra}
      buffer -> handle_events(buffer, state, extra)
    end
  end

  # A batch at a time, not all of them as Yex.EventBuffer.take/1 does: the batches after the
  # current one stay in the buffer.
  defp handle_events(buffer, state, extra) do
    case Yex.Nif.event_buffer_take(buffer) do
      [] ->
        {:ok, state, extra}

      events ->
        case dispatch(events, state, extra) do
          {:ok, state, extra} ->
            handle_events(buffer, state, extra)

          stop ->
            Yex.EventBuffer.clear(buffer)
            stop
        end
    end
  end

  defp dispatch([], state, extra), do: {:ok, state, extra}

  defp dispatch([event | rest], state, extra) do
    case handle_event_or_leave(event, rest, state) do
      {:noreply, state} ->
        dispatch(rest, state, extra)

      {:noreply, state, extra} when is_valid_extra(extra) ->
        dispatch(rest, state, extra)

      {:stop, reason, state} ->
        {:stop, reason, state}

      other ->
        Process.put(@undispatched, rest)
        raise bad_return(event, state, other)
    end
  end

  # Handles the event; if its handler fails, leaves the events after it to terminate/2.
  defp handle_event_or_leave(event, rest, state) do
    handle_event(event, state)
  catch
    kind, reason ->
      Process.put(@undispatched, rest)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp bad_return(event, state, result),
    do: "#{inspect(state.module)}: bad return from #{elem(event, 0)} handler: #{inspect(result)}"

  # Handles the events left when the worker is stopping anyway, each handler on its own: one
  # that fails is logged and the next event still handled with the last state a handler
  # returned, so that later changes are still persisted and the module's terminate/2 runs
  # with that state. A handler that stops the worker drops the events left.
  defp handle_events_stopping(state) do
    case Process.get(@buffer) do
      nil -> state
      buffer -> dispatch_stopping(buffer, Process.delete(@undispatched) || [], state)
    end
  end

  defp handle_events_stopping(buffer, state) do
    case Yex.Nif.event_buffer_take(buffer) do
      [] -> state
      events -> dispatch_stopping(buffer, events, state)
    end
  end

  defp dispatch_stopping(buffer, events, state) do
    case dispatch_stopping(events, state) do
      {:ok, state} ->
        handle_events_stopping(buffer, state)

      {:stop, state} ->
        Yex.EventBuffer.clear(buffer)
        state
    end
  end

  defp dispatch_stopping([], state), do: {:ok, state}

  defp dispatch_stopping([event | rest], state) do
    result =
      try do
        handle_event(event, state)
      catch
        kind, error ->
          Logger.error(
            "#{inspect(state.module)}: #{elem(event, 0)} handler failed while stopping: " <>
              Exception.format(kind, error, __STACKTRACE__)
          )

          :failed
      end

    case result do
      {:noreply, state} ->
        dispatch_stopping(rest, state)

      {:noreply, state, _extra} ->
        dispatch_stopping(rest, state)

      {:stop, _reason, state} ->
        {:stop, state}

      :failed ->
        dispatch_stopping(rest, state)

      other ->
        Logger.error(bad_return(event, state, other))
        dispatch_stopping(rest, state)
    end
  end

  defp handle_event({:update_v1, update, origin, __MODULE__}, %{module: module, doc: doc} = state) do
    module.handle_update_v1(doc, update, origin, state)
  end

  defp handle_event({:awareness_change, change, origin, __MODULE__}, %{module: module} = state) do
    track_awareness_origin(origin, change)
    module.handle_awareness_change(state.awareness, change, origin, state)
  end

  defp handle_event({:awareness_update, change, origin, __MODULE__}, state) do
    track_awareness_origin(origin, change)
    dispatch_awareness_update(change, origin, state)
  end

  ## Awareness origin tracking & throttling

  @doc false
  def remove_awareness_by_origin(%{awareness: nil}, _origin), do: :ok

  def remove_awareness_by_origin(state, origin) do
    demonitor_awareness_origin(origin)
    remove_tracked_awareness(state, origin)
  end

  defp init_awareness_tracking(arg) do
    Process.put(@awareness_throttle, Keyword.get(arg, :awareness_throttle, 0))
    Process.put(@awareness_pending, nil)
    Process.put(@monitor_awareness_origins, Keyword.get(arg, :monitor_awareness_origins, false))
    Process.put(@awareness_origin_clients, %{})
    Process.put(@awareness_origin_monitors, %{})
  end

  defp dispatch_awareness_update(change, origin, %{module: module} = state) do
    case {Process.get(@awareness_throttle, 0), Process.get(@awareness_pending)} do
      {0, _} ->
        module.handle_awareness_update(state.awareness, change, origin, state)

      {_throttle, {added, updated, removed, pending_origin}} ->
        {added, updated, removed} = merge_awareness_event(added, updated, removed, change)

        next_origin =
          case pending_origin do
            :empty -> {:single, origin}
            {:single, ^origin} -> {:single, origin}
            _ -> :mixed
          end

        Process.put(@awareness_pending, {added, updated, removed, next_origin})
        {:noreply, state}

      {throttle, nil} ->
        Process.send_after(self(), @awareness_flush, throttle)
        empty = {MapSet.new(), MapSet.new(), MapSet.new(), :empty}
        Process.put(@awareness_pending, empty)
        module.handle_awareness_update(state.awareness, change, origin, state)
    end
  end

  defp flush_pending_awareness(state) do
    pending = Process.get(@awareness_pending)
    Process.put(@awareness_pending, nil)
    dispatch_pending_awareness(pending, state)
  end

  defp dispatch_pending_awareness(nil, state), do: {:noreply, state}

  defp dispatch_pending_awareness({added, updated, removed, origin}, %{module: module} = state) do
    if MapSet.size(added) > 0 or MapSet.size(updated) > 0 or MapSet.size(removed) > 0 do
      event = %{
        added: MapSet.to_list(added),
        updated: MapSet.to_list(updated),
        removed: MapSet.to_list(removed)
      }

      resolved_origin =
        case origin do
          {:single, single_origin} -> single_origin
          _ -> nil
        end

      module.handle_awareness_update(state.awareness, event, resolved_origin, state)
    else
      {:noreply, state}
    end
  end

  defp merge_awareness_event(added, updated, removed, %{added: a, updated: u, removed: r}) do
    {added, updated, removed} =
      Enum.reduce(a, {added, updated, removed}, fn id, {ad, up, rm} ->
        {MapSet.put(ad, id), MapSet.delete(up, id), MapSet.delete(rm, id)}
      end)

    {added, updated, removed} =
      Enum.reduce(u, {added, updated, removed}, fn id, {ad, up, rm} ->
        up = if MapSet.member?(ad, id), do: up, else: MapSet.put(up, id)
        {ad, up, MapSet.delete(rm, id)}
      end)

    Enum.reduce(r, {added, updated, removed}, fn id, {ad, up, rm} ->
      {MapSet.delete(ad, id), MapSet.delete(up, id), MapSet.put(rm, id)}
    end)
  end

  defp track_awareness_origin(origin, %{added: added, updated: updated, removed: removed}) do
    origin_clients =
      Process.get(@awareness_origin_clients, %{})
      |> prune_removed_clients(removed)
      |> add_origin_clients(origin, added ++ updated)

    Process.put(@awareness_origin_clients, origin_clients)
    sync_awareness_monitors(origin_clients)
  end

  defp prune_removed_clients(origin_clients, []), do: origin_clients

  defp prune_removed_clients(origin_clients, removed) do
    removed_set = MapSet.new(removed)

    Enum.reduce(origin_clients, %{}, fn {origin, clients}, acc ->
      case Enum.reject(clients, &MapSet.member?(removed_set, &1)) do
        [] -> acc
        remaining -> Map.put(acc, origin, remaining)
      end
    end)
  end

  defp add_origin_clients(origin_clients, nil, _added), do: origin_clients
  defp add_origin_clients(origin_clients, _origin, []), do: origin_clients

  defp add_origin_clients(origin_clients, origin, added) do
    Map.update(origin_clients, origin, Enum.uniq(added), fn prev ->
      Enum.uniq(added ++ prev)
    end)
  end

  defp sync_awareness_monitors(origin_clients) do
    if Process.get(@monitor_awareness_origins, false) do
      Process.get(@awareness_origin_monitors, %{})
      |> drop_stale_monitors(origin_clients)
      |> ensure_origin_monitors(origin_clients)
      |> then(&Process.put(@awareness_origin_monitors, &1))
    end
  end

  defp drop_stale_monitors(monitors, origin_clients) do
    Enum.reduce(monitors, %{}, fn {pid, ref}, acc ->
      if Map.has_key?(origin_clients, pid) do
        Map.put(acc, pid, ref)
      else
        Process.demonitor(ref, [:flush])
        acc
      end
    end)
  end

  defp ensure_origin_monitors(monitors, origin_clients) do
    Enum.reduce(origin_clients, monitors, fn
      {pid, _clients}, acc when is_pid(pid) ->
        Map.put_new_lazy(acc, pid, fn -> Process.monitor(pid) end)

      _other, acc ->
        acc
    end)
  end

  defp consume_awareness_monitor(pid, ref) do
    monitors = Process.get(@awareness_origin_monitors, %{})

    case Map.get(monitors, pid) do
      ^ref ->
        Process.put(@awareness_origin_monitors, Map.delete(monitors, pid))
        true

      _ ->
        false
    end
  end

  defp demonitor_awareness_origin(origin) do
    monitors = Process.get(@awareness_origin_monitors, %{})

    case Map.pop(monitors, origin) do
      {nil, _} ->
        :ok

      {ref, remaining} ->
        Process.demonitor(ref, [:flush])
        Process.put(@awareness_origin_monitors, remaining)
        :ok
    end
  end

  defp remove_tracked_awareness(%{awareness: nil}, _origin), do: :ok

  defp remove_tracked_awareness(%{awareness: awareness}, origin) do
    origin_clients = Process.get(@awareness_origin_clients, %{})

    case Map.pop(origin_clients, origin) do
      {nil, _} ->
        :ok

      {clients, remaining} ->
        Process.put(@awareness_origin_clients, remaining)
        Awareness.remove_states(awareness, clients)
        :ok
    end
  end
end
