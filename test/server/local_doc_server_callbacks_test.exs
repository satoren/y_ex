defmodule Yex.LocalDocServerCallbacksTest do
  # What Yex.LocalDocServer passes on to and takes from the GenServer callbacks of its module.
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog
  alias Yex.{LocalAwareness, LocalDoc, LocalDocServer, LocalSync}

  @text LocalDoc.text("t")

  defmodule Bare do
    # none of the callbacks
    use Yex.LocalDocServer
  end

  defmodule NoAwareness do
    use Yex.LocalDocServer

    def handle_call({:run, fun}, _from, state), do: fun.(state)
  end

  # Runs the functions given at the start, or sent, as its callbacks
  defmodule Running do
    use Yex.LocalDocServer
    def init(arg, state), do: arg[:init].(%{state | assigns: Map.new(arg)})
    def handle_update_v1(_update, _origin, state), do: state.assigns.update.(state)
    def handle_awareness_update(_summary, _origin, state), do: {:noreply, state}
    def handle_call({:run, fun}, _from, state), do: fun.(state)
    def handle_cast({:run, fun}, state), do: fun.(state)

    def handle_info(:timeout, state) do
      send(state.assigns.test, :timed_out)
      {:noreply, state}
    end
  end

  defmodule Asking do
    use Yex.LocalDocServer
    def accept_update(_old, _new, _origin, _state), do: :maybe
  end

  defp start(module, opts \\ []) do
    defaults = [test: self(), init: &{:ok, &1}, update: &{:noreply, &1}]
    start_supervised!({module, Keyword.merge(defaults, opts)}, restart: :temporary)
  end

  defp append(state), do: LocalDocServer.update_doc(state, &insert/1)
  defp insert(doc), do: LocalDoc.Text.insert(doc, @text, 0, "a")

  defp sync_update do
    update = LocalDoc.new() |> insert() |> LocalDoc.encode_state_as_update!()
    LocalSync.encode!({:sync, {:sync_update, update}})
  end

  defp awareness_update do
    aw = 7 |> LocalAwareness.new() |> LocalAwareness.set_local_state(%{"name" => "a"})
    LocalSync.encode!({:awareness, LocalAwareness.encode_update(aw)})
  end

  test "a module without awareness callbacks keeps no awareness" do
    pid = start(NoAwareness)
    assert :ok = NoAwareness.process_message_v1(pid, awareness_update())
    assert {:ok, []} = NoAwareness.process_message_v1(pid, <<3>>)

    GenServer.call(
      pid,
      {:run,
       fn state ->
         assert LocalDocServer.awareness_states(state) == %{}
         assert LocalDocServer.remove_awareness_states(state, [7]) == state
         assert LocalDocServer.awareness_message(state) == nil
         {:reply, :ok, state}
       end}
    )

    # (step 1 is answered with the document's part only)
    step1 = LocalSync.encode!({:sync, {:sync_step1, <<0>>}})
    assert {:ok, [_step2, _step1]} = NoAwareness.process_message_v1(pid, step1)
  end

  test "a broken awareness update or step 1 is refused, and the server lives on" do
    pid = start(Running)

    assert capture_log(fn ->
             assert :ok = Running.process_message_v1(pid, <<1, 2, 5, 1>>)
             assert {:ok, [_]} = Running.process_message_v1(pid, <<3>>)
           end) =~ "Failed to apply update"

    assert {:error, _} = Running.process_message_v1(pid, <<0, 0, 5, 1>>)
    assert {:error, _} = Running.process_message_v1(pid, <<1, 5, 1>>)
    assert {:error, :unknown_message} = Running.process_message_v1(pid, <<9>>)
    assert Process.alive?(pid)
  end

  test "a message whose length is wrong is logged" do
    pid = start(Running)

    assert capture_log(fn ->
             assert :ok = Running.process_message_v1(pid, <<0, 2, 5, 1>>)
             assert {:ok, [_]} = Running.process_message_v1(pid, <<3>>)
           end) =~ "Failed to apply update"
  end

  describe "a module without the callback for" do
    setup do
      pid = start(Bare)
      %{pid: pid, ref: Process.monitor(pid)}
    end

    @tag :capture_log
    test "a call stops, as a GenServer does", %{pid: pid, ref: ref} do
      assert {{:bad_call, :what}, _} = catch_exit(GenServer.call(pid, :what))
      assert_receive {:DOWN, ^ref, _, _, {:bad_call, :what}}, 5_000
    end

    @tag :capture_log
    test "a cast stops, as a GenServer does", %{pid: pid, ref: ref} do
      GenServer.cast(pid, :what)
      assert_receive {:DOWN, ^ref, _, _, {:bad_cast, :what}}, 5_000
    end

    test "other messages ignores them, and takes updates", %{pid: pid} do
      send(pid, :what)
      assert :ok = Bare.process_message_v1(pid, sync_update())
      assert %{doc: doc} = :sys.get_state(pid)
      assert LocalDoc.Text.to_string(doc, @text) == "a"
    end
  end

  @tag :capture_log
  test "a bad return of accept_update/4 stops the server" do
    pid = start(Asking)
    ref = Process.monitor(pid)
    assert :ok = Asking.process_message_v1(pid, sync_update())
    assert_receive {:DOWN, ^ref, _, _, {%RuntimeError{message: message}, _}}, 5_000
    assert message =~ "bad return from accept_update/4: :maybe"
  end

  describe "a timeout" do
    test "given with a reply or by handle_cast/2 is set" do
      pid = start(Running)
      assert GenServer.call(pid, {:run, &{:reply, :hi, &1, 0}}) == :hi
      assert_receive :timed_out

      GenServer.cast(pid, {:run, &{:noreply, &1, 0}})
      assert_receive :timed_out
    end

    test "given by an event callback is set, whatever message caused it" do
      pid = start(Running, update: &{:noreply, &1, 0})
      assert :ok = Running.process_message_v1(pid, sync_update())
      assert_receive :timed_out

      assert GenServer.call(pid, {:run, &{:reply, :hi, append(&1)}}) == :hi
      assert_receive :timed_out
    end
  end

  describe "an event callback that stops the server" do
    test "in a call: the caller has its reply" do
      for reply <- [&{:reply, :hi, append(&1)}, &{:reply, :hi, append(&1), 1000}] do
        pid = start(Running, update: &{:stop, :normal, &1})
        ref = Process.monitor(pid)
        assert GenServer.call(pid, {:run, reply}) == :hi
        assert_receive {:DOWN, ^ref, _, _, :normal}, 5_000
        stop_supervised(Running)
      end
    end

    test "wins over a timeout" do
      pid = start(Running, update: &{:stop, :normal, &1})
      ref = Process.monitor(pid)
      GenServer.cast(pid, {:run, &{:noreply, append(&1), 1000}})
      assert_receive {:DOWN, ^ref, _, _, :normal}, 5_000
    end

    test "in init/2: the server does not start" do
      Process.flag(:trap_exit, true)

      for init <- [&{:ok, append(&1)}, &{:ok, append(&1), 1000}] do
        args = [init: init, update: &{:stop, :full, &1}]
        assert {:error, :full} = Running.start_link(args)
      end
    end
  end
end
