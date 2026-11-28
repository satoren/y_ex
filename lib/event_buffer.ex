defmodule Yex.EventBuffer do
  @moduledoc """
  Holds document and awareness events for the process to take, instead of sending them to
  its mailbox.

  A process that changes a document often has to handle the events of its change (persist
  the update, broadcast it, track awareness clients) before it handles its next message.
  Sent to the mailbox, those events land behind every message already queued: a monitor
  stopping the process, a shutdown, another client's message. A buffer keeps them for
  `take/1` to return right after the change, in the order they happened.

  Pass a buffer as the `:buffer` option of `Yex.Doc.monitor_update/2`,
  `Yex.Doc.monitor_update_v1/2`, `Yex.Doc.monitor_update_v2/2`,
  `Yex.Awareness.monitor_update/2` or `Yex.Awareness.monitor_change/2`. Events are taken
  as the same tuples the messages would be, so the `handle_info/2` clauses that handle
  those messages can handle them too. One buffer can serve several subscriptions; their
  events are taken in the order they happened.

  ## Examples

      iex> doc = Yex.Doc.new()
      iex> buffer = Yex.EventBuffer.new()
      iex> {:ok, _ref} = Yex.Doc.monitor_update(doc, buffer: buffer, metadata: :mine)
      iex> Yex.Doc.transaction(doc, "origin", fn ->
      ...>   Yex.Array.push(Yex.Doc.get_array(doc, "array"), 1)
      ...> end)
      iex> [{:update_v1, update, "origin", :mine}] = Yex.EventBuffer.take(buffer)
      iex> is_binary(update)
      true
      iex> Yex.EventBuffer.take(buffer)
      []

  In a GenServer that owns the document, take the events at the end of every callback that
  may change it:

      def handle_call({:edit, fun}, _from, %{doc: doc, buffer: buffer} = state) do
        fun.(doc)
        {:reply, :ok, handle_events(Yex.EventBuffer.take(buffer), state)}
      end

      defp handle_events(events, state) do
        Enum.reduce(events, state, fn event, state ->
          {:noreply, state} = handle_info(event, state)
          state
        end)
      end

  `Yex.DocServer` does this for every callback.

  ## Changes made in another process

  A document is usually changed in the process that owns it, which takes the events
  after the change. A document inserted into another document as a subdocument can also be
  changed through the reference fetched from that parent, in the parent's process. The
  buffer then sends the process that created it `{:yex_event_buffer, buffer}`, once until
  its events are taken, so that it takes them:

      def handle_info({:yex_event_buffer, buffer}, state) do
        {:noreply, handle_events(Yex.EventBuffer.take(buffer), state)}
      end

  ## Notes

    * Nothing takes the events but `take/1`, and the buffer has no limit: take them after
      every change, or stop the subscriptions with `Yex.Subscription.unsubscribe/1`.
    * The origin and the metadata are kept as they were when the event happened. An undo
      manager origin stays the `%Yex.UndoManager{}`, and resources in the origin stay alive
      until the event is taken.
    * The order of events only holds for the process that changes the document, its
      worker. Another process can take them, but nothing orders that against the worker.
    * Like messages, events are dropped when a transaction is committed without a process
      to report it to: when the process that held it open is killed.
  """

  @typedoc """
  A buffer. It is a reference to a native resource, not a struct: a process takes its
  buffer after every change, and a bare resource is cheaper to pass to native code.
  """
  @opaque t :: reference()

  @typedoc """
  An event, as `take/1` returns it: the message the subscription would have sent.
  """
  @type event ::
          {:update_v1 | :update_v2, update :: binary(), origin :: term(), metadata :: term()}
          | {:awareness_update | :awareness_change,
             %{added: [integer()], updated: [integer()], removed: [integer()]}, origin :: term(),
             metadata :: term()}

  @doc """
  Creates an empty buffer.
  """
  @spec new() :: t
  def new, do: Yex.Nif.event_buffer_new()

  @doc """
  Takes the events in the buffer, in the order they happened, and empties it.
  """
  @spec take(t) :: [event]
  def take(buffer) when is_reference(buffer) do
    # The native take returns at most a batch at a time, so that one call holds the buffer
    # for a bounded time: take until it returns none.
    case Yex.Nif.event_buffer_take(buffer) do
      [] -> []
      events -> take_rest(buffer, [events])
    end
  end

  defp take_rest(buffer, batches) do
    case Yex.Nif.event_buffer_take(buffer) do
      [] -> batches |> Enum.reverse() |> Enum.concat()
      events -> take_rest(buffer, [events | batches])
    end
  end
end
