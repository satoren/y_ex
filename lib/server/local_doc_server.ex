defmodule Yex.LocalDocServer.State do
  @moduledoc "The state of a `Yex.LocalDocServer`: the document is the `Yex.LocalDoc` in `doc`."
  defstruct doc: nil, awareness: nil, assigns: %{}, module: nil

  @type t :: %__MODULE__{
          doc: Yex.LocalDoc.t(),
          awareness: map() | nil,
          assigns: map(),
          module: module()
        }

  @doc "Assigns `key` to `value` in `assigns`."
  @spec assign(t(), term(), term()) :: t()
  def assign(%__MODULE__{assigns: a} = state, key, value),
    do: %{state | assigns: Map.put(a, key, value)}

  @doc "Assigns each pair of `attrs` (a map or keyword list) in `assigns`."
  @spec assign(t(), map() | keyword()) :: t()
  def assign(%__MODULE__{assigns: a} = state, attrs),
    do: %{state | assigns: Enum.into(attrs, a)}
end

defmodule Yex.LocalDocServer do
  @moduledoc """
  A sync server like `Yex.DocServer`, whose process holds the document as a `Yex.LocalDoc`
  value in its own state instead of a `Yex.Doc` (a document process of its own).

  A message is handled without calling another process: a client's update is applied to
  the value, and the update the transaction made goes straight to `handle_update_v1/3`.
  The awareness is a value in the state too. That makes a keystroke's update message about
  twice as fast as with `Yex.DocServer`, and an awareness message about five times.

  It speaks the same y-protocols messages as `Yex.DocServer` and `process_message_v1/3`
  returns the same replies. The callbacks differ: they get no `Yex.Doc` or
  `Yex.Awareness`, since the document is `state.doc`.

      defmodule MyServer do
        use Yex.LocalDocServer

        def init(_arg, state), do: {:ok, state}

        # update: what the transaction changed (v1); state.doc already includes it
        def handle_update_v1(update, origin, state), do: {:noreply, state}

        def handle_awareness_update(%{added: _, updated: _, removed: _}, origin, state),
          do: {:noreply, state}
      end

  Since the document is a value, the one before a change is still at hand:
  `handle_doc_change/3` gets it, to compare with `state.doc` through `Yex.LocalDoc.changes/3`
  or `Yex.LocalDoc.diff/2`, and `accept_update/4` sees both before a client's update is
  taken, and may refuse it:

      # notify when the title changed
      def handle_doc_change(old, _origin, state) do
        if LocalDoc.changes(old, state.doc, LocalDoc.text("title")), do: notify(state)
        {:noreply, state}
      end

      # only an admin may touch the settings
      def accept_update(old, new, origin, state) do
        if origin != :admin and LocalDoc.changes_deep(old, new, LocalDoc.map("settings")),
          do: {:reject, :read_only, state},
          else: {:accept, state}
      end

  A refused update leaves the document as it was and is not broadcast, but the client
  that sent it still has it, and its later updates that build on it wait on the server
  for what it lacks: close or resync that client.

  The module changes the document with `update_doc/3`, and drops the awareness states of a
  client that left with `remove_awareness_states/3`: both run the callbacks as a client's
  message would. A callback returning `{:stop, reason, state}` stops the server once the
  current message is handled; the callbacks after it for that message are skipped.

  Options of `start_link/2` and `start/2`: `:doc_option`, a `Yex.Doc.Options` or a keyword
  list for `Yex.LocalDoc.new/1`, and `:assigns`.
  """

  alias Yex.{LocalDoc, Sync}
  alias Yex.LocalDocServer.State
  alias Yex.Pure.{Awareness, Decode, Lib0}

  require Logger

  @type summary :: %{added: [integer()], updated: [integer()], removed: [integer()]}
  @type option :: {:doc_option, Yex.Doc.Options.t() | keyword()} | {:assigns, map()}
  @type callback_result ::
          {:noreply, State.t()}
          | {:noreply, State.t(), timeout() | :hibernate}
          | {:stop, reason :: term(), State.t()}

  @doc "Sets up the state, as `c:Yex.DocServer.init/2`."
  @callback init(arg :: term, state :: State.t()) ::
              {:ok, State.t()} | {:ok, State.t(), timeout() | :hibernate} | {:stop, term()}

  @doc "A transaction changed the document: `update` holds what it changed (v1)."
  @callback handle_update_v1(update :: binary(), origin :: term(), state :: State.t()) ::
              callback_result()

  @doc """
  A transaction changed the document: `old` is the document before it, `state.doc` after.
  Runs after `handle_update_v1/3` for the same transaction.
  """
  @callback handle_doc_change(old :: LocalDoc.t(), origin :: term(), state :: State.t()) ::
              callback_result()

  @doc """
  A client's update would turn the document `old` (still `state.doc`) into `new`: take it
  or leave it. Not asked for the module's own `update_doc/3`. A refused update changes
  nothing and runs no other callback.
  """
  @callback accept_update(
              old :: LocalDoc.t(),
              new :: LocalDoc.t(),
              origin :: term(),
              state :: State.t()
            ) :: {:accept, State.t()} | {:reject, reason :: term(), State.t()}

  @doc "The awareness changed: states were added, changed or removed."
  @callback handle_awareness_change(summary(), origin :: term(), state :: State.t()) ::
              callback_result()

  @doc "An awareness update arrived: `updated` also lists states renewed unchanged."
  @callback handle_awareness_update(summary(), origin :: term(), state :: State.t()) ::
              callback_result()

  @doc "See `c:GenServer.handle_call/3`."
  @callback handle_call(msg :: term, from :: GenServer.from(), state :: State.t()) ::
              {:reply, term(), State.t()}
              | {:reply, term(), State.t(), timeout() | :hibernate}
              | {:stop, term(), term(), State.t()}
              | callback_result()

  @doc "See `c:GenServer.handle_cast/2`."
  @callback handle_cast(msg :: term, state :: State.t()) :: callback_result()

  @doc "See `c:GenServer.handle_info/2`."
  @callback handle_info(msg :: term, state :: State.t()) :: callback_result()

  @doc "See `c:GenServer.terminate/2`."
  @callback terminate(reason :: term(), state :: State.t()) :: term()

  @optional_callbacks init: 2,
                      handle_update_v1: 3,
                      handle_doc_change: 3,
                      accept_update: 4,
                      handle_awareness_update: 3,
                      handle_awareness_change: 3,
                      handle_call: 3,
                      handle_cast: 2,
                      handle_info: 2,
                      terminate: 2

  defmacro __using__(_opts) do
    quote do
      @behaviour Yex.LocalDocServer

      def child_spec(arg) do
        %{id: __MODULE__, start: {__MODULE__, :start_link, [arg]}}
      end

      def start_link(arg \\ [], opts \\ []),
        do: GenServer.start_link(Yex.LocalDocServer, {__MODULE__, arg}, opts)

      def start(arg \\ [], opts \\ []),
        do: GenServer.start(Yex.LocalDocServer, {__MODULE__, arg}, opts)

      def process_message_v1(server, message, origin \\ nil),
        do: Yex.LocalDocServer.process_message_v1(server, message, origin)

      defoverridable child_spec: 1
    end
  end

  # ------------------------------------------------------------------ client side

  @doc """
  Handles a y-protocols message from a client, as `c:Yex.DocServer.process_message_v1/3`:
  `{:ok, replies}` for sync step 1 and an awareness query, `:ok` for the rest (they are
  handled asynchronously), `{:error, reason}` for a message it cannot read.
  """
  @spec process_message_v1(GenServer.server(), binary(), term()) ::
          :ok | {:ok, [binary()]} | {:error, term()}
  def process_message_v1(server, message, origin \\ nil)

  def process_message_v1(server, <<3>>, _origin), do: GenServer.call(server, {__MODULE__, :aw})

  def process_message_v1(server, <<0, 0, payload::binary>>, _origin),
    do: GenServer.call(server, {__MODULE__, :step1, payload})

  def process_message_v1(server, <<0, tag, payload::binary>>, origin) when tag in [1, 2],
    do: GenServer.cast(server, {__MODULE__, :update, payload, origin})

  def process_message_v1(server, message, origin) do
    case Sync.message_decode(message) do
      {:ok, {:awareness, update}} -> GenServer.cast(server, {__MODULE__, :aw, update, origin})
      {:ok, _} -> {:error, :unknown_message}
      error -> error
    end
  end

  # ------------------------------------------------------------------ module side

  @doc """
  Changes the document with `fun` (a LocalDoc in, a LocalDoc out) in one transaction with
  `origin`, and runs `handle_update_v1/3` with what it changed. For the module's callbacks.
  """
  @spec update_doc(State.t(), (LocalDoc.t() -> LocalDoc.t()), term()) :: State.t()
  def update_doc(%State{} = state, fun, origin \\ nil) do
    {doc, update} = LocalDoc.transaction_with_update(state.doc, origin, fun)
    changed(state, doc, update, origin)
  end

  defp changed(state, _doc, nil, _origin), do: state

  defp changed(%{doc: old} = state, doc, update, origin) do
    %{state | doc: doc}
    |> run_callback(:handle_update_v1, update, origin)
    |> run_callback(:handle_doc_change, old, origin)
  end

  @doc "The awareness states by client id, as `Yex.Awareness.get_states/1`."
  @spec awareness_states(State.t()) :: %{integer() => term()}
  def awareness_states(%State{awareness: nil}), do: %{}
  def awareness_states(%State{awareness: aw}), do: Awareness.states(aw)

  @doc """
  Removes the awareness states of `clients`, e.g. of a connection that closed, and runs
  the awareness callbacks with the change.
  """
  @spec remove_awareness_states(State.t(), [integer()], term()) :: State.t()
  def remove_awareness_states(state, clients, origin \\ nil)
  def remove_awareness_states(%State{awareness: nil} = state, _clients, _origin), do: state

  def remove_awareness_states(%State{awareness: aw} = state, clients, origin) do
    {aw, removed} =
      Enum.reduce(clients, {aw, []}, fn id, {aw, removed} ->
        case aw.states do
          %{^id => {clock, ts, data}} when data != nil ->
            {%{aw | states: Map.put(aw.states, id, {clock + 1, ts, nil})}, [id | removed]}

          _ ->
            {aw, removed}
        end
      end)

    case Enum.reverse(removed) do
      [] ->
        %{state | awareness: aw}

      removed ->
        summary = %{added: [], updated: [], removed: removed}

        %{state | awareness: aw}
        |> run_callback(:handle_awareness_change, summary, origin)
        |> run_callback(:handle_awareness_update, summary, origin)
    end
  end

  @doc """
  An awareness message with the states of `clients` (all by default) to send to clients,
  e.g. after `remove_awareness_states/3`. Nil when the server keeps no awareness.
  """
  @spec awareness_message(State.t(), [integer()] | nil) :: binary() | nil
  def awareness_message(state, clients \\ nil)
  def awareness_message(%State{awareness: nil}, _clients), do: nil

  def awareness_message(%State{awareness: aw}, clients),
    do: Sync.message_encode!({:awareness, Awareness.encode_update(aw, clients)})

  # ------------------------------------------------------------------ GenServer

  use GenServer

  @impl true
  def init({module, arg}) do
    opts = if Keyword.keyword?(arg), do: arg, else: []
    doc = opts |> Keyword.get(:doc_option, []) |> doc_options() |> LocalDoc.new()

    # the awareness is kept when the module handles it
    awareness =
      if function_exported?(module, :handle_awareness_update, 3) or
           function_exported?(module, :handle_awareness_change, 3),
         do: Awareness.new_state(LocalDoc.client_id(doc))

    state = %State{
      doc: doc,
      awareness: awareness,
      assigns: Map.new(Keyword.get(opts, :assigns, %{})),
      module: module
    }

    result =
      if function_exported?(module, :init, 2), do: module.init(arg, state), else: {:ok, state}

    case {result, take_stop()} do
      {{:ok, _state}, {reason, _}} -> {:stop, reason}
      {{:ok, _state, _extra}, {reason, _}} -> {:stop, reason}
      {result, _} -> result
    end
  end

  defp doc_options(%Yex.Doc.Options{} = o) do
    o
    |> Map.take([:client_id, :guid, :collection_id, :offset_kind, :skip_gc, :auto_load])
    |> Enum.reject(fn {_, v} -> v == nil end)
  end

  defp doc_options(opts) when is_list(opts), do: opts

  @impl true
  def handle_call({__MODULE__, :step1, payload}, _from, state) do
    reply =
      with {:ok, sv} <- Decode.guard(fn -> {:ok, elem(Lib0.read_var_buf(payload), 0)} end),
           {:ok, diff} <- LocalDoc.encode_state_as_update(state.doc, sv) do
        local_sv = LocalDoc.encode_state_vector(state.doc)
        aw = if state.awareness, do: Awareness.encode_update(state.awareness, nil)
        Yex.Nif.sync_step1_replies_encode_v1(diff, local_sv, aw)
      end

    {:reply, reply, state}
  end

  def handle_call({__MODULE__, :aw}, _from, %{awareness: nil} = state),
    do: {:reply, {:ok, []}, state}

  def handle_call({__MODULE__, :aw}, _from, state),
    do: {:reply, {:ok, [awareness_message(state)]}, state}

  def handle_call(msg, from, %{module: m} = state) do
    if function_exported?(m, :handle_call, 3),
      do: m.handle_call(msg, from, state) |> settle_call(),
      else: {:stop, {:bad_call, msg}, state}
  end

  @impl true
  def handle_cast({__MODULE__, :update, payload, origin}, state) do
    case Decode.guard(fn -> {:ok, elem(Lib0.read_var_buf(payload), 0)} end) do
      {:ok, update} -> state |> apply_client_update(update, origin) |> noreply()
      {:error, reason} -> state |> log_failure(reason, origin) |> noreply()
    end
  end

  def handle_cast({__MODULE__, :aw, _update, _origin}, %{awareness: nil} = state),
    do: {:noreply, state}

  def handle_cast({__MODULE__, :aw, update, origin}, %{awareness: aw} = state) do
    case Decode.guard(fn -> {:ok, Awareness.decode_update(update)} end) do
      {:ok, entries} ->
        {aw, change, summary} = Awareness.apply_entries(aw, entries)

        %{state | awareness: aw}
        |> run_callback(:handle_awareness_change, change, origin)
        |> run_callback(:handle_awareness_update, summary, origin)
        |> noreply()

      {:error, reason} ->
        state |> log_failure(reason, origin) |> noreply()
    end
  end

  def handle_cast(msg, %{module: m} = state) do
    if function_exported?(m, :handle_cast, 2),
      do: m.handle_cast(msg, state) |> settle(),
      else: {:stop, {:bad_cast, msg}, state}
  end

  @impl true
  def handle_info(msg, %{module: m} = state) do
    if function_exported?(m, :handle_info, 2),
      do: m.handle_info(msg, state) |> settle(),
      else: {:noreply, state}
  end

  @impl true
  def terminate(reason, %{module: m} = state) do
    if function_exported?(m, :terminate, 2), do: m.terminate(reason, state), else: :ok
  end

  # ------------------------------------------------------------------ helpers

  defp apply_client_update(state, update, origin) do
    {doc, applied} =
      LocalDoc.transaction_with_update(state.doc, origin, fn doc ->
        case LocalDoc.apply_update(doc, update) do
          {:ok, doc} ->
            doc

          {:error, reason} ->
            Process.put({__MODULE__, :error}, reason)
            doc
        end
      end)

    state =
      case Process.delete({__MODULE__, :error}) do
        nil -> state
        reason -> log_failure(state, reason, origin)
      end

    accept(state, doc, applied, origin)
  end

  defp accept(state, doc, nil, origin), do: changed(state, doc, nil, origin)

  defp accept(%{module: m} = state, doc, update, origin) do
    if function_exported?(m, :accept_update, 4) do
      case m.accept_update(state.doc, doc, origin, state) do
        {:accept, state} -> changed(state, doc, update, origin)
        {:reject, _reason, state} -> state
        other -> raise "#{inspect(m)}: bad return from accept_update/4: #{inspect(other)}"
      end
    else
      changed(state, doc, update, origin)
    end
  end

  # Runs a callback of the module, when it has it, in the order the events happened: an
  # event raised inside a callback (a callback changing the document with update_doc/3) is
  # queued and handled after the running callback returns, not inside it. Once a callback
  # asks to stop, the events left are dropped and the server stops when the current
  # message is handled (see settle/1).
  defp run_callback(state, _fun, nil, _origin), do: state

  defp run_callback(state, fun, arg, origin) do
    queue = Process.get({__MODULE__, :queue})
    Process.put({__MODULE__, :queue}, :queue.in({fun, arg, origin}, queue || :queue.new()))

    if queue, do: state, else: drain(state)
  end

  defp drain(state) do
    case :queue.out(Process.get({__MODULE__, :queue})) do
      {:empty, _} ->
        Process.delete({__MODULE__, :queue})
        state

      {{:value, {fun, arg, origin}}, rest} ->
        Process.put({__MODULE__, :queue}, rest)

        try do
          state |> call_back(fun, arg, origin) |> drain()
        catch
          kind, reason ->
            Process.delete({__MODULE__, :queue})
            :erlang.raise(kind, reason, __STACKTRACE__)
        end
    end
  end

  defp call_back(%{module: m} = state, fun, arg, origin) do
    cond do
      Process.get({__MODULE__, :stop}) ->
        state

      function_exported?(m, fun, 3) ->
        case apply(m, fun, [arg, origin, state]) do
          {:noreply, state} ->
            state

          {:noreply, state, extra} ->
            Process.put({__MODULE__, :extra}, extra)
            state

          {:stop, reason, state} ->
            Process.put({__MODULE__, :stop}, {reason, state})
            state

          other ->
            raise "#{inspect(m)}: bad return from #{fun}/3: #{inspect(other)}"
        end

      true ->
        state
    end
  end

  defp take_stop do
    Process.delete({__MODULE__, :extra})
    Process.delete({__MODULE__, :stop})
  end

  defp noreply(state), do: settle({:noreply, state})

  # A stop asked by a callback wins; else the last timeout or :hibernate given.
  defp settle(result) do
    extra = Process.delete({__MODULE__, :extra})

    case {Process.delete({__MODULE__, :stop}), result} do
      {{reason, _}, {:noreply, state}} -> {:stop, reason, state}
      {{reason, _}, {:noreply, state, _}} -> {:stop, reason, state}
      {_, {:noreply, state}} when extra != nil -> {:noreply, state, extra}
      {_, result} -> result
    end
  end

  defp settle_call({:reply, reply, state}), do: reply_with(reply, settle({:noreply, state}))

  defp settle_call({:reply, reply, state, extra}),
    do: reply_with(reply, settle({:noreply, state, extra}))

  defp settle_call(other), do: settle(other)

  defp reply_with(reply, {:noreply, state}), do: {:reply, reply, state}
  defp reply_with(reply, {:noreply, state, extra}), do: {:reply, reply, state, extra}
  defp reply_with(reply, {:stop, reason, state}), do: {:stop, reason, reply, state}

  defp log_failure(state, reason, origin) do
    Logger.warning(
      "Failed to apply update: #{inspect(reason)} " <>
        "(module: #{inspect(state.module)}, origin: #{inspect(origin)})"
    )

    state
  end
end
