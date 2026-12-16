defmodule DocServerTestModule do
  use Yex.DocServer
  alias Yex.Awareness
  alias Yex.Doc

  @impl true
  def init(_arg, %{doc: doc, awareness: awareness} = state) do
    Doc.get_array(doc, "array")
    |> Yex.Array.insert(0, "server data")

    Awareness.set_local_state(awareness, %{"name" => "remote test user"})

    {:ok, assign(state, :assigned_at_init, "value")}
  end

  @impl true
  def handle_call(:get_doc, _from, %{doc: doc} = state) do
    {:reply, doc, state}
  end

  @impl true
  def handle_call(:get_assigns, _from, %{doc: _doc, assigns: assigns} = state) do
    {:reply, assigns, state}
  end

  @impl true
  def handle_update_v1(doc, update, origin, state) do
    test_process = state.assigns[:test_process]

    if test_process != nil do
      send(test_process, {:doc_update, doc, update, origin})
    end

    {:noreply, state}
  end

  @impl true
  def handle_awareness_change(awareness, change, origin, state) do
    test_process = state.assigns[:test_process]

    if test_process != nil do
      send(test_process, {:awareness_change, awareness, change, origin})
    end

    {:noreply, state}
  end
end

defmodule DocServerHandleTestModule do
  use Yex.DocServer
  alias Yex.Doc

  @impl true
  def init(_arg, %{doc: doc} = state) do
    Doc.get_array(doc, "array")
    |> Yex.Array.insert(0, "server data")

    {:ok, assign(state, :assigned_at_init, "value")}
  end

  @impl true
  def handle_call(:custom_call, _from, state) do
    {:reply, :ok, state}
  end

  @impl true
  def handle_cast({:custom_cast, from}, state) do
    send(from, :custom_cast_reply)
    {:noreply, state}
  end

  @impl true
  def handle_info({:custom_message, from}, state) do
    send(from, :custom_message_reply)
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, _state) do
    :ok
  end
end

defmodule DocServerWithoutAwarenessModule do
  use Yex.DocServer
  alias Yex.Doc

  @impl true
  def init(_arg, %{doc: doc, awareness: nil} = state) do
    Doc.get_array(doc, "array")
    |> Yex.Array.insert(0, "server data")

    {:ok, assign(state, :assigned_at_init, "value")}
  end

  @impl true
  def handle_call(:get_doc, _from, %{doc: doc} = state) do
    {:reply, doc, state}
  end

  @impl true
  def handle_call(:get_assigns, _from, %{doc: _doc, assigns: assigns} = state) do
    {:reply, assigns, state}
  end

  @impl true
  def handle_update_v1(doc, update, origin, state) do
    test_process = state.assigns[:test_process]

    if test_process != nil do
      send(test_process, {:doc_update, doc, update, origin})
    end

    {:noreply, state}
  end
end

defmodule DocServerWithCustomHandleUpdateModule do
  use Yex.DocServer
  alias Yex.{Doc, Awareness}

  @impl true
  def init(_arg, %{doc: doc, awareness: awareness} = state) do
    Doc.get_array(doc, "array")
    |> Yex.Array.insert(0, "server data")

    Awareness.set_local_state(awareness, %{"name" => "test user"})

    {:ok, assign(state, :assigned_at_init, "value")}
  end

  @impl true
  def handle_update_v1(_doc, _update, _origin, state) do
    # Test the "result ->" branch that handles non-noreply returns
    # If the action is to stop the receive loop, return something
    {:noreply, state}
  end

  @impl true
  def handle_awareness_change(awareness, _change, _origin, state) do
    test_process = state.assigns[:test_process]

    if test_process != nil do
      send(test_process, {:awareness_changed, awareness})
      send(test_process, {:awareness_change_result, {:noreply, state}})
    end

    # `handle_awareness_change/4` can be invoked from `handle_info/2`, so it must return
    # a valid GenServer callback tuple.
    {:noreply, state}
  end
end

defmodule DocServerEventOrderModule do
  use Yex.DocServer

  # Reports every callback to the test process, in the order they run.
  @impl true
  def init(_arg, %{doc: doc} = state) do
    # Changes the document in init, with the given origin.
    case state.assigns[:init_change] do
      nil ->
        :ok

      origin ->
        Yex.Doc.transaction(doc, origin, fn ->
          Yex.Array.push(Yex.Doc.get_array(doc, "array"), "init")
        end)
    end

    {:ok, state}
  end

  @impl true
  def terminate(reason, state) do
    send(state.assigns.test_process, {:terminate, reason})
    if state.assigns[:marked], do: send(state.assigns.test_process, :terminate_saw_mark)
    :ok
  end

  @impl true
  def handle_update_v1(doc, _update, origin, state) do
    send(state.assigns.test_process, {:update_v1, origin})
    react(origin, doc, state)
  end

  # What the handler does for each origin.
  # Changes the document again from the handler.
  defp react(:first, doc, state) do
    Yex.Doc.transaction(doc, :second, fn ->
      Yex.Array.push(Yex.Doc.get_array(doc, "array"), "second")
    end)

    {:noreply, state}
  end

  defp react(:stop, _doc, state), do: {:stop, :normal, state}

  defp react(:wait_for_go, _doc, state) do
    receive do
      :go -> send(state.assigns.test_process, :went)
    after
      1_000 -> :ok
    end

    {:noreply, state}
  end

  defp react(:raise, _doc, _state), do: raise("handler failed")
  defp react(:hibernate, _doc, state), do: {:noreply, state, :hibernate}
  defp react(:bad_extra, _doc, state), do: {:noreply, state, :not_a_timeout}
  defp react(:mark, _doc, state), do: {:noreply, assign(state, :marked, true)}
  defp react(:bad_return, _doc, _state), do: :not_a_result

  # Changes the document, then stops: the change's event is not handled.
  defp react(:change_then_stop, doc, state) do
    Yex.Doc.transaction(doc, :after_stop, fn ->
      Yex.Array.push(Yex.Doc.get_array(doc, "array"), "after stop")
    end)

    {:stop, :normal, state}
  end

  defp react({:conn, conn_doc}, _doc, state) do
    usable =
      try do
        Yex.Doc.root_refs(conn_doc)
        :usable
      rescue
        _ -> :stale
      end

    send(state.assigns.test_process, {:conn, usable})
    {:noreply, state}
  end

  defp react(_origin, _doc, state), do: {:noreply, state}

  @impl true
  def handle_awareness_change(_awareness, _change, origin, state) do
    send(state.assigns.test_process, {:awareness_change, origin})
    # Anything but a plain `{:noreply, state}`: the events left must still be handled.
    Map.get(state.assigns, :awareness_change_reply, {:noreply, state})
    |> case do
      :hibernate -> {:noreply, state, :hibernate}
      reply -> reply
    end
  end

  @impl true
  def handle_awareness_update(_awareness, _change, origin, state) do
    send(state.assigns.test_process, {:awareness_update, origin})
    {:noreply, state}
  end

  @impl true
  def handle_cast({:ping, ref}, state) do
    send(state.assigns.test_process, {:ping, ref})
    {:noreply, state}
  end

  @impl true
  def handle_info({:update_v1, _update, origin, :own_monitor}, state) do
    send(state.assigns.test_process, {:own_monitor, origin})
    {:noreply, state}
  end

  # Changes the document three times, the second change's handler failing, then raises.
  @impl true
  def handle_call(:three_changes_then_raise, _from, %{doc: doc}) do
    for origin <- [:mark, :raise, :after_raise] do
      Yex.Doc.transaction(doc, origin, fn ->
        Yex.Array.push(Yex.Doc.get_array(doc, "array"), 1)
      end)
    end

    raise "boom"
  end

  # Changes the document with a failing handler, then stops on purpose.
  @impl true
  def handle_call(:failing_change_then_stop, _from, %{doc: doc} = state) do
    Yex.Doc.transaction(doc, :raise, fn -> Yex.Array.push(Yex.Doc.get_array(doc, "array"), 1) end)
    {:stop, :requested, :done, assign(state, :marked, true)}
  end

  @impl true
  def handle_call(:change_with_failing_handler_then_raise, _from, %{doc: doc}) do
    Yex.Doc.transaction(doc, :raise, fn ->
      Yex.Array.push(Yex.Doc.get_array(doc, "array"), "lost?")
    end)

    raise "boom"
  end

  @impl true
  def handle_call(:change_then_raise, _from, %{doc: doc}) do
    Yex.Doc.transaction(doc, :crash, fn ->
      Yex.Array.push(Yex.Doc.get_array(doc, "array"), "lost?")
    end)

    raise "boom"
  end

  # The module's own buffer, besides the worker's.
  @impl true
  def handle_info({:yex_event_buffer, buffer}, state) do
    for event <- Yex.EventBuffer.take(buffer),
        do: send(state.assigns.test_process, {:own_buffer, event})

    {:noreply, state}
  end

  @impl true
  def handle_call({:own_buffer, doc}, _from, state) do
    buffer = Yex.EventBuffer.new()
    {:ok, _} = Yex.Doc.monitor_update_v1(doc, buffer: buffer, metadata: :own_buffer)
    {:reply, buffer, state}
  end

  @impl true
  def handle_call({:monitor_own, doc}, _from, state) do
    {:reply, Yex.Doc.monitor_update_v1(doc, metadata: :own_monitor), state}
  end
end

defmodule Yex.DocServerTest do
  use ExUnit.Case, async: true
  alias Yex.{Array, Doc, Sync}
  import ExUnit.CaptureLog

  test "step1" do
    {:ok, pid} = DocServerTestModule.start_link([])

    doc = Doc.new()

    Doc.get_array(doc, "array")
    |> Array.insert(0, "local")

    assert {:ok, sv} = Yex.encode_state_vector(doc)

    assert {:ok, [<<0, 1>> <> _step2, <<0, 0>> <> _step1, <<1>> <> _awareness]} =
             DocServerTestModule.process_message_v1(
               pid,
               Sync.message_encode!({:sync, {:sync_step1, sv}})
             )
  end

  test "sync step1 against a doc above the dirty item limit" do
    {:ok, pid} = DocServerTestModule.start_link([])
    server_doc = GenServer.call(pid, :get_doc)
    map = Doc.get_map(server_doc, "m")

    Doc.transaction(server_doc, fn ->
      for i <- 1..(Yex.Nif.dirty_encode_items() + 1), do: Yex.Map.set(map, "k#{i}", i)
    end)

    {:ok, sv} = Yex.encode_state_vector(Doc.new())

    assert {:ok, [<<0, 1>> <> step2, <<0, 0>> <> _step1, <<1>> <> _awareness]} =
             DocServerTestModule.process_message_v1(
               pid,
               Sync.message_encode!({:sync, {:sync_step1, sv}})
             )

    assert {:ok, {:sync, {:sync_step2, update}}} = Sync.message_decode(<<0, 1>> <> step2)
    doc = Doc.new()
    :ok = Yex.apply_update(doc, update)
    assert Yex.Map.size(Doc.get_map(doc, "m")) == Yex.Nif.dirty_encode_items() + 1
  end

  test "initial sync" do
    {:ok, pid} = DocServerTestModule.start_link([])

    doc = Doc.new()

    Doc.get_array(doc, "array")
    |> Array.insert(0, "local")

    assert {:ok, sv} = Yex.encode_state_vector(doc)

    assert {:ok, replies} =
             DocServerTestModule.process_message_v1(
               pid,
               Sync.message_encode!({:sync, {:sync_step1, sv}})
             )

    Enum.each(replies, fn reply ->
      case Sync.message_decode!(reply) do
        {:sync, {:sync_step2, update}} ->
          Yex.Doc.transaction(doc, fn ->
            Yex.apply_update(doc, update)
          end)

        {:sync, {:sync_step1, remote_sv}} ->
          {:ok, send_update} = Yex.encode_state_as_update(doc, remote_sv)

          assert :ok =
                   DocServerTestModule.process_message_v1(
                     pid,
                     Sync.message_encode!({:sync, {:sync_step2, send_update}}),
                     "test"
                   )

        {:awareness, _} ->
          :ok
      end
    end)

    merged_array = Doc.get_array(doc, "array") |> Array.to_json()
    assert Enum.member?(merged_array, "local")
    assert Enum.member?(merged_array, "server data")

    remote_doc = GenServer.call(pid, :get_doc)
    merged_array = Doc.get_array(remote_doc, "array") |> Array.to_json()
    assert Enum.member?(merged_array, "local")
    assert Enum.member?(merged_array, "server data")
  end

  test "handle_update" do
    {:ok, pid} = DocServerTestModule.start_link(assigns: %{test_process: self()})

    doc = Doc.new()

    Doc.get_array(doc, "array")
    |> Array.insert(0, "local")

    assert {:ok, sv} = Yex.encode_state_vector(doc)

    assert {:ok, replies} =
             DocServerTestModule.process_message_v1(
               pid,
               Sync.message_encode!({:sync, {:sync_step1, sv}})
             )

    Enum.each(replies, fn reply ->
      case Sync.message_decode!(reply) do
        {:sync, {:sync_step2, update}} ->
          Yex.Doc.transaction(doc, fn ->
            Yex.apply_update(doc, update)
          end)

        {:sync, {:sync_step1, remote_sv}} ->
          {:ok, send_update} = Yex.encode_state_as_update(doc, remote_sv)

          assert :ok =
                   DocServerTestModule.process_message_v1(
                     pid,
                     Sync.message_encode!({:sync, {:sync_step2, send_update}}),
                     "test"
                   )

        {:awareness, _} ->
          :ok
      end
    end)

    assert_receive {:doc_update, _remote_doc, _update, "test"}
  end

  test "handle_sync step 1 without awareness" do
    {:ok, pid} = DocServerWithoutAwarenessModule.start_link(assigns: %{test_process: self()})

    doc = Doc.new()

    Doc.get_array(doc, "array")
    |> Array.insert(0, "local")

    assert {:ok, sv} = Yex.encode_state_vector(doc)

    assert {:ok, [<<0, 1>> <> _step2, <<0, 0>> <> _step1]} =
             DocServerWithoutAwarenessModule.process_message_v1(
               pid,
               Sync.message_encode!({:sync, {:sync_step1, sv}})
             )

    assert_receive {:doc_update, _remote_doc, _update, nil}
  end

  test "assigns" do
    {:ok, pid} = DocServerTestModule.start_link(assigns: %{initial_assigns_key: "value"})

    assert GenServer.call(pid, :get_assigns) == %{
             assigned_at_init: "value",
             initial_assigns_key: "value"
           }
  end

  test "doc_option without a client id gives each server a random client id" do
    ids =
      for _ <- 1..8 do
        {:ok, pid} = DocServerTestModule.start_link(doc_option: %Yex.Doc.Options{guid: "x"})
        Yex.Doc.client_id(GenServer.call(pid, :get_doc))
      end

    # Any single random id may be 0 or repeat; eight equal ids would not.
    assert length(Enum.uniq(ids)) > 1
  end

  describe "incvalid message" do
    test "invalid message" do
      {:ok, pid} = DocServerTestModule.start_link(assigns: %{initial_assigns_key: "value"})

      assert {:error, _message} =
               DocServerTestModule.process_message_v1(
                 pid,
                 <<10>>
               )
    end

    test "invalid sync step 1 message" do
      {:ok, pid} = DocServerTestModule.start_link(assigns: %{initial_assigns_key: "value"})

      assert {:error, _message} =
               DocServerTestModule.process_message_v1(
                 pid,
                 Sync.message_encode!({:sync, {:sync_step1, <<100>>}})
               )
    end

    test "invalid sync step 2 message" do
      {:ok, pid} = DocServerTestModule.start_link(assigns: %{initial_assigns_key: "value"})

      assert capture_log(fn ->
               DocServerTestModule.process_message_v1(
                 pid,
                 Sync.message_encode!({:sync, {:sync_step2, <<200, 200, 200>>}})
               )

               # Ensure the async cast has been processed so warning logs are flushed.
               GenServer.call(pid, :get_doc)
             end) =~ "encoding_exception"
    end

    test "unknown message" do
      {:ok, pid} = DocServerTestModule.start_link(assigns: %{initial_assigns_key: "value"})

      assert {:error, :unknown_message} =
               DocServerTestModule.process_message_v1(
                 pid,
                 <<10, 1, 200>>
               )
    end
  end

  describe "handle_custom messages" do
    test "custom_call" do
      {:ok, pid} = DocServerHandleTestModule.start_link(assigns: %{initial_assigns_key: "value"})

      assert GenServer.call(pid, :custom_call) == :ok
    end

    test "custom_cast" do
      {:ok, pid} = DocServerHandleTestModule.start_link(assigns: %{initial_assigns_key: "value"})

      assert GenServer.cast(pid, {:custom_cast, self()}) == :ok
      assert_receive :custom_cast_reply
    end

    test "custom_message" do
      {:ok, pid} = DocServerHandleTestModule.start_link(assigns: %{initial_assigns_key: "value"})

      send(pid, {:custom_message, self()})
      assert_receive :custom_message_reply
    end

    test "terminate" do
      {:ok, pid} = DocServerHandleTestModule.start_link(assigns: %{initial_assigns_key: "value"})

      GenServer.stop(pid)
    end
  end

  describe "awareness" do
    test "awareness message" do
      {:ok, pid} = DocServerTestModule.start_link(assigns: %{test_process: self()})

      DocServerTestModule.process_message_v1(
        pid,
        Sync.message_encode!({:awareness, <<1, 210, 165, 202, 167, 8, 1, 2, 123, 125>>}),
        "origin"
      )

      assert_receive {:awareness_change, _remote_doc, _update, "origin"}
    end

    test "query awareness message" do
      {:ok, pid} = DocServerTestModule.start_link(assigns: %{test_process: self()})

      assert <<3>> = Sync.message_encode!(:query_awareness)

      {:ok, [awareness_message]} =
        DocServerTestModule.process_message_v1(
          pid,
          Sync.message_encode!(:query_awareness),
          "origin"
        )

      assert {:awareness, msg} = Sync.message_decode!(awareness_message)
      {:ok, awareness} = Yex.Awareness.new(Yex.Doc.new())
      Yex.Awareness.apply_update(awareness, msg)

      assert {_, %{"name" => "remote test user"}} =
               Yex.Awareness.get_states(awareness) |> Enum.at(0)
    end

    test "no awareness" do
      {:ok, pid} = DocServerHandleTestModule.start_link(assigns: %{test_process: self()})

      DocServerHandleTestModule.process_message_v1(
        pid,
        Sync.message_encode!({:awareness, <<1, 210, 165, 202, 167, 8, 1, 2, 123, 125>>}),
        "origin"
      )

      refute_receive _message, 10
    end
  end

  describe "binary bypass optimization" do
    test "MSG_SYNC_UPDATE applies update to document" do
      {:ok, pid} = DocServerTestModule.start_link(assigns: %{test_process: self()})

      local_doc = Doc.new()

      Doc.get_array(local_doc, "array")
      |> Array.insert(0, "from_sync_update")

      assert {:ok, update} = Yex.encode_state_as_update(local_doc, <<0>>)

      assert :ok =
               DocServerTestModule.process_message_v1(
                 pid,
                 Sync.message_encode!({:sync, {:sync_update, update}}),
                 "sync_update_origin"
               )

      remote_doc = GenServer.call(pid, :get_doc)
      merged_array = Doc.get_array(remote_doc, "array") |> Array.to_json()
      assert Enum.member?(merged_array, "from_sync_update")
      assert Enum.member?(merged_array, "server data")
    end

    test "MSG_SYNC_UPDATE calls handle_update_v1 with correct origin" do
      {:ok, pid} = DocServerTestModule.start_link(assigns: %{test_process: self()})

      local_doc = Doc.new()

      Doc.get_array(local_doc, "array")
      |> Array.insert(0, "handle_update_check")

      assert {:ok, update} = Yex.encode_state_as_update(local_doc, <<0>>)
      message = Sync.message_encode!({:sync, {:sync_update, update}})

      # Verify it hits the <<0, 2, ...>> fast path
      assert <<0, 2, _rest::binary>> = message

      assert :ok =
               DocServerTestModule.process_message_v1(
                 pid,
                 message,
                 "my_origin"
               )

      assert_receive {:doc_update, _doc, _update, "my_origin"}
    end

    test "MSG_SYNC_UPDATE with invalid payload logs warning and continues" do
      import ExUnit.CaptureLog

      {:ok, pid} = DocServerTestModule.start_link([])

      # <<0, 2>> prefix + clearly invalid update payload
      invalid_message = <<0, 2, 200, 200, 200, 200>>

      assert capture_log(fn ->
               DocServerTestModule.process_message_v1(pid, invalid_message, "origin")

               # Ensure the async cast has been processed so warning logs are flushed.
               GenServer.call(pid, :get_doc)
             end) =~ ~r/encoding_exception|error/i

      assert Process.alive?(pid)
    end

    test "query awareness direct binary (<<3>>)" do
      {:ok, pid} = DocServerTestModule.start_link(assigns: %{test_process: self()})

      # Direct binary for query_awareness message
      assert {:ok, [awareness_message]} =
               DocServerTestModule.process_message_v1(
                 pid,
                 <<3>>,
                 "origin"
               )

      assert {:awareness, msg} = Sync.message_decode!(awareness_message)
      {:ok, awareness} = Yex.Awareness.new(Yex.Doc.new())
      Yex.Awareness.apply_update(awareness, msg)

      assert {_, %{"name" => "remote test user"}} =
               Yex.Awareness.get_states(awareness) |> Enum.at(0)
    end

    test "query awareness returns empty list when awareness is nil" do
      {:ok, pid} = DocServerWithoutAwarenessModule.start_link([])

      # Direct binary for query_awareness message
      assert {:ok, []} =
               DocServerWithoutAwarenessModule.process_message_v1(
                 pid,
                 <<3>>
               )
    end

    test "process_message_v1 handles all sync step1 patterns correctly" do
      {:ok, pid} = DocServerTestModule.start_link([])

      doc = Doc.new()

      Doc.get_array(doc, "array")
      |> Array.insert(0, "local")

      assert {:ok, sv} = Yex.encode_state_vector(doc)

      # Using standard message encoding which triggers binary bypass optimization
      assert {:ok, [<<0, 1>> <> _step2, <<0, 0>> <> _step1, <<1>> <> _awareness]} =
               DocServerTestModule.process_message_v1(
                 pid,
                 Sync.message_encode!({:sync, {:sync_step1, sv}})
               )
    end
  end

  describe "edge case handling" do
    test "awareness_change message handling" do
      {:ok, pid} =
        DocServerWithCustomHandleUpdateModule.start_link(assigns: %{test_process: self()})

      # Send awareness message that triggers awareness change handling.
      Yex.DocServer.Worker.process_message_v1(
        pid,
        Sync.message_encode!({:awareness, <<1, 210, 165, 202, 167, 8, 1, 2, 123, 125>>}),
        "origin"
      )

      # The custom module sends back awareness_changed message
      assert_receive {:awareness_changed, _awareness}

      # Verify callback result is a valid GenServer `handle_info`/`handle_cast` tuple.
      assert_receive {:awareness_change_result, returned_result}
      assert {:noreply, _state} = returned_result
      assert Process.alive?(pid)
    end
  end

  describe "events caused by a message" do
    defp update_message(text) do
      doc = Doc.new()
      Array.insert(Doc.get_array(doc, "array"), 0, text)
      {:ok, update} = Yex.encode_state_as_update(doc)
      update
    end

    @awareness_update <<1, 210, 165, 202, 167, 8, 1, 2, 123, 125>>

    # Queues `messages` on a suspended server, then a ping behind them, and resumes it.
    defp queue_then_ping(pid, messages) do
      :sys.suspend(pid)

      for {message, origin} <- messages,
          do: Yex.DocServer.Worker.process_message_v1(pid, message, origin)

      ref = make_ref()
      GenServer.cast(pid, {:ping, ref})
      :sys.resume(pid)
      ref
    end

    # The next message, whatever it is: `assert_receive` with a pattern would skip the
    # messages before a match, so it could not catch reports in the wrong order.
    defp next_report do
      receive do
        message -> message
      after
        1_000 -> flunk("no report")
      end
    end

    test "are handled right after it, before messages queued behind it" do
      {:ok, pid} = DocServerEventOrderModule.start_link(assigns: %{test_process: self()})

      ref =
        queue_then_ping(pid, [
          {Sync.message_encode!({:sync, {:sync_update, update_message("a")}}), "update"},
          {Sync.message_encode!({:sync, {:sync_step2, update_message("b")}}), "step2"},
          {Sync.message_encode!({:awareness, @awareness_update}), "awareness"}
        ])

      assert next_report() == {:update_v1, "update"}
      assert next_report() == {:update_v1, "step2"}
      assert next_report() == {:awareness_change, "awareness"}
      assert next_report() == {:awareness_update, "awareness"}
      assert next_report() == {:ping, ref}

      # Each event is handled once: none is left in the mailbox for handle_info.
      refute_receive {:update_v1, _}, 50
      refute_receive {:awareness_update, _}
    end

    test "are handled in order across many queued messages" do
      {:ok, pid} = DocServerEventOrderModule.start_link(assigns: %{test_process: self()})

      ref =
        queue_then_ping(
          pid,
          for i <- 1..200 do
            {Sync.message_encode!({:sync, {:sync_update, update_message("#{i}")}}), i}
          end
        )

      for i <- 1..200, do: assert(next_report() == {:update_v1, i})
      assert next_report() == {:ping, ref}
      refute_receive {:update_v1, _}, 50
    end

    test "an update that changes nothing causes no event" do
      {:ok, pid} = DocServerEventOrderModule.start_link(assigns: %{test_process: self()})
      message = Sync.message_encode!({:sync, {:sync_update, update_message("a")}})

      ref = queue_then_ping(pid, [{message, "first"}, {message, "again"}])

      assert next_report() == {:update_v1, "first"}
      assert next_report() == {:ping, ref}
      refute_receive {:update_v1, "again"}, 50
    end

    test "stay in order when a handler returns more than {:noreply, state}" do
      {:ok, pid} =
        DocServerEventOrderModule.start_link(
          assigns: %{test_process: self(), awareness_change_reply: :hibernate}
        )

      ref =
        queue_then_ping(pid, [
          {Sync.message_encode!({:awareness, @awareness_update}), "awareness"},
          {Sync.message_encode!({:sync, {:sync_update, update_message("a")}}), "update"}
        ])

      # The awareness update's second event comes before the next message's event.
      assert next_report() == {:awareness_change, "awareness"}
      assert next_report() == {:awareness_update, "awareness"}
      assert next_report() == {:update_v1, "update"}
      assert next_report() == {:ping, ref}
    end

    test "left after a callback returns more than {:noreply, state} are still handled" do
      {:ok, pid} =
        DocServerEventOrderModule.start_link(
          assigns: %{test_process: self(), awareness_change_reply: :hibernate}
        )

      Yex.DocServer.Worker.process_message_v1(
        pid,
        Sync.message_encode!({:awareness, @awareness_update}),
        "awareness"
      )

      assert_receive {:awareness_change, "awareness"}
      assert_receive {:awareness_update, "awareness"}
      refute_receive {:awareness_update, _}, 50
    end

    test "other monitors of the server's doc still get messages" do
      {:ok, pid} = DocServerEventOrderModule.start_link(assigns: %{test_process: self()})
      doc = :sys.get_state(pid).doc
      {:ok, _} = GenServer.call(pid, {:monitor_own, doc})
      # From this process: the server runs it and the messages come here.
      {:ok, _} = Doc.monitor_update_v1(doc, metadata: :test_monitor)

      Yex.DocServer.Worker.process_message_v1(
        pid,
        Sync.message_encode!({:sync, {:sync_update, update_message("a")}}),
        "origin"
      )

      assert_receive {:update_v1, "origin"}
      assert_receive {:own_monitor, "origin"}
      assert_receive {:update_v1, _update, "origin", :test_monitor}
    end
  end

  describe "events caused by any callback" do
    defp server_doc(pid), do: :sys.get_state(pid).doc

    # Waits until the server has finished its current callback, events included: a system
    # message is only handled between callbacks.
    defp sync(pid), do: :sys.get_state(pid)

    test "of a change made through the server are handled before its next message" do
      {:ok, pid} = DocServerEventOrderModule.start_link(assigns: %{test_process: self()})
      doc = server_doc(pid)

      # From this process: the change runs in the server, through {Yex.Doc, :run, fun}.
      Doc.transaction(doc, :remote, fn -> Array.push(Doc.get_array(doc, "array"), 1) end)
      ref = make_ref()
      GenServer.cast(pid, {:ping, ref})

      assert next_report() == {:update_v1, :remote}
      assert next_report() == {:ping, ref}
    end

    test "are handled after the reply: a handler can wait on the caller" do
      {:ok, pid} = DocServerEventOrderModule.start_link(assigns: %{test_process: self()})
      doc = server_doc(pid)

      # The handler waits for :go from this process, which it can only send once the call
      # has returned.
      Doc.transaction(doc, :wait_for_go, fn -> Array.push(Doc.get_array(doc, "array"), 1) end)
      assert_receive {:update_v1, :wait_for_go}
      send(pid, :go)
      assert_receive :went
    end

    test "caused by a handler are handled too, in the same turn" do
      {:ok, pid} = DocServerEventOrderModule.start_link(assigns: %{test_process: self()})
      doc = server_doc(pid)

      Doc.transaction(doc, :first, fn -> Array.push(Doc.get_array(doc, "array"), 1) end)
      sync(pid)

      assert_received {:update_v1, :first}
      assert_received {:update_v1, :second}
      assert Array.to_json(Doc.get_array(doc, "array")) == [1.0, "second"]
    end

    test "a handler stopping the server keeps the pending reply" do
      Process.flag(:trap_exit, true)
      {:ok, pid} = DocServerEventOrderModule.start_link(assigns: %{test_process: self()})
      doc = server_doc(pid)

      assert :done =
               GenServer.call(
                 pid,
                 {Yex.Doc, :run,
                  fn ->
                    Doc.transaction(doc, :stop, fn ->
                      Array.push(Doc.get_array(doc, "array"), 1)
                    end)

                    :done
                  end}
               )

      assert_receive {:update_v1, :stop}
      assert_receive {:EXIT, ^pid, :normal}
    end

    test "left when a handler stops the server are dropped" do
      Process.flag(:trap_exit, true)
      {:ok, pid} = DocServerEventOrderModule.start_link(assigns: %{test_process: self()})
      doc = server_doc(pid)

      Doc.transaction(doc, :change_then_stop, fn -> Array.push(Doc.get_array(doc, "array"), 1) end)

      assert_receive {:update_v1, :change_then_stop}
      assert_receive {:EXIT, ^pid, :normal}
      refute_received {:update_v1, :after_stop}
    end

    test "of a callback that fails are handled before the server exits" do
      {:ok, pid} = DocServerEventOrderModule.start(assigns: %{test_process: self()})

      ExUnit.CaptureLog.capture_log(fn ->
        assert {{%RuntimeError{message: "boom"}, _}, _} =
                 catch_exit(GenServer.call(pid, :change_then_raise))
      end)

      assert_receive {:update_v1, :crash}
    end

    test "of an undo carry the undo manager as their origin" do
      {:ok, pid} = DocServerEventOrderModule.start_link(assigns: %{test_process: self()})
      doc = server_doc(pid)

      manager =
        GenServer.call(
          pid,
          {Yex.Doc, :run,
           fn ->
             array = Doc.get_array(doc, "array")
             {:ok, manager} = Yex.UndoManager.new(doc, array)
             Array.push(array, 1)
             Yex.UndoManager.undo(manager)
             manager
           end}
        )

      sync(pid)
      assert_received {:update_v1, nil}
      assert_received {:update_v1, ^manager}
    end

    test "of a change made in another process through a subdocument are handled" do
      {:ok, pid} = DocServerEventOrderModule.start_link(assigns: %{test_process: self()})
      server_doc = server_doc(pid)

      # This process's document takes the server's as a subdocument: changes through the
      # fetched reference run here, not in the server.
      parent = Doc.new()
      Yex.Map.set(Doc.get_map(parent, "m"), "sub", server_doc)
      sub = Yex.Map.fetch!(Doc.get_map(parent, "m"), "sub")
      assert sub.worker_pid == self()

      Doc.transaction(sub, :foreign, fn -> Array.push(Doc.get_array(sub, "array"), 1) end)

      # The module has no handle_info clause for the wake-up: it would crash the server.
      assert_receive {:update_v1, :foreign}
      assert Process.alive?(pid)
    end

    test "of the module's init are handled, and a stop there still runs terminate" do
      Process.flag(:trap_exit, true)

      {:ok, pid} =
        DocServerEventOrderModule.start_link(assigns: %{test_process: self(), init_change: :stop})

      assert_receive {:update_v1, :stop}
      assert_receive {:terminate, :normal}, 1_000
      assert_receive {:EXIT, ^pid, :normal}, 1_000
    end

    test "failing on termination do not keep the module's terminate from running" do
      {:ok, pid} = DocServerEventOrderModule.start(assigns: %{test_process: self()})

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          catch_exit(GenServer.call(pid, :change_with_failing_handler_then_raise))
          assert_receive {:terminate, {%RuntimeError{message: "boom"}, _}}, 1_000
        end)

      assert log =~ "handler failed"
    end

    test "of a change in another process wake the server even with its own events pending" do
      {:ok, pid} = DocServerEventOrderModule.start_link(assigns: %{test_process: self()})
      server_doc = server_doc(pid)

      # A change in the server outside a callback (through :sys) leaves its event pending.
      :sys.replace_state(pid, fn state ->
        Doc.transaction(state.doc, :pending, fn ->
          Array.push(Doc.get_array(state.doc, "array"), 0)
        end)

        state
      end)

      parent = Doc.new()
      Yex.Map.set(Doc.get_map(parent, "m"), "sub", server_doc)
      sub = Yex.Map.fetch!(Doc.get_map(parent, "m"), "sub")
      Doc.transaction(sub, :foreign, fn -> Array.push(Doc.get_array(sub, "array"), 1) end)

      assert_receive {:update_v1, :pending}
      assert_receive {:update_v1, :foreign}
    end

    test "left on termination are each handled, past a failing handler, and terminate sees the last state" do
      {:ok, pid} = DocServerEventOrderModule.start(assigns: %{test_process: self()})

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          catch_exit(GenServer.call(pid, :three_changes_then_raise))
          assert_receive {:terminate, {%RuntimeError{message: "boom"}, _}}, 1_000
        end)

      assert_received {:update_v1, :mark}
      assert_received {:update_v1, :raise}
      assert_received {:update_v1, :after_raise}
      assert_received :terminate_saw_mark
      assert log =~ "handler failed"
    end

    test "a failing handler keeps the reason and state of a callback's stop" do
      {:ok, pid} = DocServerEventOrderModule.start(assigns: %{test_process: self()})
      ref = Process.monitor(pid)

      ExUnit.CaptureLog.capture_log(fn ->
        assert :done = GenServer.call(pid, :failing_change_then_stop)
        assert_receive {:DOWN, ^ref, :process, ^pid, :requested}, 1_000
      end)

      assert_received {:terminate, :requested}
      assert_received :terminate_saw_mark
    end

    test "many at once are all handled, in order" do
      {:ok, pid} = DocServerEventOrderModule.start_link(assigns: %{test_process: self()})
      doc = server_doc(pid)

      # More events than the sink returns in one take.
      GenServer.call(
        pid,
        {Yex.Doc, :run,
         fn ->
           for i <- 1..2_500,
               do: Doc.transaction(doc, i, fn -> Array.push(Doc.get_array(doc, "array"), i) end)
         end}
      )

      for i <- 1..2_500, do: assert(next_report() == {:update_v1, i})
    end

    for failing <- [:raise, :bad_return] do
      test "left after a #{failing} in a handler are handled on termination, beyond a batch too" do
        {:ok, pid} = DocServerEventOrderModule.start(assigns: %{test_process: self()})
        ref = Process.monitor(pid)
        doc = server_doc(pid)

        # The failing event first, then more events than one of the buffer's takes returns.
        ExUnit.CaptureLog.capture_log(fn ->
          GenServer.call(
            pid,
            {Yex.Doc, :run,
             fn ->
               Doc.transaction(doc, unquote(failing), fn ->
                 Array.push(Doc.get_array(doc, "array"), 0)
               end)

               for i <- 1..2_500,
                   do:
                     Doc.transaction(doc, i, fn -> Array.push(Doc.get_array(doc, "array"), i) end)
             end}
          )

          assert_receive {:DOWN, ^ref, :process, ^pid, {%RuntimeError{}, _}}, 1_000
        end)

        assert_received {:update_v1, unquote(failing)}
        for i <- 1..2_500, do: assert_received({:update_v1, ^i})
        assert_received {:terminate, {%RuntimeError{}, _}}
      end
    end

    test "left when a handler stops the server are all dropped, beyond a batch too" do
      Process.flag(:trap_exit, true)
      {:ok, pid} = DocServerEventOrderModule.start_link(assigns: %{test_process: self()})
      doc = server_doc(pid)

      # More events after the stopping one than two of the sink's takes return.
      GenServer.call(
        pid,
        {Yex.Doc, :run,
         fn ->
           Doc.transaction(doc, :stop, fn -> Array.push(Doc.get_array(doc, "array"), 0) end)

           for i <- 1..3_000,
               do: Doc.transaction(doc, i, fn -> Array.push(Doc.get_array(doc, "array"), i) end)
         end}
      )

      assert_receive {:update_v1, :stop}
      assert_receive {:EXIT, ^pid, :normal}, 1_000
      assert_received {:terminate, :normal}
      refute_received {:update_v1, _}
    end

    test "a handler's timeout that is not one stops the server with a clear error" do
      {:ok, pid} = DocServerEventOrderModule.start(assigns: %{test_process: self()})
      ref = Process.monitor(pid)
      doc = server_doc(pid)

      ExUnit.CaptureLog.capture_log(fn ->
        Doc.transaction(doc, :bad_extra, fn -> Array.push(Doc.get_array(doc, "array"), 1) end)
        assert_receive {:DOWN, ^ref, :process, ^pid, {%RuntimeError{message: message}, _}}, 1_000
        assert message =~ "bad return from update_v1 handler: {:noreply,"
      end)
    end

    test "a handler's :hibernate applies" do
      {:ok, pid} = DocServerEventOrderModule.start_link(assigns: %{test_process: self()})
      doc = server_doc(pid)

      Doc.transaction(doc, :hibernate, fn -> Array.push(Doc.get_array(doc, "array"), 1) end)
      assert_receive {:update_v1, :hibernate}

      # Hibernating shows as erlang:hibernate/3, or gen_server:loop_hibernate/4 on OTP 28+.
      assert_eventually(fn ->
        Process.info(pid, :current_function) in [
          {:current_function, {:erlang, :hibernate, 3}},
          {:current_function, {:gen_server, :loop_hibernate, 4}}
        ]
      end)
    end

    test "a handler's bad return stops the server with a clear error" do
      {:ok, pid} = DocServerEventOrderModule.start(assigns: %{test_process: self()})
      ref = Process.monitor(pid)
      doc = server_doc(pid)

      ExUnit.CaptureLog.capture_log(fn ->
        Doc.transaction(doc, :bad_return, fn -> Array.push(Doc.get_array(doc, "array"), 1) end)
        # A crashing process formats its crash report before it exits: give it time.
        assert_receive {:DOWN, ^ref, :process, ^pid, {%RuntimeError{message: message}, _}}, 1_000
        assert message =~ "bad return from update_v1 handler: :not_a_result"
      end)
    end

    defp assert_eventually(fun, tries \\ 100) do
      cond do
        fun.() -> :ok
        tries == 0 -> flunk("condition never held")
        true -> Process.sleep(10) && assert_eventually(fun, tries - 1)
      end
    end

    test "of a module's own buffer reach the module's handle_info" do
      {:ok, pid} = DocServerEventOrderModule.start_link(assigns: %{test_process: self()})
      server_doc = server_doc(pid)
      buffer = GenServer.call(pid, {:own_buffer, server_doc})

      parent = Doc.new()
      Yex.Map.set(Doc.get_map(parent, "m"), "sub", server_doc)
      sub = Yex.Map.fetch!(Doc.get_map(parent, "m"), "sub")
      Doc.transaction(sub, :foreign, fn -> Array.push(Doc.get_array(sub, "array"), 1) end)

      # The worker handles its own buffer's events, and leaves the module's buffer to it.
      assert_receive {:update_v1, :foreign}
      assert_receive {:own_buffer, {:update_v1, _, :foreign, :own_buffer}}
      assert Yex.EventBuffer.size(buffer) == 0
    end

    test "keep the resources of their origin alive" do
      {:ok, pid} = DocServerEventOrderModule.start_link(assigns: %{test_process: self()})
      doc = server_doc(pid)

      GenServer.call(
        pid,
        {Yex.Doc, :run,
         fn ->
           # The origin's doc is referenced by nothing but the transaction's origin.
           Doc.transaction(doc, {:conn, Doc.new()}, fn ->
             Array.push(Doc.get_array(doc, "array"), 1)
             :erlang.garbage_collect()
           end)
         end}
      )

      sync(pid)
      assert_received {:update_v1, {:conn, _}}
      assert_received {:conn, :usable}
    end
  end

  defmodule DocServerAwarenessLifecycleModule do
    use Yex.DocServer

    @impl true
    def init(_arg, state), do: {:ok, state}

    @impl true
    def handle_awareness_update(awareness, event, origin, state) do
      send(
        state.assigns.test_process,
        {:awareness_update, event, origin, Yex.Awareness.get_states(awareness)}
      )

      {:noreply, state}
    end

    @impl true
    def handle_call({:monitor_pid, target}, _from, state) do
      ref = Process.monitor(target)
      {:reply, ref, state}
    end

    def handle_call({:remove_origin, origin}, _from, state) do
      Yex.DocServer.remove_awareness_by_origin(state, origin)
      {:reply, :ok, state}
    end

    @impl true
    def handle_info({:DOWN, ref, :process, pid, reason}, state) do
      send(state.assigns.test_process, {:user_down, ref, pid, reason})
      {:noreply, state}
    end

    def handle_info(_msg, state), do: {:noreply, state}
  end

  describe "awareness_throttle and monitor_awareness_origins on Yex.DocServer" do
    defp send_cursor(server, awareness, cursor, origin) do
      Yex.Awareness.set_local_state(awareness, %{"cursor" => cursor})
      {:ok, update} = Yex.Awareness.encode_update(awareness, [Yex.Awareness.client_id(awareness)])

      DocServerAwarenessLifecycleModule.process_message_v1(
        server,
        Sync.message_encode!({:awareness, update}),
        origin
      )
    end

    defp while_suspended(pid, fun) do
      :sys.suspend(pid)

      try do
        fun.()
      after
        :sys.resume(pid)
      end
    end

    test "awareness_throttle delivers the first update immediately and batches subsequent updates in the window" do
      {:ok, pid} =
        DocServerAwarenessLifecycleModule.start_link(
          assigns: %{test_process: self()},
          awareness_throttle: 100
        )

      {:ok, aw1} = Yex.Awareness.new(Doc.new())
      id1 = Yex.Awareness.client_id(aw1)

      while_suspended(pid, fn ->
        send_cursor(pid, aw1, "1", :client_a)
        send_cursor(pid, aw1, "2", :client_a)
        send_cursor(pid, aw1, "3", :client_a)
      end)

      # First update arrives immediately with its origin
      assert_receive {:awareness_update, %{added: [^id1]}, :client_a,
                      %{^id1 => %{"cursor" => "1"}}}

      # Remaining updates in the window are batched into a single callback preserving the single origin
      assert_receive {:awareness_update, %{updated: [^id1]}, :client_a,
                      %{^id1 => %{"cursor" => "3"}}},
                     500

      refute_receive {:awareness_update, _, _, _}, 50
    end

    test "awareness_throttle sets origin to nil when multiple origins update within the same window" do
      {:ok, pid} =
        DocServerAwarenessLifecycleModule.start_link(
          assigns: %{test_process: self()},
          awareness_throttle: 100
        )

      {:ok, aw1} = Yex.Awareness.new(Doc.new())
      {:ok, aw2} = Yex.Awareness.new(Doc.new())
      id1 = Yex.Awareness.client_id(aw1)
      id2 = Yex.Awareness.client_id(aw2)

      while_suspended(pid, fn ->
        send_cursor(pid, aw1, "1", :client_a)
        send_cursor(pid, aw1, "2", :client_a)
        send_cursor(pid, aw2, "a", :client_b)
      end)

      assert_receive {:awareness_update, %{added: [^id1]}, :client_a, _}
      assert_receive {:awareness_update, %{added: [^id2], updated: [^id1]}, nil, states}, 500
      assert states[id1] == %{"cursor" => "2"}
      assert states[id2] == %{"cursor" => "a"}
    end

    test "monitor_awareness_origins removes awareness when an origin pid exits and consumes the internal :DOWN" do
      {:ok, pid} =
        DocServerAwarenessLifecycleModule.start_link(
          assigns: %{test_process: self()},
          monitor_awareness_origins: true
        )

      test_pid = self()

      client =
        spawn(fn ->
          {:ok, aw} = Yex.Awareness.new(Doc.new())
          client_id = Yex.Awareness.client_id(aw)
          send_cursor(pid, aw, "active", self())
          send(test_pid, {:client_id, client_id})

          receive do
            :exit -> :ok
          end
        end)

      assert_receive {:client_id, client_id}

      assert_receive {:awareness_update, %{added: [^client_id]}, ^client,
                      %{^client_id => %{"cursor" => "active"}}}

      # Also monitor a separate process via the module itself to verify user :DOWN is not swallowed
      other =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      user_ref = GenServer.call(pid, {:monitor_pid, other})

      send(client, :exit)

      assert_receive {:awareness_update, %{removed: [^client_id]}, nil, states}, 500
      refute Map.has_key?(states, client_id)
      refute_received {:user_down, _, ^client, _}

      send(other, :stop)
      assert_receive {:user_down, ^user_ref, ^other, :normal}
    end

    test "remove_awareness_by_origin/2 cleans up tracked clients even after mixed-origin throttling" do
      {:ok, pid} =
        DocServerAwarenessLifecycleModule.start_link(
          assigns: %{test_process: self()},
          awareness_throttle: 100
        )

      {:ok, aw1} = Yex.Awareness.new(Doc.new())
      {:ok, aw2} = Yex.Awareness.new(Doc.new())
      id1 = Yex.Awareness.client_id(aw1)
      id2 = Yex.Awareness.client_id(aw2)

      while_suspended(pid, fn ->
        send_cursor(pid, aw1, "1", :client_a)
        send_cursor(pid, aw2, "2", :client_b)
      end)

      assert_receive {:awareness_update, %{added: [^id1]}, :client_a, _}
      assert_receive {:awareness_update, %{added: [^id2]}, :client_b, _}, 500

      :ok = GenServer.call(pid, {:remove_origin, :client_b})
      assert_receive {:awareness_update, %{removed: [^id2]}, nil, states}, 500
      assert Map.has_key?(states, id1)
      refute Map.has_key?(states, id2)
    end

    test "awareness_throttle does not collide with :none or :mixed origins" do
      {:ok, pid} =
        DocServerAwarenessLifecycleModule.start_link(
          assigns: %{test_process: self()},
          awareness_throttle: 100
        )

      {:ok, aw1} = Yex.Awareness.new(Doc.new())
      {:ok, aw2} = Yex.Awareness.new(Doc.new())
      id1 = Yex.Awareness.client_id(aw1)
      id2 = Yex.Awareness.client_id(aw2)

      while_suspended(pid, fn ->
        send_cursor(pid, aw1, "1", :none)
        send_cursor(pid, aw1, "2", :none)
      end)

      assert_receive {:awareness_update, %{added: [^id1]}, :none, _}
      assert_receive {:awareness_update, %{updated: [^id1]}, :none, _}, 500

      while_suspended(pid, fn ->
        send_cursor(pid, aw1, "3", :mixed)
        send_cursor(pid, aw1, "4", :mixed)
      end)

      assert_receive {:awareness_update, %{updated: [^id1]}, :mixed, _}
      assert_receive {:awareness_update, %{updated: [^id1]}, :mixed, _}, 500

      while_suspended(pid, fn ->
        send_cursor(pid, aw1, "5", :none)
        send_cursor(pid, aw1, "6", :none)
        send_cursor(pid, aw2, "a", :client_a)
      end)

      assert_receive {:awareness_update, %{updated: [^id1]}, :none, _}
      assert_receive {:awareness_update, %{added: [^id2], updated: [^id1]}, nil, _}, 500
    end

    test "remove_awareness_by_origin/2 still removes clients restored after a prior removal" do
      {:ok, pid} =
        DocServerAwarenessLifecycleModule.start_link(assigns: %{test_process: self()})

      {:ok, aw} = Yex.Awareness.new(Doc.new())
      id = Yex.Awareness.client_id(aw)

      send_cursor(pid, aw, "1", :client_a)
      assert_receive {:awareness_update, %{added: [^id]}, :client_a, _}

      :ok = GenServer.call(pid, {:remove_origin, :client_a})
      assert_receive {:awareness_update, %{removed: [^id]}, nil, states}, 500
      refute Map.has_key?(states, id)

      # Advance past the removal clock so yrs restores the client (emitting `updated`, not `added`)
      send_cursor(pid, aw, "2", :client_a)
      send_cursor(pid, aw, "3", :client_a)

      assert_receive {:awareness_update, %{updated: [^id]}, :client_a,
                      %{^id => %{"cursor" => "3"}}},
                     500

      :ok = GenServer.call(pid, {:remove_origin, :client_a})
      assert_receive {:awareness_update, %{removed: [^id]}, nil, states2}, 500
      refute Map.has_key?(states2, id)
    end
  end
end
