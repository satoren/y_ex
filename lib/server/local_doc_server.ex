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
  def assign(%__MODULE__{assigns: a} = state, key, value),
    do: %{state | assigns: Map.put(a, key, value)}
end

defmodule Yex.LocalDocServer do
  @moduledoc """
  Experimental: a `Yex.DocServer` whose process holds the document as a `Yex.LocalDoc`
  value in its own state, instead of a `Yex.Doc` (a document process of its own).

  A message is handled without calling another process: a client's update is applied to
  the value, and the update the transaction made goes straight to `handle_update_v1/3`.
  The awareness is a value in the state too.

  It speaks the same y-protocols messages as `Yex.DocServer` and returns the same replies
  from `process_message_v1/3`. The callbacks differ: they get no `Yex.Doc` or
  `Yex.Awareness`, since the document is `state.doc`.

      defmodule MyServer do
        use Yex.LocalDocServer

        def init(_arg, state), do: {:ok, state}

        # update: what the transaction changed (v1); state.doc already includes it
        def handle_update_v1(update, origin, state), do: {:noreply, state}

        def handle_awareness_update(%{added: _, updated: _, removed: _}, origin, state),
          do: {:noreply, state}
      end

  Changes made by the module itself go through `update_doc/3`, which runs the update
  callback the same way.
  """

  alias Yex.LocalDoc
  alias Yex.LocalDocServer.State
  alias Yex.Pure.{Awareness, Decode, Lib0}

  @type summary :: %{added: [integer()], updated: [integer()], removed: [integer()]}

  @callback init(arg :: term, state :: State.t()) :: {:ok, State.t()} | {:stop, term()}
  @callback handle_update_v1(update :: binary(), origin :: term(), state :: State.t()) ::
              {:noreply, State.t()}
  @callback handle_awareness_update(summary(), origin :: term(), state :: State.t()) ::
              {:noreply, State.t()}
  @callback handle_awareness_change(summary(), origin :: term(), state :: State.t()) ::
              {:noreply, State.t()}
  @callback handle_call(msg :: term, from :: GenServer.from(), state :: State.t()) ::
              {:reply, term(), State.t()} | {:noreply, State.t()} | {:stop, term(), State.t()}
  @callback handle_cast(msg :: term, state :: State.t()) ::
              {:noreply, State.t()} | {:stop, term(), State.t()}
  @callback handle_info(msg :: term, state :: State.t()) ::
              {:noreply, State.t()} | {:stop, term(), State.t()}

  @optional_callbacks handle_update_v1: 3,
                      handle_awareness_update: 3,
                      handle_awareness_change: 3,
                      handle_call: 3,
                      handle_cast: 2,
                      handle_info: 2

  defmacro __using__(_opts) do
    quote do
      @behaviour Yex.LocalDocServer

      def child_spec(arg) do
        %{id: __MODULE__, start: {__MODULE__, :start_link, [arg]}}
      end

      def start_link(arg, opts \\ []),
        do: GenServer.start_link(Yex.LocalDocServer, {__MODULE__, arg}, opts)

      def start(arg, opts \\ []),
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
  def process_message_v1(server, <<3>>, _origin), do: GenServer.call(server, :query_awareness)

  def process_message_v1(server, <<0, 0, payload::binary>>, _origin),
    do: GenServer.call(server, {:sync_step1, payload})

  def process_message_v1(server, <<0, tag, payload::binary>>, origin) when tag in [1, 2],
    do: GenServer.cast(server, {:sync_update, payload, origin})

  def process_message_v1(server, message, origin) do
    case Yex.Sync.message_decode(message) do
      {:ok, {:awareness, update}} -> GenServer.cast(server, {:awareness, update, origin})
      {:ok, _} -> {:error, :unknown_message}
      error -> error
    end
  end

  @doc """
  Changes the document with `fun` (a LocalDoc in, a LocalDoc out) in one transaction with
  `origin`, and runs `handle_update_v1/3` with what it changed.
  """
  @spec update_doc(State.t(), (LocalDoc.t() -> LocalDoc.t()), term()) :: State.t()
  def update_doc(%State{} = state, fun, origin \\ nil) do
    {doc, update} = LocalDoc.transaction_with_update(state.doc, origin, fun)
    after_update(%{state | doc: doc}, update, origin)
  end

  # ------------------------------------------------------------------ GenServer

  use GenServer
  require Logger

  @impl true
  def init({module, arg}) do
    {doc_opts, assigns} =
      case arg do
        opts when is_list(opts) ->
          {Keyword.get(opts, :doc_option, []), Map.new(Keyword.get(opts, :assigns, []))}

        _ ->
          {[], %{}}
      end

    doc = LocalDoc.new(doc_opts)

    awareness =
      if function_exported?(module, :handle_awareness_update, 3) or
           function_exported?(module, :handle_awareness_change, 3),
         do: %{
           client_id: LocalDoc.client_id(doc),
           doc: nil,
           states: %{},
           subs: %{},
           next: 1,
           owners: %{}
         }

    module.init(arg, %State{doc: doc, awareness: awareness, assigns: assigns, module: module})
  end

  @impl true
  def handle_call({:sync_step1, payload}, _from, state) do
    reply =
      with {:ok, sv} <- Decode.guard(fn -> {:ok, elem(Lib0.read_var_buf(payload), 0)} end),
           {:ok, diff} <- LocalDoc.encode_state_as_update(state.doc, sv),
           {:ok, local_sv} <- LocalDoc.encode_state_vector(state.doc) do
        aw = if state.awareness, do: Awareness.encode_update(state.awareness, nil)
        Yex.Nif.sync_step1_replies_encode_v1(diff, local_sv, aw)
      end

    {:reply, reply, state}
  end

  def handle_call(:query_awareness, _from, %{awareness: nil} = state),
    do: {:reply, {:ok, []}, state}

  def handle_call(:query_awareness, _from, %{awareness: aw} = state) do
    update = Awareness.encode_update(aw, nil)
    {:reply, Yex.Nif.sync_messages_encode_v1([{:awareness, update}]), state}
  end

  def handle_call(msg, from, %{module: m} = state), do: m.handle_call(msg, from, state)

  @impl true
  def handle_cast({:sync_update, payload, origin}, state) do
    case Decode.guard(fn -> {:ok, elem(Lib0.read_var_buf(payload), 0)} end) do
      {:ok, update} -> {:noreply, apply_client_update(state, update, origin)}
      {:error, reason} -> {:noreply, log_failure(state, reason, origin)}
    end
  end

  def handle_cast({:awareness, _update, _origin}, %{awareness: nil} = state),
    do: {:noreply, state}

  def handle_cast({:awareness, update, origin}, %{awareness: aw, module: m} = state) do
    case Decode.guard(fn -> {:ok, Awareness.decode_update(update)} end) do
      {:ok, entries} ->
        {aw, change, summary} = Awareness.apply_entries(aw, entries)
        state = %{state | awareness: aw}
        state = run_callback(state, m, :handle_awareness_change, change, origin)
        {:noreply, run_callback(state, m, :handle_awareness_update, summary, origin)}

      {:error, reason} ->
        {:noreply, log_failure(state, reason, origin)}
    end
  end

  def handle_cast(msg, %{module: m} = state), do: m.handle_cast(msg, state)

  @impl true
  def handle_info(msg, %{module: m} = state) do
    if function_exported?(m, :handle_info, 2),
      do: m.handle_info(msg, state),
      else: {:noreply, state}
  end

  # ------------------------------------------------------------------ helpers

  defp apply_client_update(state, update, origin) do
    {doc, applied} =
      LocalDoc.transaction_with_update(state.doc, origin, fn doc ->
        case LocalDoc.apply_update(doc, update) do
          {:ok, doc} ->
            doc

          {:error, reason} ->
            Process.put(__MODULE__, reason)
            doc
        end
      end)

    state =
      case Process.delete(__MODULE__) do
        nil -> state
        reason -> log_failure(state, reason, origin)
      end

    after_update(%{state | doc: doc}, applied, origin)
  end

  defp after_update(state, nil, _origin), do: state

  defp after_update(%{module: m} = state, update, origin),
    do: run_callback(state, m, :handle_update_v1, update, origin)

  defp run_callback(state, _m, _fun, nil, _origin), do: state

  defp run_callback(state, m, fun, arg, origin) do
    if function_exported?(m, fun, 3) do
      {:noreply, state} = apply(m, fun, [arg, origin, state])
      state
    else
      state
    end
  end

  defp log_failure(state, reason, origin) do
    Logger.warning(
      "Failed to apply update: #{inspect(reason)} " <>
        "(module: #{inspect(state.module)}, origin: #{inspect(origin)})"
    )

    state
  end
end
