defmodule Yex.CommitContractTest do
  @moduledoc """
  Pins what a commit reports, whichever way the native side produces it.

  Today yrs fires observers from its own commit. The next yrs (y-crdt/y-crdt#795) drops
  observers: a commit reports only to the reporter passed to it, and reports nothing for a
  transaction ended by a drop. These tests describe the behaviour that has to survive that
  move: one report per transaction, the origin carried to every listener, nothing reported
  for transactions without changes, and a commit on every way out of `Yex.Doc.transaction/3`.
  """
  use ExUnit.Case, async: true

  alias Yex.{Array, Doc, Map, SharedType, Text, UndoManager}

  setup do
    doc = Doc.new()
    text = Doc.get_text(doc, "text")
    map = Doc.get_map(doc, "map")
    array = Doc.get_array(doc, "array")
    {:ok, doc: doc, text: text, map: map, array: array}
  end

  defp monitor_all(doc, shared_type) do
    {:ok, _} = Doc.monitor_update_v1(doc, metadata: :v1)
    {:ok, _} = Doc.monitor_update_v2(doc, metadata: :v2)
    {:ok, _} = Doc.monitor_transaction_cleanup(doc, metadata: :cleanup)
    ref = SharedType.observe(shared_type, metadata: :observe)
    deep_ref = SharedType.observe_deep(shared_type, metadata: :deep)
    {ref, deep_ref}
  end

  defp refute_any_report do
    refute_receive {:update_v1, _, _, _}, 20
    refute_received {:update_v2, _, _, _}
    refute_received {:transaction_cleanup, _, _, _}
    refute_received {:observe_event, _, _, _, _}
    refute_received {:observe_deep_event, _, _, _, _}
  end

  describe "a transaction is reported once" do
    test "with every change in it, to every listener", %{doc: doc, text: text} do
      {ref, deep_ref} = monitor_all(doc, text)

      :ok =
        Doc.transaction(doc, "origin", fn ->
          Text.insert(text, 0, "Hello")
          Text.insert(text, 5, " World")
          Text.delete(text, 0, 1)
        end)

      assert_receive {:update_v1, update_v1, "origin", :v1}
      assert_receive {:update_v2, update_v2, "origin", :v2}
      assert_receive {:transaction_cleanup, %Yex.TransactionCleanupEvent{}, "origin", :cleanup}

      assert_receive {:observe_event, ^ref,
                      %Yex.TextEvent{target: ^text, path: [], delta: [%{insert: "ello World"}]},
                      "origin", :observe}

      assert_receive {:observe_deep_event, ^deep_ref,
                      [%Yex.TextEvent{target: ^text, delta: [%{insert: "ello World"}]}], "origin",
                      :deep}

      refute_any_report()

      # The single update carries the whole transaction.
      for {update, apply} <- [
            {update_v1, &Yex.apply_update_v1/2},
            {update_v2, &Yex.apply_update_v2/2}
          ] do
        remote = Doc.new()
        :ok = apply.(remote, update)
        assert Text.to_string(Doc.get_text(remote, "text")) == "ello World"
      end
    end

    test "with map keys changed several times merged into one change", %{doc: doc, map: map} do
      Map.set(map, "kept", 1)
      Map.set(map, "removed", 2)
      ref = SharedType.observe(map)

      :ok =
        Doc.transaction(doc, fn ->
          Map.set(map, "kept", 10)
          Map.set(map, "kept", 11)
          Map.delete(map, "removed")
          Map.set(map, "added", 3)
          Map.set(map, "transient", 4)
          Map.delete(map, "transient")
        end)

      assert_receive {:observe_event, ^ref, %Yex.MapEvent{keys: keys}, nil, nil}

      assert keys == %{
               "kept" => %{action: :update, old_value: 1, new_value: 11},
               "removed" => %{action: :delete, old_value: 2},
               "added" => %{action: :add, new_value: 3}
             }

      refute_receive {:observe_event, ^ref, _, _, _}, 20
    end

    test "with nested changes reported to the deep observer of an ancestor", %{
      doc: doc,
      array: array
    } do
      Array.push(array, Yex.MapPrelim.from(%{}))
      {:ok, nested} = Array.fetch(array, 0)
      ref = SharedType.observe(array)
      deep_ref = SharedType.observe_deep(array)

      :ok =
        Doc.transaction(doc, fn ->
          Map.set(nested, "a", 1)
          Array.push(array, 2)
        end)

      assert_receive {:observe_deep_event, ^deep_ref, events, nil, nil}

      assert [%Yex.ArrayEvent{} = array_event, %Yex.MapEvent{} = map_event] =
               Enum.sort_by(events, &length(&1.path))

      assert array_event.path == []
      assert array_event.change == [%{retain: 1}, %{insert: [2]}]
      assert map_event.path == [0]
      assert map_event.keys == %{"a" => %{action: :add, new_value: 1}}

      # The shallow observer only sees the array's own change.
      assert_receive {:observe_event, ^ref, %Yex.ArrayEvent{path: []}, nil, nil}
      refute_receive {:observe_event, ^ref, _, _, _}, 20
      refute_received {:observe_deep_event, ^deep_ref, _, _, _}
    end

    test "for each change made outside a transaction", %{doc: doc, text: text} do
      {:ok, _} = Doc.monitor_update_v1(doc)

      Text.insert(text, 0, "a")
      Text.insert(text, 1, "b")

      assert_receive {:update_v1, _, nil, _}
      assert_receive {:update_v1, _, nil, _}
      refute_receive {:update_v1, _, _, _}, 20
    end
  end

  describe "nothing is reported" do
    test "for a transaction without changes", %{doc: doc, text: text} do
      monitor_all(doc, text)

      "" = Doc.transaction(doc, "origin", fn -> Text.to_string(text) end)

      refute_any_report()
    end

    test "for reads, root lookups and subscription changes", %{doc: doc, text: text} do
      Text.insert(text, 0, "Hello")
      {ref, _} = monitor_all(doc, text)

      _ = Text.to_string(text)
      _ = Doc.get_text(doc, "text")
      _ = Doc.get_map(doc, "another_root")
      _ = Yex.encode_state_as_update!(doc)
      other_ref = SharedType.observe(text)
      :ok = SharedType.unobserve(other_ref)
      :ok = SharedType.unobserve(ref)

      refute_any_report()
    end

    test "for an update already applied", %{doc: doc, text: text} do
      Text.insert(text, 0, "Hello")
      update = Yex.encode_state_as_update!(doc)
      monitor_all(doc, text)

      :ok = Yex.apply_update(doc, update)

      refute_any_report()
    end
  end

  describe "the origin" do
    test "of a remote update is the transaction's", %{doc: doc, text: text} do
      remote = Doc.new()
      Text.insert(Doc.get_text(remote, "text"), 0, "remote")
      update = Yex.encode_state_as_update!(remote)
      {ref, _} = monitor_all(doc, text)

      :ok = Doc.transaction(doc, "sync", fn -> Yex.apply_update(doc, update) end)

      assert_receive {:update_v1, _, "sync", :v1}

      assert_receive {:observe_event, ^ref, %Yex.TextEvent{delta: [%{insert: "remote"}]}, "sync",
                      :observe}
    end

    test "of an undo or redo is the undo manager", %{doc: doc, text: text} do
      {:ok, undo_manager} = UndoManager.new(doc, text)
      Text.insert(text, 0, "Hello")
      {ref, deep_ref} = monitor_all(doc, text)

      :ok = UndoManager.undo(undo_manager)

      assert_receive {:update_v1, _, %UndoManager{}, :v1}
      assert_receive {:update_v2, _, %UndoManager{}, :v2}
      assert_receive {:transaction_cleanup, _, %UndoManager{}, :cleanup}

      assert_receive {:observe_event, ^ref, %Yex.TextEvent{delta: [%{delete: 5}]}, %UndoManager{},
                      :observe}

      assert_receive {:observe_deep_event, ^deep_ref, [%Yex.TextEvent{}], %UndoManager{}, :deep}
      refute_any_report()

      :ok = UndoManager.redo(undo_manager)

      assert_receive {:update_v1, _, %UndoManager{}, :v1}

      assert_receive {:observe_event, ^ref, %Yex.TextEvent{delta: [%{insert: "Hello"}]},
                      %UndoManager{}, :observe}
    end
  end

  describe "Yex.Doc.transaction/3 commits" do
    test "when the function raises", %{doc: doc, text: text} do
      {:ok, _} = Doc.monitor_update_v1(doc)

      assert_raise RuntimeError, fn ->
        Doc.transaction(doc, "origin", fn ->
          Text.insert(text, 0, "kept")
          raise "boom"
        end)
      end

      assert_receive {:update_v1, _, "origin", _}
      assert Text.to_string(text) == "kept"
    end

    test "when the function throws", %{doc: doc, text: text} do
      {:ok, _} = Doc.monitor_update_v1(doc)

      assert catch_throw(
               Doc.transaction(doc, fn ->
                 Text.insert(text, 0, "kept")
                 throw(:thrown)
               end)
             ) == :thrown

      assert_receive {:update_v1, _, nil, _}
      assert Text.to_string(text) == "kept"
    end

    test "before it returns", %{doc: doc, text: text} do
      {:ok, _} = Doc.monitor_update_v1(doc)

      :ok = Doc.transaction(doc, fn -> Text.insert(text, 0, "Hello") end)

      # Already delivered, not on its way.
      assert_received {:update_v1, _, nil, _}
    end
  end
end
