defmodule Yex.LocalDocServerEventsTest do
  # What Yex.LocalDocServer does with updates that come early, are refused or make a
  # callback change the document or fail.
  use ExUnit.Case, async: true
  alias Yex.{LocalDoc, LocalDocServer, LocalSharedDoc, LocalSync}

  @text LocalDoc.text("t")
  @settings LocalDoc.map("settings")

  # Runs the functions given at the start as its callbacks
  defmodule Plain do
    use Yex.LocalDocServer
    def init(arg, state), do: {:ok, %{state | assigns: Map.new(arg[:callbacks])}}

    def handle_update_v1(update, origin, state),
      do: state.assigns.update.(update, origin, state)

    def handle_doc_change(old, origin, state), do: state.assigns.change.(old, origin, state)
    def handle_call({:run, fun}, _from, state), do: fun.(state)
    def terminate(reason, state), do: state.assigns.terminate.(reason, state)
  end

  defmodule Asking do
    use Yex.LocalDocServer
    def init(arg, state), do: {:ok, %{state | assigns: Map.new(arg[:callbacks])}}

    def handle_update_v1(update, origin, state),
      do: state.assigns.update.(update, origin, state)

    def accept_update(old, new, origin, state), do: state.assigns.accept.(old, new, origin, state)
    def handle_call({:run, fun}, _from, state), do: fun.(state)
  end

  defp callbacks(own) do
    Map.merge(
      %{
        update: fn _, _, state -> {:noreply, state} end,
        change: fn _, _, state -> {:noreply, state} end,
        terminate: fn _, _ -> :ok end
      },
      Map.new(own)
    )
  end

  defp start(module, own),
    do: start_supervised!({module, callbacks: callbacks(own)}, restart: :temporary)

  defp doc(pid), do: GenServer.call(pid, {:run, &{:reply, &1.doc, &1}})
  defp string(pid), do: LocalDoc.Text.to_string(doc(pid), @text)

  defp update_doc(pid, fun, origin \\ :server) do
    GenServer.call(
      pid,
      {:run, &{:reply, :ok, LocalDocServer.update_doc(&1, fun, origin)}}
    )
  end

  defp send_update(module, pid, update, origin \\ nil) do
    message = LocalSync.encode!({:sync, {:sync_update, update}})
    assert :ok = module.process_message_v1(pid, message, origin)
  end

  defp insert(doc, string),
    do: LocalDoc.Text.insert(doc, @text, LocalDoc.Text.length(doc, @text), string)

  # the updates of a client typing each of the strings
  defp typed(doc \\ LocalDoc.new(client_id: 1), strings) do
    {updates, _doc} =
      Enum.map_reduce(strings, doc, fn s, doc ->
        new = insert(doc, s)
        {LocalDoc.diff(doc, new), new}
      end)

    updates
  end

  # an admin sets a setting to "v"; a user knew beforehand where that would be written
  defp admin_and_attack do
    admin = LocalDoc.new(client_id: 9)
    set = LocalDoc.Map.set(admin, @settings, "k", "v")
    deletion = LocalDoc.diff(set, LocalDoc.Map.delete(set, @settings, "k"))
    {LocalDoc.diff(admin, set), deletion}
  end

  defp only_admins(old, new, origin, state) do
    if origin != :admin and LocalDoc.changes_deep(old, new, @settings),
      do: {:reject, :read_only, state},
      else: {:accept, state}
  end

  describe "an update that comes before one it builds on" do
    test "waits for it, whether or not the server asks" do
      test = self()

      update = fn update, _, state ->
        send(test, {:update, update})
        {:noreply, state}
      end

      accept = fn _, _, _, state -> {:accept, state} end

      for module <- [Plain, Asking] do
        pid = start(module, update: update, accept: accept)
        [a, b, c] = typed(["a", "b", "c"])

        send_update(module, pid, c)
        send_update(module, pid, b)
        assert string(pid) == ""
        refute_received {:update, _}

        send_update(module, pid, a)
        assert string(pid) == "abc"

        # and others get all of it
        peer =
          Enum.reduce(received_updates(), LocalDoc.new(), fn update, peer ->
            {:ok, peer} = LocalDoc.apply_update(peer, update)
            peer
          end)

        assert LocalDoc.Text.to_string(peer, @text) == "abc"
        stop_supervised!(module)
      end
    end

    test "waits in a LocalSharedDoc too" do
      {:ok, pid} = LocalSharedDoc.start_link(doc_name: "early")
      :ok = LocalSharedDoc.observe(pid)
      [a, b] = typed(["a", "b"])

      for update <- [b, a],
          do:
            :ok =
              LocalSharedDoc.send_yjs_message(
                pid,
                LocalSync.encode!({:sync, {:sync_update, update}})
              )

      assert LocalSharedDoc.read(pid, &LocalDoc.Text.to_string(&1, @text)) == "ab"
    end

    test "is held once however often it is sent" do
      [_, b, c] = typed(["a", "b", "c"])

      doc =
        Enum.reduce(1..5, LocalDoc.new(), fn _, doc ->
          {:ok, doc} = LocalDoc.apply_update(doc, c)
          {:ok, doc} = LocalDoc.apply_update(doc, b)
          doc
        end)

      assert [%{len: 1}, %{len: 1}] = doc.store.pending[1]
    end

    defp received_updates do
      receive do
        {:update, update} -> [update | received_updates()]
      after
        0 -> []
      end
    end
  end

  @tag :capture_log
  test "a broken update changes nothing in a server that asks" do
    pid = start(Asking, accept: fn _, _, _, _ -> raise "not asked" end)
    send_update(Asking, pid, <<1, 2, 3>>)
    assert string(pid) == ""
  end

  describe "accept_update/4" do
    test "is asked about a deletion that waited, with the origin that sent it" do
      pid = start(Asking, accept: &only_admins/4)
      {set, deletion} = admin_and_attack()
      # hidden in a harmless edit
      {:ok, attack} = LocalDoc.Update.merge([hd(typed(["hi"])), deletion])

      send_update(Asking, pid, attack, :user)
      assert string(pid) == "hi"
      send_update(Asking, pid, set, :admin)
      assert LocalDoc.to_json(doc(pid), @settings) == %{"k" => "v"}

      # an admin may send the same
      send_update(Asking, pid, deletion, :admin)
      assert LocalDoc.to_json(doc(pid), @settings) == %{}
    end

    test "is asked about an edit that waited for another's" do
      pid = start(Asking, accept: &only_admins/4)
      {set, _} = admin_and_attack()
      {:ok, theirs} = LocalDoc.apply_update(LocalDoc.new(client_id: 5), set)
      edit = LocalDoc.diff(theirs, LocalDoc.Map.set(theirs, @settings, "k", "bad"))

      send_update(Asking, pid, edit, :user)
      send_update(Asking, pid, set, :admin)
      assert LocalDoc.to_json(doc(pid), @settings) == %{"k" => "v"}
    end

    test "is asked about what waited for the module's own change" do
      pid = start(Asking, accept: &only_admins/4)
      client_id = LocalDoc.client_id(doc(pid))

      twin = LocalDoc.new(client_id: client_id)
      set = LocalDoc.Map.set(twin, @settings, "k", "v")
      deletion = LocalDoc.diff(set, LocalDoc.Map.delete(set, @settings, "k"))

      send_update(Asking, pid, deletion, :user)
      update_doc(pid, &LocalDoc.Map.set(&1, @settings, "k", "v"))
      assert LocalDoc.to_json(doc(pid), @settings) == %{"k" => "v"}
    end

    test "what the module's own document waits for goes in without asking" do
      test = self()
      [a, b] = typed(["a", "b"])

      accept = fn _, new, origin, state ->
        send(test, {:asked, origin, LocalDoc.Text.to_string(new, @text)})
        {:accept, state}
      end

      pid = start(Asking, accept: accept)

      update_doc(pid, fn doc ->
        {:ok, doc} = LocalDoc.apply_update(doc, b)
        doc
      end)

      assert LocalDoc.pending_update(doc(pid))
      send_update(Asking, pid, a, :client)
      assert string(pid) == "ab"
      assert LocalDoc.pending_update(doc(pid)) == nil
      assert_received {:asked, :client, "a"}
      refute_received {:asked, _, _}
    end

    test "can change the document: both changes stay" do
      test = self()

      accept = fn _, _, _, state ->
        {:accept, LocalDocServer.update_doc(state, &insert(&1, "[seen]"), :module)}
      end

      update = fn update, origin, state ->
        send(test, {origin, update})
        {:noreply, state}
      end

      pid = start(Asking, accept: accept, update: update)
      send_update(Asking, pid, hd(typed(["hi"])), :client)
      text = string(pid)
      assert text in ["hi[seen]", "[seen]hi"]

      # who gets the updates sees the same
      assert_received {:module, one}
      assert_received {:client, two}
      {:ok, peer} = LocalDoc.apply_update(LocalDoc.new(), one)
      {:ok, peer} = LocalDoc.apply_update(peer, two)
      assert LocalDoc.Text.to_string(peer, @text) == text
    end
  end

  test "handle_doc_change/3 sees each change once when a callback changed the document" do
    test = self()

    update = fn _update, origin, state ->
      send(test, {:update, origin})

      if origin == :client,
        do: {:noreply, LocalDocServer.update_doc(state, &insert(&1, "!"), :answer)},
        else: {:noreply, state}
    end

    change = fn old, origin, state ->
      texts = {LocalDoc.Text.to_string(old, @text), LocalDoc.Text.to_string(state.doc, @text)}
      send(test, {:change, origin, texts})

      if origin == :client,
        do: {:noreply, LocalDocServer.update_doc(state, &insert(&1, "?"), :late)},
        else: {:noreply, state}
    end

    pid = start(Plain, update: update, change: change)
    send_update(Plain, pid, hd(typed(["hi"])), :client)
    assert string(pid) == "hi!?"

    assert {:messages,
            [
              {:update, :client},
              {:update, :answer},
              {:change, :client, {"", "hi!"}},
              {:update, :late},
              {:change, :late, {"hi!", "hi!?"}}
            ]} = Process.info(self(), :messages)
  end

  describe "a callback that fails" do
    @describetag :capture_log
    # A failing server writes its crash report before it exits. The first one also loads the
    # code for that, which can take over a second on a busy machine.
    @crash_timeout 10_000

    test "stops the server, and terminate/2 gets the document with the change" do
      test = self()

      terminate = fn reason, state ->
        send(test, {:terminated, reason, LocalDoc.Text.to_string(state.doc, @text)})
      end

      for {fail, check} <- [
            {fn -> raise "boom" end, &match?({%RuntimeError{message: "boom"}, [_ | _]}, &1)},
            {fn -> exit(:gone) end, &(&1 == :gone)},
            {fn -> throw(:up) end, &match?({{:nocatch, :up}, [_ | _]}, &1)},
            {fn -> :nonsense end, &match?({%RuntimeError{}, [_ | _]}, &1)}
          ] do
        pid = start(Plain, update: fn _, _, _ -> fail.() end, terminate: terminate)
        ref = Process.monitor(pid)
        send_update(Plain, pid, hd(typed(["hi"])))
        assert_receive {:DOWN, ^ref, :process, ^pid, reason}, @crash_timeout
        assert check.(reason)
        assert_received {:terminated, ^reason, "hi"}
        stop_supervised(Plain)
      end
    end

    test "a change that update_doc/3 of a LocalSharedDoc said :ok to reaches unbind/3" do
      defmodule FailingPersistence do
        @behaviour Yex.LocalSharedDoc.Persistence
        def bind(test, _name, doc), do: {doc, test}
        def update_v1(_test, _update, _name, _doc), do: raise("disk full")

        def unbind(test, _name, doc),
          do: send(test, {:unbind, LocalDoc.Text.to_string(doc, LocalDoc.text("t"))})
      end

      {:ok, pid} =
        LocalSharedDoc.start(doc_name: "failing", persistence: {FailingPersistence, self()})

      ref = Process.monitor(pid)
      assert LocalSharedDoc.update_doc(pid, &insert(&1, "hi")) == :ok

      assert_receive {:DOWN, ^ref, :process, ^pid, {%RuntimeError{message: "disk full"}, _}},
                     @crash_timeout

      assert_received {:unbind, "hi"}
    end
  end

  test "the options of use go to child_spec/1" do
    defmodule Temporary do
      use Yex.LocalDocServer, restart: :temporary, id: :mine, shutdown: 1_000
    end

    assert %{
             id: :mine,
             restart: :temporary,
             shutdown: 1_000,
             start: {Temporary, :start_link, [[]]}
           } =
             Temporary.child_spec([])

    assert Plain.child_spec([]) == %{id: Plain, start: {Plain, :start_link, [[]]}}
  end
end
