defmodule Yex.DocServerResultsTest do
  # What Yex.DocServer does with each result that a callback of its module can give.
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog
  alias Yex.{Array, Doc, Sync}

  # Runs the functions given at the start, or sent, as its callbacks
  defmodule Running do
    use Yex.DocServer
    def init(arg, state), do: arg[:assigns].init.(state)
    def handle_update_v1(_doc, _update, origin, state), do: state.assigns.update.(origin, state)
    def handle_call({:run, fun}, _from, state), do: fun.(state)
    def handle_cast({:run, fun}, state), do: fun.(state)

    def handle_info(:timeout, state) do
      send(state.assigns.test, :timed_out)
      {:noreply, state}
    end

    def terminate(reason, state) do
      send(state.assigns.test, {:terminate, reason, state.assigns[:mark]})
    end
  end

  defp start(opts \\ []) do
    defaults = [
      test: self(),
      init: &{:ok, &1},
      update: fn _origin, state -> {:noreply, state} end
    ]

    with {:ok, pid} <- Running.start(assigns: Map.new(Keyword.merge(defaults, opts))) do
      on_exit(fn -> Process.exit(pid, :kill) end)
      {:ok, pid}
    end
  end

  defp push(state, origin) do
    Doc.transaction(state.doc, origin, fn -> Array.push(Doc.get_array(state.doc, "a"), 1) end)
  end

  describe "init/2" do
    test "can give a timeout" do
      {:ok, _pid} = start(init: &{:ok, &1, 0})
      assert_receive :timed_out, 1_000
    end

    test "can refuse to start" do
      assert start(init: fn _ -> :ignore end) == :ignore
      assert start(init: fn _ -> {:stop, :no} end) == {:error, :no}
    end
  end

  describe "a callback" do
    test "can give a timeout with its reply or without one" do
      {:ok, pid} = start()
      assert GenServer.call(pid, {:run, &{:reply, :hi, &1, 0}}) == :hi
      assert_receive :timed_out, 1_000
      GenServer.cast(pid, {:run, &{:noreply, &1, 0}})
      assert_receive :timed_out, 1_000
    end

    test "stops the server with a result that is none" do
      {:ok, pid} = start()
      ref = Process.monitor(pid)

      assert capture_log(fn ->
               catch_exit(GenServer.call(pid, {:run, fn _ -> :nonsense end}))
               assert_receive {:DOWN, ^ref, :process, ^pid, {:bad_return_value, :nonsense}}, 1_000
             end) =~ "bad return value"
    end
  end

  test "an update too large for a normal scheduler is applied" do
    {:ok, pid} = start()
    source = Doc.new()
    big = String.duplicate("a", 20_000)
    Array.push(Doc.get_array(source, "a"), big)
    {:ok, update} = Yex.encode_state_as_update(source)
    {:ok, message} = Sync.message_encode({:sync, {:sync_update, update}})
    assert :ok = Running.process_message_v1(pid, message)
    read = &{:reply, Array.to_list(Doc.get_array(&1.doc, "a")), &1}
    assert GenServer.call(pid, {:run, read}) == [big]
  end

  describe "the handler of a change the server stops after" do
    # changes the document as 1, 2 and 3, then stops
    defp stop_after_changes(update) do
      {:ok, pid} = start(update: update)
      ref = Process.monitor(pid)

      changes = fn state ->
        for origin <- 1..3, do: push(state, origin)
        {:stop, :shutdown, :bye, state}
      end

      log =
        capture_log(fn ->
          assert GenServer.call(pid, {:run, changes}) == :bye
          assert_receive {:DOWN, ^ref, :process, ^pid, :shutdown}, 1_000
        end)

      assert_received {:terminate, :shutdown, mark}
      {mark, log}
    end

    defp mark(state, origin), do: Yex.DocServer.State.assign(state, :mark, origin)

    test "can give a timeout, which does nothing" do
      assert {3, _} = stop_after_changes(&{:noreply, mark(&2, &1), 1_000})
    end

    test "can stop it: the changes after it are dropped" do
      handler = fn
        2, state -> {:stop, :other, mark(state, 2)}
        origin, state -> {:noreply, mark(state, origin)}
      end

      assert {2, _} = stop_after_changes(handler)
    end

    test "gives a result that is none: it is logged and the next change handled" do
      handler = fn
        2, _state -> :nonsense
        origin, state -> {:noreply, mark(state, origin)}
      end

      assert {3, log} = stop_after_changes(handler)
      assert log =~ "bad return from update_v1 handler: :nonsense"
    end
  end
end
