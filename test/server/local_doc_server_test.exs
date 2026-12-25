defmodule Yex.LocalDocServerTest do
  use ExUnit.Case, async: true
  alias Yex.{Awareness, Doc, LocalDoc, Sync, Text}

  defmodule Server do
    use Yex.LocalDocServer

    def init(arg, state), do: {:ok, Yex.LocalDocServer.State.assign(state, :test, arg[:test])}

    def handle_update_v1(update, origin, state) do
      send(state.assigns.test, {:update, update, origin})
      {:noreply, state}
    end

    def handle_awareness_update(summary, origin, state) do
      send(state.assigns.test, {:awareness_update, summary, origin})
      {:noreply, state}
    end

    def handle_awareness_change(summary, origin, state) do
      send(state.assigns.test, {:awareness_change, summary, origin})
      {:noreply, state}
    end

    def handle_call(:text, _from, state),
      do: {:reply, LocalDoc.Text.to_string(state.doc, LocalDoc.text("t")), state}

    def handle_call({:insert, s}, _from, state) do
      t = LocalDoc.text("t")
      fun = &LocalDoc.Text.insert(&1, t, LocalDoc.Text.length(&1, t), s)
      {:reply, :ok, Yex.LocalDocServer.update_doc(state, fun, :server)}
    end
  end

  defp start, do: start_supervised!({Server, [test: self()]})

  defp update_message(doc, fun) do
    {:ok, sv} = Yex.encode_state_vector(doc)
    fun.()
    {:ok, u} = Yex.encode_state_as_update(doc, sv)
    Sync.message_encode!({:sync, {:sync_update, u}})
  end

  test "applies a client's updates and hands each to handle_update_v1" do
    pid = start()
    client = Doc.new()
    text = Doc.get_text(client, "t")
    peer = Doc.new()

    for s <- ["a", "b", "c"] do
      msg = update_message(client, fn -> Text.insert(text, Text.length(text), s) end)
      assert :ok = Server.process_message_v1(pid, msg, :client)
      assert_receive {:update, update, :client}
      assert :ok = Yex.apply_update(peer, update)
    end

    assert GenServer.call(pid, :text) == "abc"
    assert Text.to_string(Doc.get_text(peer, "t")) == "abc"
  end

  test "sync step1 gets the diff, the server's state vector and the awareness" do
    pid = start()
    :ok = GenServer.call(pid, {:insert, "hello"})
    assert_receive {:update, _, :server}

    client = Doc.new()
    {:ok, sv} = Yex.encode_state_vector(client)
    step1 = Sync.message_encode!({:sync, {:sync_step1, sv}})
    assert {:ok, [step2, server_step1 | _]} = Server.process_message_v1(pid, step1)

    assert {:ok, {:sync, {:sync_step2, diff}}} = Sync.message_decode(step2)
    assert :ok = Yex.apply_update(client, diff)
    assert Text.to_string(Doc.get_text(client, "t")) == "hello"

    assert {:ok, {:sync, {:sync_step1, server_sv}}} = Sync.message_decode(server_step1)
    assert {:ok, ^server_sv} = Yex.encode_state_vector(client)

    # a step2 from the client is applied like an update
    Text.insert(Doc.get_text(client, "t"), 5, "!")
    {:ok, back} = Yex.encode_state_as_update(client, server_sv)

    assert :ok =
             Server.process_message_v1(pid, Sync.message_encode!({:sync, {:sync_step2, back}}))

    assert_receive {:update, _, nil}
    assert GenServer.call(pid, :text) == "hello!"
  end

  test "awareness messages update the server's awareness" do
    pid = start()
    {:ok, aw} = Awareness.new(Doc.with_options(%Doc.Options{client_id: 77}))
    Awareness.set_local_state(aw, %{"name" => "a"})
    {:ok, u} = Awareness.encode_update(aw, [77])
    msg = Sync.message_encode!({:awareness, u})

    assert :ok = Server.process_message_v1(pid, msg, :c)
    assert_receive {:awareness_change, %{added: [77], updated: [], removed: []}, :c}
    assert_receive {:awareness_update, %{added: [77], updated: [], removed: []}, :c}

    # the same clock again changes nothing
    assert :ok = Server.process_message_v1(pid, msg, :c)

    assert {:ok, [reply]} = Server.process_message_v1(pid, <<3>>)
    assert {:ok, {:awareness, states}} = Sync.message_decode(reply)
    {:ok, other} = Awareness.new(Doc.new())
    :ok = Awareness.apply_update(other, states)
    assert Awareness.get_states(other)[77] == %{"name" => "a"}
    refute_received {:awareness_update, _, _}
  end

  test "a broken update is logged and changes nothing" do
    pid = start()

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok = Server.process_message_v1(pid, <<0, 2, 3, 1, 2, 3>>)
        assert GenServer.call(pid, :text) == ""
      end)

    assert log =~ "Failed to apply update"
    refute_received {:update, _, _}
    assert {:error, _} = Server.process_message_v1(pid, <<0, 9>>)
  end
end
