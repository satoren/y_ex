defmodule Yex.GuardTest do
  use ExUnit.Case, async: true

  alias Yex.Pure.Guard
  alias Yex.Pure.Guard.Polling

  # (it runs already where it is the one in use)
  setup_all do
    if Guard.implementation() != Polling, do: start_supervised!(Polling)
    :ok
  end

  test "is native where it is built" do
    native? = Application.get_env(:y_ex, :native_guard, true)
    assert Guard.implementation() == if(native?, do: Guard.Native, else: Polling)
  end

  for module <- Enum.uniq([Guard.implementation(), Polling]) do
    describe "#{inspect(module)}:" do
      @describetag guard: module

      test "sends its message, any term, when the process holding it is gone", %{guard: guard} do
        message = {:gone, make_ref(), "handle", %{a: [1.5]}}
        make(guard, message, fn _ -> :ok end)
        assert_receive ^message, 5_000
        refute_receive _, 20
      end

      test "a process that goes on lets go of it when it collects", %{guard: guard} do
        guard.new(self(), :gone)
        :erlang.garbage_collect()
        assert_receive :gone, 5_000
      end

      test "copies in a table, a mailbox, a closure or a persistent term keep it", %{
        guard: guard
      } do
        test = self()
        table = :ets.new(:guards, [:public])
        key = {__MODULE__, guard}
        kill = &Process.exit(&1, :kill)

        # {puts the guard somewhere, takes it away given what that returned}
        places = [
          {&(:ets.insert(table, {1, &1}) && nil), fn nil -> :ets.delete(table, 1) end},
          {&in_mailbox/1, kill},
          {&in_closure/1, kill},
          {&(:persistent_term.put(key, &1) && nil), fn nil -> :persistent_term.erase(key) end}
        ]

        for {keep, forget} <- places do
          make(guard, :gone, &send(test, {:kept, keep.(&1)}))
          assert_receive {:kept, where}
          quiet(guard)
          refute_received :gone
          forget.(where)
          assert_receive :gone, 5_000
        end
      end

      test "a guard of a dead process does nothing", %{guard: guard} do
        {pid, mon} = spawn_monitor(fn -> :ok end)
        assert_receive {:DOWN, ^mon, :process, ^pid, :normal}
        guard.new(pid, :gone)
        :erlang.garbage_collect()
        quiet(guard)
      end

      test "many at once are all noticed", %{guard: guard} do
        test = self()

        spawn(fn ->
          guards = for i <- 1..5_000, do: guard.new(test, {:gone, i})
          send(test, {:made, length(guards)})
        end)

        assert_receive {:made, 5_000}, 5_000
        for i <- 1..5_000, do: assert_receive({:gone, ^i}, 5_000)
      end
    end
  end

  # makes a guard in a process that is gone afterwards, and hands it to `keep`
  defp make(guard, message, keep) do
    test = self()
    {pid, mon} = spawn_monitor(fn -> keep.(guard.new(test, message)) end)
    assert_receive {:DOWN, ^mon, :process, ^pid, :normal}
  end

  defp in_mailbox(guard) do
    pid = spawn(fn -> Process.sleep(:infinity) end)
    send(pid, guard)
    pid
  end

  defp in_closure(guard) do
    spawn(fn ->
      receive do: (:never -> guard)
    end)
  end

  defp quiet(Polling), do: for(_ <- 1..3, do: Polling.sweep())
  defp quiet(_), do: Process.sleep(20)
end
