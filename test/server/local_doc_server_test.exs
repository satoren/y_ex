defmodule Yex.LocalDocServerTest do
  use ExUnit.Case, async: true
  alias Yex.{Awareness, Doc, LocalDoc, LocalDocServer, Sync, Text}

  defmodule Server do
    use Yex.LocalDocServer
    alias Yex.LocalDocServer

    @text LocalDoc.text("t")

    def init(arg, state) do
      state = LocalDocServer.State.assign(state, test: arg[:test], log: [])

      state =
        if arg[:seed],
          do:
            LocalDocServer.update_doc(
              state,
              &LocalDoc.Text.insert(&1, @text, 0, arg[:seed]),
              :init
            ),
          else: state

      {:ok, state}
    end

    def handle_update_v1(update, origin, state) do
      send(state.assigns.test, {:update, update, origin, text(state)})
      state = LocalDocServer.State.assign(state, :log, [origin | state.assigns.log])

      cond do
        # an event changing the document again: its own event comes after this one
        String.ends_with?(text(state), "?") ->
          {:noreply, LocalDocServer.update_doc(state, &append(&1, "!"), :answer)}

        String.ends_with?(text(state), "stop") ->
          {:stop, :normal, state}

        true ->
          {:noreply, state}
      end
    end

    def handle_awareness_update(summary, origin, state) do
      send(state.assigns.test, {:awareness_update, summary, origin})
      {:noreply, state}
    end

    def handle_awareness_change(summary, origin, state) do
      send(state.assigns.test, {:awareness_change, summary, origin})
      {:noreply, state}
    end

    def handle_info({:append, s}, state),
      do: {:noreply, LocalDocServer.update_doc(state, &append(&1, s), :info)}

    def handle_info({:leave, clients}, state),
      do: {:noreply, LocalDocServer.remove_awareness_states(state, clients, :left)}

    def handle_call(:text, _from, state), do: {:reply, text(state), state}
    def handle_call(:log, _from, state), do: {:reply, Enum.reverse(state.assigns.log), state}

    def handle_call(:client_id, _from, state),
      do: {:reply, LocalDoc.client_id(state.doc), state}

    def handle_call(:awareness, _from, state),
      do: {:reply, LocalDocServer.awareness_states(state), state}

    def handle_call({:insert, s}, _from, state),
      do: {:reply, :ok, LocalDocServer.update_doc(state, &append(&1, s), :server)}

    def terminate(reason, state), do: send(state.assigns.test, {:terminated, reason})

    defp text(state), do: LocalDoc.Text.to_string(state.doc, @text)
    defp append(doc, s), do: LocalDoc.Text.insert(doc, @text, LocalDoc.Text.length(doc, @text), s)
  end

  defmodule Guarded do
    # sees the document before and after each change, and refuses clients' settings edits
    use Yex.LocalDocServer
    alias Yex.LocalDocServer

    @text LocalDoc.text("t")
    @settings LocalDoc.map("settings")

    def init(arg, state), do: {:ok, LocalDocServer.State.assign(state, :test, arg[:test])}

    def handle_update_v1(_update, origin, state) do
      send(state.assigns.test, {:update, origin})
      {:noreply, state}
    end

    def handle_doc_change(old, origin, state) do
      send(state.assigns.test, {:change, origin, LocalDoc.changes(old, state.doc, @text)})
      {:noreply, state}
    end

    def accept_update(old, new, origin, state) do
      send(state.assigns.test, {:asked, origin, old == state.doc})

      if origin != :admin and LocalDoc.changes_deep(old, new, @settings),
        do: {:reject, :read_only, state},
        else: {:accept, state}
    end

    def handle_call(:json, _from, state),
      do:
        {:reply, {LocalDoc.to_json(state.doc, @text), LocalDoc.to_json(state.doc, @settings)},
         state}

    def handle_call({:set, k}, _from, state),
      do:
        {:reply, :ok,
         LocalDocServer.update_doc(state, &LocalDoc.Map.set(&1, @settings, k, "v"), :server)}
  end

  defp start(opts \\ []), do: start_supervised!({Server, [test: self()] ++ opts})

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
      assert_receive {:update, update, :client, _}
      assert :ok = Yex.apply_update(peer, update)
    end

    assert GenServer.call(pid, :text) == "abc"
    assert Text.to_string(Doc.get_text(peer, "t")) == "abc"
  end

  test "a callback can change the document: its event follows, and is broadcast too" do
    pid = start()
    client = Doc.new()
    text = Doc.get_text(client, "t")
    msg = update_message(client, fn -> Text.insert(text, 0, "why?") end)
    assert :ok = Server.process_message_v1(pid, msg, :client)

    # the client's event is handled first, seeing the text before the answer
    assert_receive {:update, u1, :client, "why?"}
    assert_receive {:update, u2, :answer, "why?!"}
    assert GenServer.call(pid, :log) == [:client, :answer]

    peer = Doc.new()
    :ok = Yex.apply_update(peer, u1)
    :ok = Yex.apply_update(peer, u2)
    assert Text.to_string(Doc.get_text(peer, "t")) == "why?!"
  end

  test "the document can change in init, handle_info and handle_call" do
    pid = start(seed: "a")
    assert_receive {:update, _, :init, "a"}

    send(pid, {:append, "b"})
    assert_receive {:update, _, :info, "ab"}

    assert :ok = GenServer.call(pid, {:insert, "c?"})
    assert_receive {:update, _, :server, "abc?"}
    assert_receive {:update, _, :answer, "abc?!"}
    assert GenServer.call(pid, :text) == "abc?!"
  end

  test "a callback stopping the server drops the events left" do
    pid = start()
    ref = Process.monitor(pid)
    client = Doc.new()
    text = Doc.get_text(client, "t")
    msg = update_message(client, fn -> Text.insert(text, 0, "stop") end)
    assert :ok = Server.process_message_v1(pid, msg, :client)
    assert_receive {:update, _, :client, "stop"}
    assert_receive {:terminated, :normal}
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
  end

  test "sync step1 gets the diff, the server's state vector and the awareness" do
    pid = start()
    :ok = GenServer.call(pid, {:insert, "hello"})
    assert_receive {:update, _, :server, _}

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
    msg = Sync.message_encode!({:sync, {:sync_step2, back}})
    assert :ok = Server.process_message_v1(pid, msg)
    assert_receive {:update, _, nil, "hello!"}
  end

  test "awareness messages update the server's awareness, and states can be removed" do
    pid = start()
    {:ok, aw} = Awareness.new(Doc.with_options(%Doc.Options{client_id: 77}))
    Awareness.set_local_state(aw, %{"name" => "a"})
    {:ok, u} = Awareness.encode_update(aw, [77])
    msg = Sync.message_encode!({:awareness, u})

    assert :ok = Server.process_message_v1(pid, msg, :c)
    assert_receive {:awareness_change, %{added: [77], updated: [], removed: []}, :c}
    assert_receive {:awareness_update, %{added: [77], updated: [], removed: []}, :c}
    assert GenServer.call(pid, :awareness) == %{77 => %{"name" => "a"}}

    # the same clock again changes nothing
    assert :ok = Server.process_message_v1(pid, msg, :c)

    assert {:ok, [reply]} = Server.process_message_v1(pid, <<3>>)
    assert {:ok, {:awareness, states}} = Sync.message_decode(reply)
    {:ok, other} = Awareness.new(Doc.new())
    :ok = Awareness.apply_update(other, states)
    assert Awareness.get_states(other)[77] == %{"name" => "a"}
    refute_received {:awareness_update, _, _}

    send(pid, {:leave, [77, 78]})
    assert_receive {:awareness_change, %{added: [], updated: [], removed: [77]}, :left}
    assert_receive {:awareness_update, %{added: [], updated: [], removed: [77]}, :left}
    assert GenServer.call(pid, :awareness) == %{}
  end

  defp hibernates?(server) do
    {:current_function, {_, name, _}} = Process.info(server, :current_function)
    name in [:hibernate, :loop_hibernate]
  end

  defp wait_until_hibernating(server, tries \\ 500) do
    cond do
      hibernates?(server) -> :ok
      tries == 0 -> flunk("does not hibernate")
      true -> Process.sleep(10) && wait_until_hibernating(server, tries - 1)
    end
  end

  test "hibernates when idle, and goes on after that" do
    seed = String.duplicate("a", 100)

    for start <- [&Server.start_link/2, &Server.start/2] do
      {:ok, server} = start.([test: self(), seed: seed], hibernate_after: 20)
      wait_until_hibernating(server)

      {:ok, update} =
        LocalDoc.new()
        |> LocalDoc.Text.insert(LocalDoc.text("t"), 0, "b")
        |> LocalDoc.encode_state_as_update()

      assert :ok =
               Server.process_message_v1(server, Yex.Pure.Protocol.sync_update(update), :client)

      assert_receive {:update, _, :client, text}
      assert String.length(text) == 101
      wait_until_hibernating(server)
      GenServer.stop(server)
    end
  end

  test "hibernates after 5 seconds unless told otherwise" do
    {:ok, default} = Server.start_link(test: self())
    {:ok, never} = Server.start_link([test: self()], hibernate_after: :infinity)
    wait_until_hibernating(default, 800)
    refute hibernates?(never)
  end

  test "takes Yex.Doc.Options or LocalDoc options" do
    assert GenServer.call(start(doc_option: %Doc.Options{client_id: 5}), :client_id) == 5

    pid = start_supervised!({Server, [test: self(), doc_option: [client_id: 6]]}, id: :other)
    assert GenServer.call(pid, :client_id) == 6
  end

  test "a broken update is logged and changes nothing" do
    pid = start()

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok = Server.process_message_v1(pid, <<0, 2, 3, 1, 2, 3>>)
        assert GenServer.call(pid, :text) == ""
      end)

    assert log =~ "Failed to apply update"
    refute_received {:update, _, _, _}
    assert {:error, _} = Server.process_message_v1(pid, <<0, 9>>)
    _ = LocalDocServer
  end

  test "callbacks see the document before a change, and may refuse a client's update" do
    pid = start_supervised!({Guarded, [test: self()]}, id: :guarded)
    client = Doc.new()
    text = Doc.get_text(client, "t")
    settings = Doc.get_map(client, "settings")

    msg = update_message(client, fn -> Text.insert(text, 0, "hi") end)
    assert :ok = Guarded.process_message_v1(pid, msg, :client)
    assert_receive {:asked, :client, true}
    assert_receive {:update, :client}
    assert_receive {:change, :client, %Yex.TextEvent{delta: [%{insert: "hi"}]}}

    # refused: nothing changes and no other callback runs
    msg = update_message(client, fn -> Yex.Map.set(settings, "k", "v") end)
    assert :ok = Guarded.process_message_v1(pid, msg, :client)
    assert_receive {:asked, :client, true}
    assert GenServer.call(pid, :json) == {"hi", %{}}
    refute_received {:update, _}
    refute_received {:change, _, _}

    # the same update from an admin is taken; the text did not change in it
    assert :ok = Guarded.process_message_v1(pid, msg, :admin)
    assert_receive {:update, :admin}
    assert_receive {:change, :admin, nil}
    assert GenServer.call(pid, :json) == {"hi", %{"k" => "v"}}

    # the module's own changes are not asked about
    assert :ok = GenServer.call(pid, {:set, "j"})
    assert_receive {:change, :server, nil}
    refute_received {:asked, :server, _}
  end
end
