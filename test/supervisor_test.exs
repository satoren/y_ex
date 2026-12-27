defmodule Yex.Pure.SupervisorTest do
  # (kills the process that all event buffers share)
  use ExUnit.Case, async: false
  alias Yex.{Doc, EventBuffer, Text}
  alias Yex.Pure.Supervisor, as: Shared

  test "events and subscriptions outlive the process that tends the buffers" do
    doc = Doc.new()
    text = Doc.get_text(doc, "text")
    buffer = EventBuffer.new()
    {:ok, _} = Doc.monitor_update(doc, buffer: buffer)
    Text.insert(text, 0, "a")

    pid = Process.whereis(Yex.Pure.EventBuffer)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, :killed}

    Text.insert(text, 1, "b")
    assert [{:update_v1, _, _, _}, {:update_v1, _, _, _}] = EventBuffer.take(buffer)

    # and the new one still notices when an owner exits
    new = restarted(pid)
    task = Task.async(fn -> EventBuffer.new() end)
    {id, _guard} = Task.await(task)
    :sys.get_state(new)
    wait_until(fn -> not :ets.member(:yex_pure_event_buffers, id) end)
  end

  test "starts once, however often and by however many it is asked for" do
    pid = Process.whereis(Shared)

    1..20
    |> Task.async_stream(fn _ -> Shared.ensure_started() end)
    |> Enum.each(&({:ok, :ok} = &1))

    assert Process.whereis(Shared) == pid
    assert {:ok, ^pid} = Yex.Application.start(:normal, [])
  end

  test "works without the application, after the process that needed it first is gone" do
    ExUnit.CaptureLog.capture_log(fn -> :ok = Application.stop(:y_ex) end)
    refute Process.whereis(Shared)
    owner = self()
    {_, ref} = spawn_monitor(fn -> send(owner, {:buffer, EventBuffer.new()}) end)
    assert_receive {:DOWN, ^ref, _, _, :normal}
    assert Process.whereis(Shared)

    doc = Doc.new()
    buffer = EventBuffer.new()
    {:ok, _} = Doc.monitor_update(doc, buffer: buffer)
    Text.insert(Doc.get_text(doc, "text"), 0, "a")
    assert [_] = EventBuffer.take(buffer)
  after
    {:ok, _} = Application.ensure_all_started(:y_ex)
  end

  defp restarted(old) do
    case Process.whereis(Yex.Pure.EventBuffer) do
      pid when pid in [nil, old] ->
        Process.sleep(5)
        restarted(old)

      pid ->
        pid
    end
  end

  defp wait_until(fun, tries \\ 200) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("did not happen")

      true ->
        Process.sleep(5)
        wait_until(fun, tries - 1)
    end
  end
end
