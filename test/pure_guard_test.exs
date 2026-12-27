defmodule Yex.PureGuardTest do
  use ExUnit.Case, async: true

  alias Yex.Pure.Native

  if Native.enabled?() do
    test "a guard sends its message when the last copy is gone" do
      me = self()
      msg = {:gone, make_ref(), "handle"}
      table = :ets.new(:guards, [:public])

      {pid, mon} = spawn_monitor(fn -> :ets.insert(table, {1, Native.guard_new(me, msg)}) end)
      assert_receive {:DOWN, ^mon, :process, ^pid, :normal}
      refute_receive ^msg, 50

      :ets.delete(table, 1)
      assert_receive ^msg
    end
  else
    test "there are no guards without the native code" do
      assert Native.guard_new(self(), :gone) == nil
    end
  end
end
