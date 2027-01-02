defmodule Yex.LocalDocServer.State do
  @moduledoc """
  The state of a `Yex.LocalDocServer`: the document is the `Yex.LocalDoc` in `doc`.

  `waiting` is the server's own: what waits outside of the document until `accept_update/4`
  can be asked about it.

  `max_update_steps` is the start option of that name.
  """
  defstruct doc: nil,
            awareness: nil,
            assigns: %{},
            module: nil,
            waiting: %{},
            max_update_steps: :infinity

  @type t :: %__MODULE__{
          doc: Yex.LocalDoc.t(),
          awareness: Yex.LocalAwareness.t() | nil,
          assigns: map(),
          module: module(),
          waiting: %{(origin :: term()) => term()},
          max_update_steps: pos_integer() | :infinity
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
  ### ⚠️ Experimental

  Like `Yex.LocalDoc`, this module may still change in incompatible ways.

  A sync server like `Yex.DocServer`, whose process holds the document as a `Yex.LocalDoc`
  value in its own state instead of a `Yex.Doc` (a document process of its own).

  A message is handled without calling another process: a client's update is applied to
  the value, and the update the transaction made goes straight to `handle_update_v1/3`.
  The awareness is a value in the state too, a `Yex.LocalAwareness`. That makes a keystroke's update message about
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

  An update can also hold edits and deletions of what the server does not have yet. They wait
  for it. In a server with `accept_update/4` they wait outside of `state.doc`, and are asked
  about with the origin that sent them once they would change the document.

  ## Memory

  Handling messages can leave several times the size of the document on the heap of the
  process. A server that gets no message for 5 seconds hibernates, which frees that. The next
  message then takes a little longer: some milliseconds for a document of a few megabytes.
  `:hibernate_after`, an option of `GenServer.start_link/3`, sets another time, or
  `:infinity` for never:

      MyServer.start_link([], hibernate_after: 60_000)

  ## Updates made to be slow

  An update of a few hundred kilobytes can be made so that it takes seconds to apply. With
  the start option `:max_update_steps`, a client's update that takes more steps than that is
  dropped with a warning in the log, like one that cannot be read. See
  `Yex.LocalDoc.apply_update/4` for what counts as a step; `1_000_000` is a good value. The
  limit is for each update, so limit the size and the number of messages too when anyone can
  send them. It does not hold for what the module applies itself, such as a stored document.

  What waits for something does so outside of `state.doc` then too, by origin, and counts
  for the one who sent it, all of it together: give `process_message_v1/3` an origin for
  each client. When the server stops, `terminate/2` gets it in `state.doc` again, unless the
  module has `accept_update/4`, which was not asked about it.

  So while it waits, it is not in the replies to other clients, nor in a copy of the document
  (`Yex.LocalSharedDoc.get_doc/1`). When it takes too many steps once it can go in, all that
  waited for that client is dropped. A stored document does not say who sent what waits in it:
  that counts and is dropped as one. Clients that still have those edits send them again when
  they sync anew.

  The module changes the document with `update_doc/3`, and drops the awareness states of a
  client that left with `remove_awareness_states/3`: both run the callbacks as a client's
  message would. A callback returning `{:stop, reason, state}` stops the server once the
  current message is handled; the callbacks after it for that message are skipped.

  Options of `start_link/2` and `start/2`: `:doc_option`, a `Yex.Doc.Options` or a keyword
  list for `Yex.LocalDoc.new/1`, `:assigns`, and `:max_update_steps` (see above, no limit by
  default).
  """

  alias Yex.{LocalAwareness, LocalDoc}
  alias Yex.LocalDocServer.State
  alias Yex.Pure.{Heap, Protocol, Update}

  require Logger

  @type summary :: %{added: [integer()], updated: [integer()], removed: [integer()]}
  @type option ::
          {:doc_option, Yex.Doc.Options.t() | keyword()}
          | {:assigns, map()}
          | {:max_update_steps, pos_integer() | :infinity}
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
  Runs after `handle_update_v1/3` for the same transaction. When that changes the document
  again with `update_doc/3`, this runs once, after `handle_update_v1/3` ran for all of the
  changes: `old` is the document before the first of them, and `origin` that of the first.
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

  @doc """
  Defines `start_link/2`, `start/2`, `process_message_v1/3` and `child_spec/1`, which the
  options (`:id`, `:restart`, `:shutdown`) change as those of `use GenServer` do.
  """
  defmacro __using__(opts) do
    quote do
      @behaviour Yex.LocalDocServer

      def child_spec(arg) do
        Supervisor.child_spec(
          %{id: __MODULE__, start: {__MODULE__, :start_link, [arg]}},
          unquote(opts)
        )
      end

      def start_link(arg \\ [], opts \\ []),
        do: Yex.LocalDocServer.__start__(:start_link, {__MODULE__, arg}, opts)

      def start(arg \\ [], opts \\ []),
        do: Yex.LocalDocServer.__start__(:start, {__MODULE__, arg}, opts)

      def process_message_v1(server, message, origin \\ nil),
        do: Yex.LocalDocServer.process_message_v1(server, message, origin)

      defoverridable child_spec: 1
    end
  end

  # What handling messages leaves on the heap can be several times the size of the document,
  # and stays there until the next garbage collection. Hibernating frees all of it. (Clients
  # that do nothing still renew their awareness every 15 seconds: it has to be sooner.)
  @hibernate_after 5_000

  @doc false
  def __start__(fun, init_arg, opts) when fun in [:start_link, :start] do
    opts = Keyword.put_new(opts, :hibernate_after, @hibernate_after)
    apply(GenServer, fun, [__MODULE__, init_arg, opts])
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

  def process_message_v1(server, <<1, payload::binary>>, origin) do
    with {:ok, update} <- Protocol.payload(payload),
         do: GenServer.cast(server, {__MODULE__, :aw, update, origin})
  end

  def process_message_v1(_server, message, _origin) when is_binary(message),
    do: {:error, :unknown_message}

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

  @doc false
  # Takes the document of a transaction the module ran itself with
  # `LocalDoc.transaction_with_update/3` on `state.doc`, as `update_doc/3` does.
  def changed(state, doc, update, origin)
  # (what was received may still have to wait in the document)
  def changed(state, doc, nil, _origin), do: %{state | doc: doc}

  def changed(%{doc: old} = state, doc, update, origin) do
    note_change(state.module, old, origin)
    run_callback(%{state | doc: doc}, :handle_update_v1, update, origin)
  end

  # handle_doc_change/3 is owed the change from `old`, which others made before it runs join
  defp note_change(module, old, origin) do
    if function_exported?(module, :handle_doc_change, 3) and
         Process.get({__MODULE__, :change}) == nil,
       do: Process.put({__MODULE__, :change}, {old, origin})
  end

  @doc "The awareness states by client id, as `Yex.Awareness.get_states/1`."
  @spec awareness_states(State.t()) :: %{integer() => term()}
  def awareness_states(%State{awareness: nil}), do: %{}
  def awareness_states(%State{awareness: aw}), do: LocalAwareness.get_states(aw)

  @doc """
  Removes the awareness states of `clients`, e.g. of a connection that closed, and runs
  the awareness callbacks with the change.
  """
  @spec remove_awareness_states(State.t(), [integer()], term()) :: State.t()
  def remove_awareness_states(state, clients, origin \\ nil)
  def remove_awareness_states(%State{awareness: nil} = state, _clients, _origin), do: state

  def remove_awareness_states(%State{awareness: aw} = state, clients, origin) do
    {aw, changes} = LocalAwareness.remove_states(aw, clients)
    awareness_changed(%{state | awareness: aw}, changes, origin)
  end

  defp awareness_changed(state, %{change: change, update: update}, origin) do
    state
    |> run_callback(:handle_awareness_change, change, origin)
    |> run_callback(:handle_awareness_update, update, origin)
  end

  @doc """
  An awareness message with the states of `clients` (all by default) to send to clients,
  e.g. after `remove_awareness_states/3`. Nil when the server keeps no awareness.
  """
  @spec awareness_message(State.t(), [integer()] | nil) :: binary() | nil
  def awareness_message(state, clients \\ nil)
  def awareness_message(%State{awareness: nil}, _clients), do: nil

  def awareness_message(%State{awareness: aw}, clients),
    do: aw |> LocalAwareness.encode_update(clients) |> Protocol.awareness()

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
         do: LocalAwareness.new(LocalDoc.client_id(doc))

    state = %State{
      doc: doc,
      awareness: awareness,
      assigns: Map.new(Keyword.get(opts, :assigns, %{})),
      module: module,
      max_update_steps: LocalDoc.max_steps!(Keyword.get(opts, :max_update_steps))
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
      with {:ok, sv} <-
             Protocol.payload(payload),
           {:ok, diff} <- LocalDoc.encode_state_as_update(state.doc, sv) do
        local_sv = LocalDoc.encode_state_vector(state.doc)
        aw = awareness_message(state)
        {:ok, [Protocol.sync_step2(diff), Protocol.sync_step1(local_sv) | List.wrap(aw)]}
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
    case Protocol.payload(payload) do
      {:ok, update} ->
        update |> Heap.with_room(fn -> client_update(state, update, origin) end) |> noreply()

      {:error, reason} ->
        state |> log_failure(reason, origin) |> noreply()
    end
  end

  def handle_cast({__MODULE__, :aw, _update, _origin}, %{awareness: nil} = state),
    do: {:noreply, state}

  def handle_cast({__MODULE__, :aw, update, origin}, %{awareness: aw} = state) do
    case LocalAwareness.apply_update(aw, update) do
      {:ok, aw, changes} ->
        %{state | awareness: aw} |> awareness_changed(changes, origin) |> noreply()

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
    if function_exported?(m, :terminate, 2),
      do: m.terminate(reason, with_waiting(state)),
      else: :ok
  end

  # What only waits apart to count its steps belongs to the document that is saved.
  defp with_waiting(%{module: m, waiting: waiting, doc: doc} = state) do
    if waiting == %{} or function_exported?(m, :accept_update, 4) do
      state
    else
      {doc, own} = LocalDoc.take_waiting(doc)
      all = Enum.reduce(Map.values(waiting), own || {%{}, %{}}, &Update.join_waiting(&2, &1))
      %{state | doc: LocalDoc.put_waiting(doc, all), waiting: %{}}
    end
  end

  # ------------------------------------------------------------------ helpers

  defp client_update(state, update, origin) do
    limit = [max_steps: state.max_update_steps]
    apply_client(state, origin, &LocalDoc.apply_update(&1, update, :v1, limit))
  end

  # Applies what came from a client: `fun` returns `{:ok, doc}` or `{:error, reason}`.
  defp apply_client(state, origin, fun) do
    case try_client(state, origin, fun) do
      {:error, reason} -> log_failure(state, reason, origin)
      state -> state
    end
  end

  # Whether what waits is kept apart from the document: to ask the module about it, or to
  # count the steps it takes for the client that sent it.
  defp waits_apart?(%{module: m, max_update_steps: max}),
    do: max != :infinity or function_exported?(m, :accept_update, 4)

  defp try_client(state, origin, fun) do
    if waits_apart?(state) do
      # What waits must not go in unseen with a later update, by whomever that is: what this
      # one leaves waiting is taken out of the document. (What waited there before is the
      # module's own, e.g. from the document it loaded.)
      {base, own} = LocalDoc.take_waiting(state.doc)

      with {%LocalDoc{} = doc, applied} <- run_client(base, origin, fun) do
        {doc, waiting} = LocalDoc.take_waiting(doc)
        accept(state, LocalDoc.put_waiting(doc, own), applied, origin, waiting)
      end
    else
      with {%LocalDoc{} = doc, applied} <- run_client(state.doc, origin, fun),
           do: changed(state, doc, applied, origin)
    end
  end

  defp run_client(doc, origin, fun) do
    LocalDoc.transaction_with_update(doc, origin, fn doc ->
      case fun.(doc) do
        {:ok, doc} -> doc
        {:error, reason} -> throw({__MODULE__, :error, reason})
      end
    end)
  catch
    {__MODULE__, :error, reason} -> {:error, reason}
  end

  defp accept(state, _doc, nil, origin, waiting), do: wait(state, origin, waiting)

  defp accept(%{module: m, doc: old} = state, doc, update, origin, waiting) do
    answer =
      if function_exported?(m, :accept_update, 4),
        do: m.accept_update(old, doc, origin, state),
        else: {:accept, state}

    case answer do
      {:accept, %{doc: ^old} = state} ->
        state |> wait(origin, waiting) |> changed(doc, update, origin)

      # the callback changed the document itself: the update goes on top of that
      {:accept, state} ->
        {doc, update} =
          LocalDoc.transaction_with_update(state.doc, origin, fn doc ->
            {:ok, doc} = LocalDoc.apply_update(doc, update)
            doc
          end)

        state |> wait(origin, waiting) |> changed(doc, update, origin)

      {:reject, _reason, state} ->
        state

      other ->
        raise "#{inspect(m)}: bad return from accept_update/4: #{inspect(other)}"
    end
  end

  defp wait(state, _origin, nil), do: state

  defp wait(%{waiting: all} = state, origin, waiting),
    do: %{state | waiting: Map.update(all, origin, waiting, &Update.join_waiting(&1, waiting))}

  # Applies what waited for what the document has now, until nothing more can go in.
  defp retry_waiting(%{waiting: waiting} = state) when waiting == %{}, do: retry_own(state)

  defp retry_waiting(%{waiting: waiting, doc: doc} = state) do
    case Enum.find(waiting, fn {_, waiting} -> LocalDoc.waiting_ready?(doc, waiting) end) do
      nil ->
        retry_own(state)

      {origin, ready} ->
        %{state | waiting: Map.delete(waiting, origin)}
        |> apply_client(origin, &LocalDoc.apply_waiting(&1, ready, state.max_update_steps))
        |> continue_retry()
    end
  end

  # what waits in the document of a server that keeps it apart, see try_client/3
  defp retry_own(%{doc: doc} = state) do
    with true <- waits_apart?(state),
         {doc, own} when own != nil <- LocalDoc.take_waiting(doc),
         true <- LocalDoc.waiting_ready?(doc, own) do
      state = %{state | doc: doc}

      # (a client may have sent it, before the document was stored)
      case run_client(doc, nil, &LocalDoc.apply_waiting(&1, own, state.max_update_steps)) do
        {:error, reason} -> state |> log_failure(reason, nil) |> continue_retry()
        {doc, update} -> state |> changed(doc, update, nil) |> continue_retry()
      end
    else
      _ -> state
    end
  end

  defp continue_retry(state),
    do: if(Process.get({__MODULE__, :stop}), do: state, else: retry_waiting(state))

  # Runs a callback of the module, when it has it, in the order the events happened: an
  # event raised inside a callback (a callback changing the document with update_doc/3) is
  # queued and handled after the running callback returns, not inside it. Once a callback
  # asks to stop, the events left are dropped and the server stops when the current
  # message is handled (see settle/1). A callback that fails stops it like that too, so that
  # terminate/2 gets the document with the change, which clients may have been told of.
  defp run_callback(state, _fun, nil, _origin), do: state

  defp run_callback(state, fun, arg, origin) do
    case Process.get({__MODULE__, :queue}) do
      nil ->
        Process.put({__MODULE__, :queue}, :queue.new())
        state |> call_back(fun, arg, origin) |> drain()

      queue ->
        Process.put({__MODULE__, :queue}, :queue.in({fun, arg, origin}, queue))
        state
    end
  end

  defp drain(state) do
    case :queue.out(Process.get({__MODULE__, :queue})) do
      {:empty, _} ->
        case Process.delete({__MODULE__, :change}) do
          nil ->
            Process.delete({__MODULE__, :queue})
            state

          {old, origin} ->
            state |> call_back(:handle_doc_change, old, origin) |> drain()
        end

      {{:value, {fun, arg, origin}}, rest} ->
        Process.put({__MODULE__, :queue}, rest)
        state |> call_back(fun, arg, origin) |> drain()
    end
  end

  defp call_back(%{module: m} = state, fun, arg, origin) do
    cond do
      Process.get({__MODULE__, :stop}) ->
        state

      function_exported?(m, fun, 3) ->
        guarded_call(m, fun, arg, origin, state)

      true ->
        state
    end
  end

  defp guarded_call(m, fun, arg, origin, state) do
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
  catch
    kind, reason ->
      Process.put({__MODULE__, :stop}, {failure(kind, reason, __STACKTRACE__), state})
      state
  end

  # the reason a GenServer exits with
  defp failure(:exit, reason, _stacktrace), do: reason
  defp failure(:error, reason, stacktrace), do: {reason, stacktrace}
  defp failure(:throw, value, stacktrace), do: {{:nocatch, value}, stacktrace}

  defp take_stop do
    Process.delete({__MODULE__, :extra})
    Process.delete({__MODULE__, :stop})
  end

  defp noreply(state), do: settle({:noreply, state})

  # A stop asked by a callback wins; else the last timeout or :hibernate given.
  defp settle({:noreply, state}), do: finish({:noreply, continue_retry(state)})
  defp settle({:noreply, state, extra}), do: finish({:noreply, continue_retry(state), extra})
  defp settle(result), do: finish(result)

  defp finish(result) do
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
