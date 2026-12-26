defmodule Yex.LocalAwarenessTest do
  use ExUnit.Case, async: true
  alias Yex.{Awareness, Doc, LocalAwareness}
  doctest LocalAwareness

  test "exchanges updates with Yex.Awareness" do
    doc = Doc.with_options(%Doc.Options{client_id: 10})
    {:ok, remote} = Awareness.new(doc)
    Awareness.set_local_state(remote, %{"cursor" => 3})

    local = LocalAwareness.new(20) |> LocalAwareness.set_local_state(%{"name" => "bo"})
    assert LocalAwareness.client_id(local) == 20
    assert LocalAwareness.get_local_state(local) == %{"name" => "bo"}

    {:ok, u} = Awareness.encode_update(remote)

    assert {:ok, local, %{change: %{added: [10]}, update: %{added: [10]}}} =
             LocalAwareness.apply_update(local, u)

    assert LocalAwareness.get_states(local) == %{10 => %{"cursor" => 3}, 20 => %{"name" => "bo"}}
    assert Enum.sort(LocalAwareness.get_client_ids(local)) == [10, 20]

    :ok = Awareness.apply_update(remote, LocalAwareness.encode_update(local, [20]))
    assert Awareness.get_states(remote)[20] == %{"name" => "bo"}

    # the same update again is no change; a renewal of an unchanged state is an update only
    assert {:ok, ^local, %{change: nil, update: nil}} = LocalAwareness.apply_update(local, u)
    Awareness.set_local_state(remote, %{"cursor" => 3})
    {:ok, u} = Awareness.encode_update(remote, [10])

    assert {:ok, local, %{change: nil, update: %{updated: [10]}}} =
             LocalAwareness.apply_update(local, u)

    # the local client leaving reaches the other side as a removal
    left = LocalAwareness.clean_local_state(local)
    assert LocalAwareness.get_local_state(left) == nil
    :ok = Awareness.apply_update(remote, LocalAwareness.encode_update(left, [20]))
    refute Map.has_key?(Awareness.get_states(remote), 20)
  end

  test "removes states that are there, and refuses what it cannot read" do
    {:ok, aw, _} =
      LocalAwareness.new(1)
      |> LocalAwareness.apply_update(
        LocalAwareness.new(2)
        |> LocalAwareness.set_local_state(%{})
        |> LocalAwareness.encode_update()
      )

    assert {aw, %{change: %{removed: [2]}, update: %{removed: [2]}}} =
             LocalAwareness.remove_states(aw, [2, 3])

    assert {^aw, %{change: nil, update: nil}} = LocalAwareness.remove_states(aw, [2])
    assert LocalAwareness.get_states(aw) == %{}
    assert {:error, _} = LocalAwareness.apply_update(aw, <<1, 2>>)
    assert_raise ArgumentError, ~r/not found/, fn -> LocalAwareness.encode_update(aw, [9]) end
  end
end
