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

  A buffer belongs to the process that created it: only that process can subscribe with
  it and take its events, and anything else raises `ArgumentError`. Its subscriptions live
  with it, so the buffer stops filling when it exits.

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

  The message can find the buffer empty: the process may have taken the events after some
  other callback before it handled the message. Taking none is cheap, so handle it the
  same way every time.

  ## Notes

    * Nothing takes the events but `take/1`, and the buffer has no limit: take them after
      every change, drop them with `clear/1`, or stop the subscriptions with
      `Yex.Subscription.unsubscribe/1`.
      Unlike a backlog of messages, a backlog of events shows in neither
      `Process.info(pid, :message_queue_len)` nor the process's memory: check it with
      `size/1`, which any process can call.
    * The origin and the metadata are kept as they were when the event happened. An undo
      manager origin stays the `%Yex.UndoManager{}`, and resources in the origin stay alive
      until the event is taken.
    * Like messages, events are dropped when a transaction is committed without a process
      to report it to: when the process that held it open is killed.

  > #### Goes away in the next major version {: .info}
  >
  > This module belongs to the implementation on yrs, which the next major version of y_ex
  > removes in favour of `Yex.LocalDoc`. See
  > [Moving from Yex.Doc to Yex.LocalDoc](moving_to_local_doc.md).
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

  Raises `ArgumentError` unless called by the process that created the buffer.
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

  @doc """
  Drops the events in the buffer without taking them, and returns how many it dropped.

  Cheaper than discarding what `take/1` returns: the events are never turned into terms.
  The subscriptions stay, so later events still fill the buffer.

  Raises `ArgumentError` unless called by the process that created the buffer.

  ## Examples

      iex> doc = Yex.Doc.new()
      iex> buffer = Yex.EventBuffer.new()
      iex> {:ok, _ref} = Yex.Doc.monitor_update(doc, buffer: buffer)
      iex> Yex.Array.push(Yex.Doc.get_array(doc, "array"), 1)
      iex> Yex.EventBuffer.clear(buffer)
      1
      iex> Yex.EventBuffer.take(buffer)
      []
  """
  @spec clear(t) :: non_neg_integer()
  def clear(buffer) when is_reference(buffer), do: Yex.Nif.event_buffer_clear(buffer)

  @doc """
  Returns the number of events in the buffer, without taking them.

  Any process can call it, to watch for a backlog the owner does not take.

  ## Examples

      iex> doc = Yex.Doc.new()
      iex> buffer = Yex.EventBuffer.new()
      iex> {:ok, _ref} = Yex.Doc.monitor_update(doc, buffer: buffer)
      iex> Yex.Array.push(Yex.Doc.get_array(doc, "array"), 1)
      iex> Yex.EventBuffer.size(buffer)
      1
      iex> _ = Yex.EventBuffer.take(buffer)
      iex> Yex.EventBuffer.size(buffer)
      0
  """
  @spec size(t) :: non_neg_integer()
  def size(buffer) when is_reference(buffer), do: Yex.Nif.event_buffer_size(buffer)
end
