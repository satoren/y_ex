defmodule Yex.LocalDocMiscTest do
  # Functions and refusals of Yex.LocalDoc that the other tests do not get to.
  use ExUnit.Case, async: true
  import Yex.LocalDoc, only: [is_shared_type: 1]
  alias Yex.{Awareness, Doc, LocalAwareness, LocalDoc}

  @t LocalDoc.text("t")
  @m LocalDoc.map("m")

  describe "Map" do
    test "keys/2, size/2 and clear/2" do
      doc = LocalDoc.new() |> LocalDoc.Map.set(@m, "a", 1) |> LocalDoc.Map.set(@m, "b", 2)
      assert Enum.sort(LocalDoc.Map.keys(doc, @m)) == ["a", "b"]
      assert LocalDoc.Map.size(doc, @m) == 2

      doc = LocalDoc.Map.delete(doc, @m, "a")
      assert LocalDoc.Map.keys(doc, @m) == ["b"]
      assert LocalDoc.Map.size(doc, @m) == 1

      doc = doc |> LocalDoc.Map.set(@m, "c", 3) |> LocalDoc.Map.clear(@m)
      assert LocalDoc.Map.keys(doc, @m) == []
      assert LocalDoc.Map.size(doc, @m) == 0
      assert LocalDoc.Map.to_map(doc, @m) == %{}
    end
  end

  test "is_shared_type/1" do
    assert is_shared_type(@t) and is_shared_type(@m)
    refute is_shared_type(%{}) or is_shared_type("t") or is_shared_type(LocalDoc.new())
  end

  describe "new/1" do
    test "takes a collection id" do
      assert LocalDoc.new(collection_id: "c").store.collection_id == "c"
      assert LocalDoc.new(collection_id: nil).store.collection_id == nil
    end

    test "refuses bad options" do
      for client_id <- [-1, 9_007_199_254_740_992, "1"] do
        assert_raise ArgumentError, ~r/client id/, fn -> LocalDoc.new(client_id: client_id) end
      end

      for bad <- [collection_id: 1, guid: <<255>>, offset_kind: :utf8, skip_gc: nil] do
        assert_raise ArgumentError, ~r/invalid value/, fn -> LocalDoc.new([bad]) end
      end
    end
  end

  test "a malformed name of a type is refused" do
    for id <- [{:root, <<255>>}, {:nested, -1, 0}, {:nested, 1, 4_294_967_296}, :t] do
      assert_raise ArgumentError, fn ->
        LocalDoc.Text.insert(LocalDoc.new(), %LocalDoc.Text{id: id}, 0, "a")
      end
    end
  end

  describe "force_gc/1" do
    test "drops deleted content, which a snapshot could read before" do
      doc =
        LocalDoc.new(skip_gc: true)
        |> LocalDoc.Text.insert(@t, 0, "secret text")
        |> LocalDoc.Text.delete(@t, 0, 7)

      assert LocalDoc.encode_state_as_update!(doc) =~ "secret"
      gced = LocalDoc.force_gc(doc)
      refute LocalDoc.encode_state_as_update!(gced) =~ "secret"
      assert LocalDoc.Text.to_string(gced, @t) == "text"
      assert LocalDoc.encode_state_vector(gced) == LocalDoc.encode_state_vector(doc)
    end
  end

  test "encode_state_from_snapshot/3 needs a skip_gc document" do
    doc = LocalDoc.new() |> LocalDoc.Text.insert(@t, 0, "a")

    assert {:error, {:encoding_exception, message}} =
             LocalDoc.encode_state_from_snapshot(doc, LocalDoc.snapshot(doc))

    assert message =~ "garbage collection"
  end

  describe "LocalAwareness" do
    # what clients 1 and 2 know of each other after `fun` made a list of updates of client 1
    defp known(updates) do
      Enum.reduce(updates, LocalAwareness.new(2), fn update, aw ->
        {:ok, aw, _changes} = LocalAwareness.apply_update(aw, update)
        aw
      end)
    end

    test "an old state does not come back after it was removed" do
      aw = LocalAwareness.new(1) |> LocalAwareness.set_local_state(%{"n" => 1})
      old = LocalAwareness.encode_update(aw)
      removed = LocalAwareness.encode_update(LocalAwareness.clean_local_state(aw), [1])

      assert LocalAwareness.get_states(known([old])) == %{1 => %{"n" => 1}}
      assert LocalAwareness.get_states(known([old, removed])) == %{}
      assert LocalAwareness.get_states(known([old, removed, old])) == %{}
      assert LocalAwareness.get_states(known([removed, old])) == %{}
    end

    test "a client keeps its own state when another says it is gone" do
      aw = LocalAwareness.new(1) |> LocalAwareness.set_local_state(%{"n" => 1})
      {gone, _} = LocalAwareness.remove_states(known([LocalAwareness.encode_update(aw)]), [1])
      gone = LocalAwareness.encode_update(gone, [1])
      {:ok, aw, _changes} = LocalAwareness.apply_update(aw, gone)
      assert LocalAwareness.get_local_state(aw) == %{"n" => 1}

      # and says so with a newer clock than the removal had
      back = LocalAwareness.encode_update(aw)
      assert LocalAwareness.get_states(known([gone, back])) == %{1 => %{"n" => 1}}
    end

    test "states with lists and bytes are written as Yex.Awareness writes them" do
      state = %{"list" => [1, "a", nil], "bytes" => Yex.Buffer.from(<<1, 2>>)}
      local = LocalAwareness.new(1) |> LocalAwareness.set_local_state(state)
      {:ok, yrs} = Awareness.new(Doc.with_options(%Doc.Options{client_id: 1}))
      Awareness.set_local_state(yrs, state)

      {:ok, theirs} = Awareness.encode_update(yrs, [1])
      expected = LocalAwareness.get_states(known([theirs]))
      assert expected == %{1 => %{"list" => [1, "a", nil], "bytes" => [1, 2]}}
      assert LocalAwareness.get_states(known([LocalAwareness.encode_update(local)])) == expected
    end
  end
end
