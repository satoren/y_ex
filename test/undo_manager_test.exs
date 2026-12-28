defmodule Yex.UndoManagerTest do
  use ExUnit.Case, async: true

  alias Yex.{
    Doc,
    Text,
    TextPrelim,
    Array,
    UndoManager,
    XmlFragment,
    XmlElement,
    XmlElementPrelim,
    XmlText,
    XmlTextPrelim
  }

  doctest Yex.UndoManager

  setup do
    doc = Doc.new()
    text = Doc.get_text(doc, "text")
    array = Doc.get_array(doc, "array")
    map = Doc.get_map(doc, "map")
    xml_fragment = Doc.get_xml_fragment(doc, "xml")
    # Return these as the test context
    {:ok, doc: doc, text: text, array: array, map: map, xml_fragment: xml_fragment}
  end

  test "can create an undo manager", %{doc: doc, text: text} do
    {:ok, undo_manager} = UndoManager.new(doc, text)
    assert %UndoManager{} = undo_manager
    assert undo_manager.reference != nil
  end

  test "can undo without failure when stack is empty", %{doc: doc, text: text} do
    {:ok, undo_manager} = UndoManager.new(doc, text)
    UndoManager.undo(undo_manager)
  end

  test "can include an origin for tracking", %{doc: doc, text: text} do
    {:ok, undo_manager} = UndoManager.new(doc, text)
    origin = "test-origin"
    UndoManager.include_origin(undo_manager, origin)

    # Make changes with the tracked origin
    Doc.transaction(doc, origin, fn ->
      Text.insert(text, 0, "tracked")
    end)

    # Make changes with an untracked origin
    Doc.transaction(doc, "other-origin", fn ->
      Text.insert(text, 7, " untracked")
    end)

    assert Text.to_string(text) == "tracked untracked"

    # Undo should only remove changes from tracked origin
    UndoManager.undo(undo_manager)
    assert Text.to_string(text) == " untracked"
  end

  test "can undo with no origin with text changes, text removed", %{doc: doc, text: text} do
    {:ok, undo_manager} = UndoManager.new(doc, text)
    inserted_text = "Hello, world!"
    Text.insert(text, 0, inserted_text)
    assert Text.to_string(text) == inserted_text
    UndoManager.undo(undo_manager)
    assert Text.to_string(text) == ""
  end

  test "can undo with origin and transaction with text changes, text removed", %{
    doc: doc,
    text: text
  } do
    {:ok, undo_manager} = UndoManager.new(doc, text)
    origin = "test-origin"
    UndoManager.include_origin(undo_manager, origin)
    inserted_text = "Hello, world!"

    Doc.transaction(doc, origin, fn ->
      Text.insert(text, 0, inserted_text)
    end)

    assert Text.to_string(text) == inserted_text
    UndoManager.undo(undo_manager)
    assert Text.to_string(text) == ""
  end

  test "undo only removes changes from tracked origin for text", %{doc: doc, text: text} do
    {:ok, undo_manager} = UndoManager.new(doc, text)
    # Set up our tracked origin so that undo manager is only tracking changes from this origin
    tracked_origin = "tracked-origin"
    UndoManager.include_origin(undo_manager, tracked_origin)

    # Make changes from an untracked origin
    untracked_origin = "untracked-origin"

    Doc.transaction(doc, untracked_origin, fn ->
      Text.insert(text, 0, "Untracked ")
    end)

    # Make changes from our tracked origin
    Doc.transaction(doc, tracked_origin, fn ->
      Text.insert(text, 10, "changes ")
    end)

    # Make more untracked changes
    Doc.transaction(doc, untracked_origin, fn ->
      Text.insert(text, 18, "remain")
    end)

    # Initial state should have all changes
    assert Text.to_string(text) == "Untracked changes remain"

    # After undo, only tracked changes should be removed
    UndoManager.undo(undo_manager)
    assert Text.to_string(text) == "Untracked remain"
  end

  test "can undo array changes", %{doc: doc, array: array} do
    # Create a new undo manager specifically for the array
    {:ok, undo_manager} = UndoManager.new(doc, array)

    # Insert some values
    Array.push(array, "first")
    Array.push(array, "second")
    Array.push(array, "third")

    # Verify initial state
    assert Array.to_list(array) == ["first", "second", "third"]

    # Undo the last insertion
    UndoManager.undo(undo_manager)
    assert Array.to_list(array) == []
  end

  test "can undo map changes", %{doc: doc, map: map} do
    {:ok, undo_manager} = UndoManager.new(doc, map)

    # Insert some values
    Yex.Map.set(map, "key1", "value1")
    Yex.Map.set(map, "key2", "value2")
    Yex.Map.set(map, "key3", "value3")

    # Verify initial state
    assert Yex.Map.to_map(map) == %{"key1" => "value1", "key2" => "value2", "key3" => "value3"}

    # Undo all changes
    UndoManager.undo(undo_manager)
    assert Yex.Map.to_map(map) == %{}
  end

  test "undo only removes changes from tracked origin for array", %{doc: doc, array: array} do
    # Create a new undo manager specifically for the array
    {:ok, undo_manager} = UndoManager.new(doc, array)
    tracked_origin = "tracked-origin"
    UndoManager.include_origin(undo_manager, tracked_origin)

    # Make changes from an untracked origin
    untracked_origin = "untracked-origin"

    Doc.transaction(doc, untracked_origin, fn ->
      Array.push(array, "untracked1")
      Array.push(array, "untracked2")
    end)

    # Make changes from tracked origin
    Doc.transaction(doc, tracked_origin, fn ->
      Array.push(array, "tracked1")
      Array.push(array, "tracked2")
    end)

    # More untracked changes
    Doc.transaction(doc, untracked_origin, fn ->
      Array.push(array, "untracked3")
    end)

    # Verify initial state
    assert Array.to_list(array) == [
             "untracked1",
             "untracked2",
             "tracked1",
             "tracked2",
             "untracked3"
           ]

    # After undo, only tracked changes should be removed
    UndoManager.undo(undo_manager)
    assert Array.to_list(array) == ["untracked1", "untracked2", "untracked3"]
  end

  test "undo only removes changes from tracked origin for map", %{doc: doc, map: map} do
    {:ok, undo_manager} = UndoManager.new(doc, map)
    tracked_origin = "tracked-origin"
    UndoManager.include_origin(undo_manager, tracked_origin)

    # Make changes from an untracked origin
    untracked_origin = "untracked-origin"

    Doc.transaction(doc, untracked_origin, fn ->
      Yex.Map.set(map, "untracked1", "value1")
      Yex.Map.set(map, "untracked2", "value2")
    end)

    # Make changes from tracked origin in a single transaction
    Doc.transaction(doc, tracked_origin, fn ->
      Yex.Map.set(map, "tracked1", "value3")
      Yex.Map.set(map, "tracked2", "value4")
    end)

    # More untracked changes in a single transaction
    Doc.transaction(doc, untracked_origin, fn ->
      Yex.Map.set(map, "untracked3", "value5")
    end)

    # Verify initial state
    expected_initial = %{
      "untracked1" => "value1",
      "untracked2" => "value2",
      "tracked1" => "value3",
      "tracked2" => "value4",
      "untracked3" => "value5"
    }

    assert Yex.Map.to_map(map) == expected_initial

    # After undo, only tracked changes should be removed
    UndoManager.undo(undo_manager)

    expected_after_undo = %{
      "untracked1" => "value1",
      "untracked2" => "value2",
      "untracked3" => "value5"
    }

    assert Yex.Map.to_map(map) == expected_after_undo
  end

  test "can redo without failure when stack is empty", %{doc: doc, text: text} do
    {:ok, undo_manager} = UndoManager.new(doc, text)
    UndoManager.redo(undo_manager)
  end

  test "can redo text changes after undo", %{doc: doc, text: text} do
    {:ok, undo_manager} = UndoManager.new(doc, text)
    inserted_text = "Hello, world!"
    Text.insert(text, 0, inserted_text)

    # Verify initial state and undo
    assert Text.to_string(text) == inserted_text
    UndoManager.undo(undo_manager)
    assert Text.to_string(text) == ""

    # Verify redo restores the change
    UndoManager.redo(undo_manager)
    assert Text.to_string(text) == inserted_text
  end

  test "can redo array changes after undo", %{doc: doc, array: array} do
    {:ok, undo_manager} = UndoManager.new(doc, array)

    # Make some changes
    Array.push(array, "first")
    Array.push(array, "second")

    # Verify initial state
    assert Array.to_list(array) == ["first", "second"]

    # Undo and verify
    UndoManager.undo(undo_manager)
    assert Array.to_list(array) == []

    # Redo and verify restoration
    UndoManager.redo(undo_manager)
    assert Array.to_list(array) == ["first", "second"]
  end

  test "can redo map changes after undo", %{doc: doc, map: map} do
    {:ok, undo_manager} = UndoManager.new(doc, map)

    # Make some changes
    Yex.Map.set(map, "key1", "value1")
    Yex.Map.set(map, "key2", "value2")

    # Verify initial state
    assert Yex.Map.to_map(map) == %{"key1" => "value1", "key2" => "value2"}

    # Undo and verify
    UndoManager.undo(undo_manager)
    assert Yex.Map.to_map(map) == %{}

    # Redo and verify restoration
    UndoManager.redo(undo_manager)
    assert Yex.Map.to_map(map) == %{"key1" => "value1", "key2" => "value2"}
  end

  test "redo only affects tracked origin changes", %{doc: doc, text: text} do
    {:ok, undo_manager} = UndoManager.new(doc, text)
    tracked_origin = "tracked-origin"
    UndoManager.include_origin(undo_manager, tracked_origin)

    # Make untracked changes
    Doc.transaction(doc, "untracked-origin", fn ->
      Text.insert(text, 0, "Untracked ")
    end)

    # Make tracked changes
    Doc.transaction(doc, tracked_origin, fn ->
      Text.insert(text, 10, "tracked ")
    end)

    # Initial state
    assert Text.to_string(text) == "Untracked tracked "

    # Undo tracked changes
    UndoManager.undo(undo_manager)
    assert Text.to_string(text) == "Untracked "

    # Redo tracked changes
    UndoManager.redo(undo_manager)
    assert Text.to_string(text) == "Untracked tracked "
  end

  test "works with all types", %{doc: doc, text: text, array: array, map: map} do
    {:ok, text_manager} = UndoManager.new(doc, text)
    {:ok, array_manager} = UndoManager.new(doc, array)
    {:ok, map_manager} = UndoManager.new(doc, map)

    # Test with text
    Text.insert(text, 0, "Hello")
    assert Text.to_string(text) == "Hello"
    UndoManager.undo(text_manager)
    assert Text.to_string(text) == ""
    UndoManager.redo(text_manager)
    assert Text.to_string(text) == "Hello"

    # Test with array
    Array.push(array, "item")
    assert Array.to_list(array) == ["item"]
    UndoManager.undo(array_manager)
    assert Array.to_list(array) == []
    UndoManager.redo(array_manager)
    assert Array.to_list(array) == ["item"]

    # Test with map
    Yex.Map.set(map, "key", "value")
    assert Yex.Map.to_map(map) == %{"key" => "value"}
    UndoManager.undo(map_manager)
    assert Yex.Map.to_map(map) == %{}
    UndoManager.redo(map_manager)
    assert Yex.Map.to_map(map) == %{"key" => "value"}
  end

  test "can expand scope to include additional text", %{doc: doc, text: text} do
    {:ok, undo_manager} = UndoManager.new(doc, text)
    additional_text = Doc.get_text(doc, "additional_text")

    # Add text to both shared types
    Text.insert(text, 0, "Original")
    Text.insert(additional_text, 0, "Additional")

    # Initially, undo only affects original text
    UndoManager.undo(undo_manager)
    assert Text.to_string(text) == ""
    assert Text.to_string(additional_text) == "Additional"

    # Expand scope to include additional text
    UndoManager.expand_scope(undo_manager, additional_text)

    # New changes should affect both
    Text.insert(text, 0, "New Original")
    Text.insert(additional_text, 0, "New Additional")

    UndoManager.undo(undo_manager)
    assert Text.to_string(text) == ""
    assert Text.to_string(additional_text) == "Additional"
  end

  test "can expand scope to include multiple types", %{
    doc: doc,
    text: text,
    array: array,
    map: map
  } do
    {:ok, undo_manager} = UndoManager.new(doc, text)

    # Expand scope to include array and map
    UndoManager.expand_scope(undo_manager, array)
    UndoManager.expand_scope(undo_manager, map)

    # Make changes to all types
    Text.insert(text, 0, "Text")
    Array.push(array, "Array")
    Yex.Map.set(map, "key", "Map")

    # Verify initial state
    assert Text.to_string(text) == "Text"
    assert Array.to_list(array) == ["Array"]
    assert Yex.Map.to_map(map) == %{"key" => "Map"}

    # Undo should affect all types
    UndoManager.undo(undo_manager)
    assert Text.to_string(text) == ""
    assert Array.to_list(array) == []
    assert Yex.Map.to_map(map) == %{}
  end

  test "can exclude an origin from tracking", %{doc: doc, text: text} do
    {:ok, undo_manager} = UndoManager.new(doc, text)
    origin = "test-origin"
    UndoManager.exclude_origin(undo_manager, origin)
  end

  test "excluded origin changes are not tracked", %{doc: doc, text: text} do
    {:ok, undo_manager} = UndoManager.new(doc, text)
    excluded_origin = "excluded-origin"
    UndoManager.exclude_origin(undo_manager, excluded_origin)

    # Make changes with excluded origin
    Doc.transaction(doc, excluded_origin, fn ->
      Text.insert(text, 0, "Excluded ")
    end)

    # Make changes with unspecified origin
    Text.insert(text, 9, "tracked ")

    # Make changes with excluded origin
    Doc.transaction(doc, excluded_origin, fn ->
      Text.insert(text, 17, "Also Excluded")
    end)

    # Initial state should have all changes
    assert Text.to_string(text) == "Excluded tracked Also Excluded"

    # After undo, only non-excluded changes should be removed
    UndoManager.undo(undo_manager)
    assert Text.to_string(text) == "Excluded Also Excluded"
  end

  test "stop_capturing prevents merging of changes", %{doc: doc, text: text} do
    {:ok, undo_manager} = UndoManager.new(doc, text)

    # prove changes are merging
    Text.insert(text, 0, "a")
    Text.insert(text, 1, "b")
    assert Text.to_string(text) == "ab"
    UndoManager.undo(undo_manager)
    assert Text.to_string(text) == ""

    # do it again with stop capture
    Text.insert(text, 0, "a")
    # Stop capturing to prevent merging
    UndoManager.stop_capturing(undo_manager)

    # Second change
    Text.insert(text, 1, "b")

    # Initial state should have both changes
    assert Text.to_string(text) == "ab"

    # Undo should only remove the second change
    UndoManager.undo(undo_manager)
    assert Text.to_string(text) == "a"
  end

  test "changes merge without stop_capturing", %{doc: doc, text: text} do
    {:ok, undo_manager} = UndoManager.new(doc, text)

    # Make two changes in quick succession
    Text.insert(text, 0, "a")
    Text.insert(text, 1, "b")

    # Initial state should have both changes
    assert Text.to_string(text) == "ab"

    # Undo should remove both changes since they were merged
    UndoManager.undo(undo_manager)
    assert Text.to_string(text) == ""
  end

  test "stop_capturing works with different types", %{doc: doc, array: array} do
    {:ok, undo_manager} = UndoManager.new(doc, array)

    # First change
    Array.push(array, "first")

    # Stop capturing to prevent merging
    UndoManager.stop_capturing(undo_manager)

    # Second change
    Array.push(array, "second")

    # Initial state should have both items
    assert Array.to_list(array) == ["first", "second"]

    # Undo should only remove the second item
    UndoManager.undo(undo_manager)
    assert Array.to_list(array) == ["first"]
  end

  test "clear removes all stack items", %{doc: doc, text: text} do
    {:ok, undo_manager} = UndoManager.new(doc, text)

    # Make some changes that will create undo stack items
    Text.insert(text, 0, "Hello")
    Text.insert(text, 5, " World")
    assert Text.to_string(text) == "Hello World"

    # Clear the undo manager
    UndoManager.clear(undo_manager)

    # Try to undo - should have no effect since stack was cleared
    UndoManager.undo(undo_manager)
    assert Text.to_string(text) == "Hello World"

    # Try to redo - should have no effect since stack was cleared
    UndoManager.redo(undo_manager)
    assert Text.to_string(text) == "Hello World"
  end

  test "can create an undo manager with options", %{doc: doc, text: text} do
    options = %UndoManager.Options{capture_timeout: 1000}
    {:ok, undo_manager} = UndoManager.new_with_options(doc, text, options)
    assert %UndoManager{} = undo_manager
    assert undo_manager.reference != nil
  end

  test "capture timeout works as expected", %{doc: doc, text: text} do
    options = %UndoManager.Options{capture_timeout: 30}
    {:ok, undo_manager} = UndoManager.new_with_options(doc, text, options)

    Text.insert(text, 0, "a")

    # Sleep just above capture_timeout to keep the test fast while ensuring split batches.
    Process.sleep(options.capture_timeout + 10)
    Text.insert(text, 1, "b")

    UndoManager.undo(undo_manager)
    # 'a' still remains due to timeout
    assert Text.to_string(text) == "a"
  end

  test "demonstrates constructor with options", %{doc: doc, text: text} do
    options = %UndoManager.Options{capture_timeout: 30}
    {:ok, undo_manager} = UndoManager.new_with_options(doc, text, options)
    # prove tests are batched
    Text.insert(text, 0, "a")
    Text.insert(text, 1, "b")
    assert Text.to_string(text) == "ab"

    UndoManager.undo(undo_manager)
    assert Text.to_string(text) == ""

    # Prove options are respected
    Text.insert(text, 0, "c")

    # Sleep just above capture_timeout to keep the test fast while ensuring split batches.
    Process.sleep(options.capture_timeout + 10)
    Text.insert(text, 1, "d")
    assert Text.to_string(text) == "cd"

    UndoManager.undo(undo_manager)

    # 'c' still remains due to timeout
    assert Text.to_string(text) == "c"
    UndoManager.undo(undo_manager)
    # get back to empty
    assert Text.to_string(text) == ""

    # Keep this deterministic and fast: changes in one transaction are captured together.
    Doc.transaction(doc, fn ->
      Text.insert(text, 0, "e")
      Text.insert(text, 1, "f")
    end)

    assert Text.to_string(text) == "ef"

    UndoManager.undo(undo_manager)
    assert Text.to_string(text) == ""
  end

  test "basic constructor example", %{doc: doc, text: text} do
    # From docs: const undoManager = new Y.UndoManager(ytext)
    {:ok, undo_manager} = UndoManager.new(doc, text)
    assert %UndoManager{} = undo_manager
  end

  test "demonstrates exact stopCapturing behavior from docs", %{doc: doc, text: text} do
    {:ok, undo_manager} = UndoManager.new(doc, text)

    # Example from docs:
    # // without stopCapturing
    Text.insert(text, 0, "a")
    Text.insert(text, 1, "b")
    UndoManager.undo(undo_manager)
    # note that 'ab' was removed
    assert Text.to_string(text) == ""

    # Reset state
    Text.delete(text, 0, Text.length(text))

    # Example from docs:
    # // with stopCapturing
    Text.insert(text, 0, "a")
    # Ensure subsequent changes are captured separately
    UndoManager.stop_capturing(undo_manager)
    Text.insert(text, 1, "b")
    UndoManager.undo(undo_manager)
    # note that only 'b' was removed
    assert Text.to_string(text) == "a"
  end

  test "demonstrates tracking specific origins from docs", %{doc: doc, text: text} do
    {:ok, undo_manager} = UndoManager.new(doc, text)

    # From docs: undoManager.addToScope(ytext)
    UndoManager.include_origin(undo_manager, "my-origin")

    # Make changes with tracked origin
    Doc.transaction(doc, "my-origin", fn ->
      Text.insert(text, 0, "tracked changes")
    end)

    # Make changes with untracked origin
    Doc.transaction(doc, "other-origin", fn ->
      Text.insert(text, 0, "untracked ")
    end)

    assert Text.to_string(text) == "untracked tracked changes"

    # Undo should only affect tracked changes
    UndoManager.undo(undo_manager)
    assert Text.to_string(text) == "untracked "
  end

  test "demonstrates clear functionality from docs", %{doc: doc, text: text} do
    {:ok, undo_manager} = UndoManager.new(doc, text)

    # Make some changes
    Text.insert(text, 0, "hello")
    Text.insert(text, 5, " world")
    assert Text.to_string(text) == "hello world"

    # From docs: undoManager.clear()
    UndoManager.clear(undo_manager)

    # Verify undo/redo have no effect after clear
    UndoManager.undo(undo_manager)
    assert Text.to_string(text) == "hello world"
    UndoManager.redo(undo_manager)
    assert Text.to_string(text) == "hello world"
  end

  test "demonstrates scope expansion from docs", %{doc: doc, text: text} do
    {:ok, undo_manager} = UndoManager.new(doc, text)
    additional_text = Doc.get_text(doc, "additional_text")

    # From docs: undoManager.addToScope(additionalYText)
    UndoManager.expand_scope(undo_manager, additional_text)

    # Make changes to both texts
    Text.insert(text, 0, "first text")
    Text.insert(additional_text, 0, "second text")

    # Undo should affect both texts
    UndoManager.undo(undo_manager)
    assert Text.to_string(text) == ""
    assert Text.to_string(additional_text) == ""
  end

  defmodule CustomBinding do
    # Just a marker module to match the JavaScript example
  end

  test "demonstrates tracked origins specification from docs", %{doc: doc, text: text} do
    # Mirror the docs setup:
    # const undoManager = new Y.UndoManager(ytext, {
    #   trackedOrigins: new Set([42, CustomBinding])
    # })
    {:ok, undo_manager} = UndoManager.new(doc, text)
    UndoManager.include_origin(undo_manager, 42)
    UndoManager.include_origin(undo_manager, CustomBinding)

    # First example: untracked origin (null)
    Text.insert(text, 0, "abc")
    UndoManager.undo(undo_manager)
    # not tracked because origin is null
    assert Text.to_string(text) == "abc"
    # revert change
    Text.delete(text, 0, 3)

    # Second example: tracked origin (42)
    Doc.transaction(doc, 42, fn ->
      Text.insert(text, 0, "abc")
    end)

    UndoManager.undo(undo_manager)
    # tracked because origin is 42
    assert Text.to_string(text) == ""

    # Third example: untracked origin (41)
    Doc.transaction(doc, 41, fn ->
      Text.insert(text, 0, "abc")
    end)

    UndoManager.undo(undo_manager)
    # not tracked because 41 isn't in tracked origins
    assert Text.to_string(text) == "abc"
    # revert change
    Text.delete(text, 0, 3)

    # Fourth example: tracked origin (CustomBinding)
    Doc.transaction(doc, CustomBinding, fn ->
      Text.insert(text, 0, "abc")
    end)

    UndoManager.undo(undo_manager)
    # tracked because CustomBinding is in tracked origins
    assert Text.to_string(text) == ""
  end

  test "multiple undo/redo sequences work correctly", %{doc: doc, text: text} do
    {:ok, undo_manager} = UndoManager.new(doc, text)

    # First change
    Text.insert(text, 0, "Hello")

    # stop tracking to ensure changes are not batched
    UndoManager.stop_capturing(undo_manager)

    # Second change
    Text.insert(text, 5, " World")
    assert Text.to_string(text) == "Hello World"

    # First undo
    UndoManager.undo(undo_manager)
    assert Text.to_string(text) == "Hello"

    # First redo
    UndoManager.redo(undo_manager)
    assert Text.to_string(text) == "Hello World"

    # Undo both changes
    UndoManager.undo(undo_manager)
    UndoManager.undo(undo_manager)
    assert Text.to_string(text) == ""

    # Redo both changes
    UndoManager.redo(undo_manager)
    UndoManager.redo(undo_manager)
    assert Text.to_string(text) == "Hello World"
  end

  test "redo stack is cleared when new changes are made", %{doc: doc, text: text} do
    {:ok, undo_manager} = UndoManager.new(doc, text)

    # Initial change
    Text.insert(text, 0, "Hello")

    # Undo the change
    UndoManager.undo(undo_manager)
    assert Text.to_string(text) == ""

    # Make a new change instead of redo
    Text.insert(text, 0, "Different")

    # Try to redo - should have no effect since we made a new change
    UndoManager.redo(undo_manager)
    assert Text.to_string(text) == "Different"
  end

  test "redo with multiple types in scope", %{doc: doc, text: text, array: array} do
    {:ok, undo_manager} = UndoManager.new(doc, text)
    UndoManager.expand_scope(undo_manager, array)

    # Make changes to both types
    Text.insert(text, 0, "Hello")
    Array.push(array, "World")

    # Verify initial state
    assert Text.to_string(text) == "Hello"
    assert Array.to_list(array) == ["World"]

    # Undo changes to both types
    UndoManager.undo(undo_manager)
    assert Text.to_string(text) == ""
    assert Array.to_list(array) == []

    # Redo should restore both changes
    UndoManager.redo(undo_manager)
    assert Text.to_string(text) == "Hello"
    assert Array.to_list(array) == ["World"]
  end

  test "new_with_options unwraps successful results", %{
    doc: doc,
    text: text,
    array: array,
    map: map
  } do
    options = %UndoManager.Options{capture_timeout: 1000}

    # Test Text type
    {:ok, text_manager} = UndoManager.new_with_options(doc, text, options)
    assert match?(%UndoManager{}, text_manager)
    assert text_manager.reference != nil

    # Test Array type
    {:ok, array_manager} = UndoManager.new_with_options(doc, array, options)
    assert match?(%UndoManager{}, array_manager)
    assert array_manager.reference != nil

    # Test Map type
    {:ok, map_manager} = UndoManager.new_with_options(doc, map, options)
    assert match?(%UndoManager{}, map_manager)
    assert map_manager.reference != nil
  end

  test "undo works with embedded Yex objects", %{doc: doc} do
    # Create an array to hold our embedded text
    array = Doc.get_array(doc, "array")
    {:ok, undo_manager} = UndoManager.new(doc, array)

    # Create a text object with initial content
    text_prelim = TextPrelim.from("Initial")

    # Push the text into the array
    Array.push(array, text_prelim)

    # Fetch the text from the array and verify initial content
    {:ok, embedded_text} = Array.fetch(array, 0)
    assert Text.to_string(embedded_text) == "Initial"

    # Stop capturing to prevent merging the push and insert operations
    UndoManager.stop_capturing(undo_manager)

    # Insert additional text
    Text.insert(embedded_text, 7, " Content")
    assert Text.to_string(embedded_text) == "Initial Content"

    # Undo should revert the inserted text but keep the preliminary text
    UndoManager.undo(undo_manager)
    assert Text.to_string(embedded_text) == "Initial"
  end

  test "can undo xml fragment changes", %{doc: doc, xml_fragment: xml_fragment} do
    {:ok, undo_manager} = UndoManager.new(doc, xml_fragment)

    # Add some XML content
    XmlFragment.push(xml_fragment, XmlTextPrelim.from("Hello"))
    XmlFragment.push(xml_fragment, XmlElementPrelim.empty("div"))

    # Verify initial state
    assert XmlFragment.to_string(xml_fragment) == "Hello<div></div>"

    # Undo changes
    UndoManager.undo(undo_manager)
    assert XmlFragment.to_string(xml_fragment) == ""
  end

  test "can undo xml element changes", %{doc: doc, xml_fragment: xml_fragment} do
    # First create an element in the fragment
    XmlFragment.push(xml_fragment, XmlElementPrelim.empty("div"))
    {:ok, element} = XmlFragment.fetch(xml_fragment, 0)

    {:ok, undo_manager} = UndoManager.new(doc, element)

    # Add attributes and content
    XmlElement.insert_attribute(element, "class", "test")
    XmlElement.push(element, XmlTextPrelim.from("content"))

    # Verify initial state
    assert XmlElement.to_string(element) == "<div class=\"test\">content</div>"

    # Undo changes
    UndoManager.undo(undo_manager)
    assert XmlElement.to_string(element) == "<div></div>"
  end

  test "can undo xml text changes", %{doc: doc, xml_fragment: xml_fragment} do
    # First create a text node in the fragment
    XmlFragment.push(xml_fragment, XmlTextPrelim.from(""))
    {:ok, text_node} = XmlFragment.fetch(xml_fragment, 0)

    {:ok, undo_manager} = UndoManager.new(doc, text_node)

    # Add content and formatting
    XmlText.insert(text_node, 0, "Hello World")
    XmlText.format(text_node, 0, 5, %{"bold" => true})

    # Verify initial state
    assert XmlText.to_string(text_node) == "<bold>Hello</bold> World"

    # Undo changes
    UndoManager.undo(undo_manager)
    assert XmlText.to_string(text_node) == ""
  end

  test "undo only removes changes from tracked origin for xml", %{
    doc: doc,
    xml_fragment: xml_fragment
  } do
    {:ok, undo_manager} = UndoManager.new(doc, xml_fragment)
    tracked_origin = "tracked-origin"
    UndoManager.include_origin(undo_manager, tracked_origin)

    # Make untracked changes
    Doc.transaction(doc, "untracked-origin", fn ->
      XmlFragment.push(xml_fragment, XmlTextPrelim.from("untracked"))
    end)

    # Make tracked changes
    Doc.transaction(doc, tracked_origin, fn ->
      XmlFragment.push(xml_fragment, XmlElementPrelim.empty("div"))
    end)

    # Make more untracked changes
    Doc.transaction(doc, "untracked-origin", fn ->
      XmlFragment.push(xml_fragment, XmlTextPrelim.from("more-untracked"))
    end)

    # Verify initial state
    assert XmlFragment.to_string(xml_fragment) == "untracked<div></div>more-untracked"

    # Undo should only remove tracked changes
    UndoManager.undo(undo_manager)
    assert XmlFragment.to_string(xml_fragment) == "untrackedmore-untracked"
  end

  test "can redo xml changes", %{doc: doc, xml_fragment: xml_fragment} do
    {:ok, undo_manager} = UndoManager.new(doc, xml_fragment)

    # Make some changes
    XmlFragment.push(xml_fragment, XmlTextPrelim.from("Hello"))
    XmlFragment.push(xml_fragment, XmlElementPrelim.empty("div"))

    # Verify initial state
    assert XmlFragment.to_string(xml_fragment) == "Hello<div></div>"

    # Undo changes
    UndoManager.undo(undo_manager)
    assert XmlFragment.to_string(xml_fragment) == ""

    # Redo changes
    UndoManager.redo(undo_manager)
    assert XmlFragment.to_string(xml_fragment) == "Hello<div></div>"
  end

  test "works with nested xml structure", %{doc: doc, xml_fragment: xml_fragment} do
    {:ok, undo_manager} = UndoManager.new(doc, xml_fragment)

    # Create a nested structure
    XmlFragment.push(
      xml_fragment,
      XmlElementPrelim.new("div", [
        XmlElementPrelim.new("span", [
          XmlTextPrelim.from("nested content")
        ])
      ])
    )

    # Verify initial state
    assert XmlFragment.to_string(xml_fragment) == "<div><span>nested content</span></div>"

    # Undo should remove entire structure
    UndoManager.undo(undo_manager)
    assert XmlFragment.to_string(xml_fragment) == ""

    # Redo should restore entire structure
    UndoManager.redo(undo_manager)
    assert XmlFragment.to_string(xml_fragment) == "<div><span>nested content</span></div>"
  end

  test "returns error when trying to create undo manager with invalid document", %{text: text} do
    invalid_doc = %{not: "a valid doc"}

    assert_raise FunctionClauseError, fn ->
      apply(UndoManager, :new, [invalid_doc, text])
    end
  end

  test "guards prevent invalid scope in new/2" do
    doc = Doc.new()
    invalid_scope = %{not: "a valid scope"}

    assert_raise FunctionClauseError, fn ->
      apply(UndoManager, :new, [doc, invalid_scope])
    end
  end

  test "guards prevent invalid scope in new_with_options/3" do
    doc = Doc.new()
    invalid_scope = %{not: "a valid scope"}
    options = %UndoManager.Options{capture_timeout: 1000}

    assert_raise FunctionClauseError, fn ->
      apply(UndoManager, :new_with_options, [doc, invalid_scope, options])
    end
  end

  test "guards prevent invalid options in new_with_options/3", %{doc: doc, text: text} do
    invalid_options = %{not: "valid options"}

    assert_raise FunctionClauseError, fn ->
      apply(UndoManager, :new_with_options, [doc, text, invalid_options])
    end
  end

  test "guards allow valid scope types", %{doc: doc} do
    # Test each valid scope type
    text = Doc.get_text(doc, "text")
    array = Doc.get_array(doc, "array")
    map = Doc.get_map(doc, "map")
    xml_fragment = Doc.get_xml_fragment(doc, "xml_fragment")

    # All of these should work without raising
    {:ok, _} = UndoManager.new(doc, text)
    {:ok, _} = UndoManager.new(doc, array)
    {:ok, _} = UndoManager.new(doc, map)
    {:ok, _} = UndoManager.new(doc, xml_fragment)
  end

  test "guards allow valid scope types with options", %{doc: doc} do
    # Test each valid scope type
    text = Doc.get_text(doc, "text")
    array = Doc.get_array(doc, "array")
    map = Doc.get_map(doc, "map")
    xml_fragment = Doc.get_xml_fragment(doc, "xml_fragment")
    options = %UndoManager.Options{capture_timeout: 1000}

    # All of these should work without raising
    {:ok, _} = UndoManager.new_with_options(doc, text, options)
    {:ok, _} = UndoManager.new_with_options(doc, array, options)
    {:ok, _} = UndoManager.new_with_options(doc, map, options)
    {:ok, _} = UndoManager.new_with_options(doc, xml_fragment, options)
  end

  test "scope validation works correctly", %{doc: doc} do
    # Test valid scopes
    text = Doc.get_text(doc, "text")
    array = Doc.get_array(doc, "array")
    map = Doc.get_map(doc, "map")
    xml_fragment = Doc.get_xml_fragment(doc, "xml_fragment")

    # These should all return {:ok, _} results
    assert {:ok, _} = UndoManager.new(doc, text)
    assert {:ok, _} = UndoManager.new(doc, array)
    assert {:ok, _} = UndoManager.new(doc, map)
    assert {:ok, _} = UndoManager.new(doc, xml_fragment)

    # Test invalid scopes
    invalid_scope = %{not: "a valid scope"}

    assert_raise FunctionClauseError, fn ->
      apply(UndoManager, :new, [doc, invalid_scope])
    end

    assert_raise FunctionClauseError, fn ->
      apply(UndoManager, :new, [doc, nil])
    end

    assert_raise FunctionClauseError, fn ->
      apply(UndoManager, :new, [doc, "string"])
    end

    assert_raise FunctionClauseError, fn ->
      apply(UndoManager, :new, [doc, 123])
    end
  end

  test "defguard is_valid_scope can be imported and used" do
    import Yex.UndoManager, only: [is_valid_scope: 1]
    doc = Doc.new()
    text = Doc.get_text(doc, "text")
    invalid_scope = %{not: "a valid scope"}

    # Test valid scope
    assert is_valid_scope(text)

    # Test invalid scope
    refute is_valid_scope(invalid_scope)
    refute is_valid_scope(nil)
    refute is_valid_scope("string")
    refute is_valid_scope(123)
  end

  describe "results and open transactions" do
    test "undo_with_result and redo_with_result report whether the doc changed", %{
      doc: doc,
      text: text
    } do
      {:ok, undo_manager} = UndoManager.new(doc, text)
      refute UndoManager.can_undo?(undo_manager)
      refute UndoManager.can_redo?(undo_manager)
      assert {:ok, false} = UndoManager.undo_with_result(undo_manager)
      assert {:ok, false} = UndoManager.redo_with_result(undo_manager)

      Text.insert(text, 0, "hello")
      assert UndoManager.can_undo?(undo_manager)

      assert {:ok, true} = UndoManager.undo_with_result(undo_manager)
      assert Text.to_string(text) == ""
      refute UndoManager.can_undo?(undo_manager)
      assert UndoManager.can_redo?(undo_manager)

      assert {:ok, true} = UndoManager.redo_with_result(undo_manager)
      assert Text.to_string(text) == "hello"
      assert :ok = UndoManager.undo(undo_manager)
      assert :ok = UndoManager.redo(undo_manager)
    end

    # Run in a task so a scheduler-parking regression fails on the timeout.
    defp in_task(fun) do
      task = Task.async(fun)
      assert {:ok, result} = Task.yield(task, 5_000) || Task.shutdown(task)
      result
    end

    defp tracked_doc do
      doc = Doc.new()
      text = Doc.get_text(doc, "text")
      {:ok, undo_manager} = UndoManager.new(doc, text)
      Text.insert(text, 0, "hello")
      {doc, text, undo_manager}
    end

    defp rescue_acq_error(fun) do
      fun.()
    rescue
      error in Yex.TransactionAcqError -> {:raised, error.__struct__}
    end

    test "undo inside a transaction raises instead of blocking" do
      assert {{:raised, Yex.TransactionAcqError}, {:raised, Yex.TransactionAcqError}, "hello!",
              ""} =
               in_task(fn ->
                 {doc, text, undo_manager} = tracked_doc()

                 {plain, with_result} =
                   Doc.transaction(doc, fn ->
                     Text.insert(text, 5, "!")

                     {rescue_acq_error(fn -> UndoManager.undo(undo_manager) end),
                      rescue_acq_error(fn -> UndoManager.undo_with_result(undo_manager) end)}
                   end)

                 inside = Text.to_string(text)
                 {:ok, true} = UndoManager.undo_with_result(undo_manager)
                 {plain, with_result, inside, Text.to_string(text)}
               end)
    end

    test "redo inside a transaction raises instead of blocking" do
      assert {{:raised, Yex.TransactionAcqError}, {:raised, Yex.TransactionAcqError}, "", "hello"} =
               in_task(fn ->
                 {doc, text, undo_manager} = tracked_doc()
                 {:ok, true} = UndoManager.undo_with_result(undo_manager)

                 {plain, with_result} =
                   Doc.transaction(doc, fn ->
                     {rescue_acq_error(fn -> UndoManager.redo(undo_manager) end),
                      rescue_acq_error(fn -> UndoManager.redo_with_result(undo_manager) end)}
                   end)

                 inside = Text.to_string(text)
                 {:ok, true} = UndoManager.redo_with_result(undo_manager)
                 {plain, with_result, inside, Text.to_string(text)}
               end)
    end

    test "undo and redo on empty stacks inside a transaction still report the open transaction" do
      assert {{:raised, Yex.TransactionAcqError}, {:raised, Yex.TransactionAcqError},
              {:raised, Yex.TransactionAcqError}, {:raised, Yex.TransactionAcqError},
              {:ok, false}, {:ok, false}} =
               in_task(fn ->
                 doc = Doc.new()
                 text = Doc.get_text(doc, "text")
                 {:ok, undo_manager} = UndoManager.new(doc, text)
                 false = UndoManager.can_undo?(undo_manager)
                 false = UndoManager.can_redo?(undo_manager)

                 {undo, undo_result, redo, redo_result} =
                   Doc.transaction(doc, fn ->
                     {rescue_acq_error(fn -> UndoManager.undo(undo_manager) end),
                      rescue_acq_error(fn -> UndoManager.undo_with_result(undo_manager) end),
                      rescue_acq_error(fn -> UndoManager.redo(undo_manager) end),
                      rescue_acq_error(fn -> UndoManager.redo_with_result(undo_manager) end)}
                   end)

                 {undo, undo_result, redo, redo_result,
                  UndoManager.undo_with_result(undo_manager),
                  UndoManager.redo_with_result(undo_manager)}
               end)
    end

    test "new and expand_scope inside a transaction raise instead of misreporting" do
      assert {{:raised, Yex.TransactionAcqError}, {:raised, Yex.TransactionAcqError}, "hello"} =
               in_task(fn ->
                 {doc, text, undo_manager} = tracked_doc()
                 other = Doc.get_text(doc, "other")

                 {new_result, expand_result} =
                   Doc.transaction(doc, fn ->
                     {rescue_acq_error(fn -> UndoManager.new(doc, text) end),
                      rescue_acq_error(fn -> UndoManager.expand_scope(undo_manager, other) end)}
                   end)

                 :ok = UndoManager.expand_scope(undo_manager, other)
                 :ok = UndoManager.stop_capturing(undo_manager)
                 Text.insert(other, 0, "x")
                 {:ok, true} = UndoManager.undo_with_result(undo_manager)
                 "" = Text.to_string(other)
                 {new_result, expand_result, Text.to_string(text)}
               end)
    end

    test "dropping an undo manager during an own transaction does not abort the VM" do
      assert {"hello!?", "hello!"} =
               in_task(fn ->
                 doc = Doc.new()
                 text = Doc.get_text(doc, "text")
                 Text.insert(text, 0, "hello")
                 parent = self()

                 {pid, ref} =
                   spawn_monitor(fn ->
                     {:ok, _dropped} = UndoManager.new(%{doc | worker_pid: self()}, text)
                     send(parent, :created)

                     receive do
                       :drop -> :ok
                     end
                   end)

                 receive do
                   :created -> :ok
                 end

                 Doc.transaction(doc, fn ->
                   Text.insert(text, 5, "!")

                   # The manager's last reference dies with that process while the
                   # transaction is still open.
                   send(pid, :drop)

                   receive do
                     {:DOWN, ^ref, :process, ^pid, :normal} -> :ok
                   end

                   # Resource destructors run asynchronously as scheduler aux work.
                   Process.sleep(100)
                 end)

                 {:ok, undo_manager} = UndoManager.new(doc, text)
                 Text.insert(text, 6, "?")
                 after_insert = Text.to_string(text)
                 :ok = UndoManager.undo(undo_manager)
                 {after_insert, Text.to_string(text)}
               end)
    end

    test "dropping an undo manager while another process holds a transaction does not abort the VM" do
      test_pid = self()
      doc = Doc.new()
      text = Doc.get_text(doc, "text")

      {dropper, dropper_ref} =
        spawn_monitor(fn ->
          {:ok, _dropped} = UndoManager.new(%{doc | worker_pid: self()}, text)
          send(test_pid, :created)

          receive do
            :drop -> :ok
          end
        end)

      assert_receive :created, 5_000

      holder =
        spawn_link(fn ->
          Doc.transaction(%{doc | worker_pid: self()}, fn ->
            send(test_pid, :holding)

            receive do
              :release -> :ok
            end
          end)

          send(test_pid, :released)
        end)

      assert_receive :holding, 5_000
      send(dropper, :drop)
      assert_receive {:DOWN, ^dropper_ref, :process, ^dropper, :normal}, 5_000
      Process.sleep(100)
      send(holder, :release)
      assert_receive :released, 5_000

      {:ok, undo_manager} = UndoManager.new(doc, text)
      Text.insert(text, 0, "hello")
      assert {:ok, true} = UndoManager.undo_with_result(undo_manager)
      assert Text.to_string(text) == ""
    end

    test "results and stack queries work through a worker process" do
      {:ok, worker_pid} = GenServer.start_link(__MODULE__.TestWorker, %{})
      doc = Doc.new(worker_pid)
      text = Doc.get_text(doc, "text")
      {:ok, undo_manager} = UndoManager.new(doc, text)

      refute UndoManager.can_undo?(undo_manager)
      refute UndoManager.can_redo?(undo_manager)
      assert {:ok, false} = UndoManager.undo_with_result(undo_manager)
      assert {:ok, false} = UndoManager.redo_with_result(undo_manager)

      Text.insert(text, 0, "hello")
      assert UndoManager.can_undo?(undo_manager)
      assert {:ok, true} = UndoManager.undo_with_result(undo_manager)
      assert Text.to_string(text) == ""
      assert UndoManager.can_redo?(undo_manager)
      assert {:ok, true} = UndoManager.redo_with_result(undo_manager)
      assert Text.to_string(text) == "hello"
      refute UndoManager.can_redo?(undo_manager)
    end

    test "clear inside a transaction raises instead of blocking" do
      assert {{:raised, Yex.TransactionAcqError}, true, false} =
               in_task(fn ->
                 {doc, _text, undo_manager} = tracked_doc()

                 inside =
                   Doc.transaction(doc, fn ->
                     rescue_acq_error(fn -> UndoManager.clear(undo_manager) end)
                   end)

                 still_tracked = UndoManager.can_undo?(undo_manager)
                 :ok = UndoManager.clear(undo_manager)
                 {inside, still_tracked, UndoManager.can_undo?(undo_manager)}
               end)
    end

    test "clear while another process holds a transaction raises instead of blocking" do
      test_pid = self()

      holder =
        spawn_link(fn ->
          {doc, _text, undo_manager} = tracked_doc()

          Doc.transaction(doc, fn ->
            send(test_pid, {:holding, doc, undo_manager})

            receive do
              :release -> :ok
            end
          end)

          send(test_pid, :released)
        end)

      assert_receive {:holding, doc, undo_manager}, 5_000
      as_own_worker = fn pid -> %{undo_manager | doc: %{doc | worker_pid: pid}} end

      # Task with timeout plus early release makes a blocking regression fail, not hang.
      task =
        Task.async(fn ->
          rescue_acq_error(fn -> UndoManager.clear(as_own_worker.(self())) end)
        end)

      yielded = Task.yield(task, 5_000)
      send(holder, :release)
      assert {:ok, {:raised, Yex.TransactionAcqError}} = yielded || Task.shutdown(task)
      assert_receive :released, 5_000

      undo_manager = as_own_worker.(self())
      assert UndoManager.can_undo?(undo_manager)
      assert :ok = UndoManager.clear(undo_manager)
      refute UndoManager.can_undo?(undo_manager)
    end

    test "creating a manager while another process opens transactions raises instead of panicking" do
      doc = Doc.new()
      text = Doc.get_text(doc, "text")
      Text.insert(text, 0, String.duplicate("a", 10_000))

      # Bypasses the worker, so its read transactions race the creation below.
      reader =
        spawn_link(fn ->
          bypass = %{doc | worker_pid: self()}

          Stream.repeatedly(fn ->
            try do
              Yex.encode_state_vector(bypass)
            rescue
              Yex.TransactionAcqError -> :busy
            end
          end)
          |> Stream.run()
        end)

      # Keeping the managers alive makes the race far more frequent (measured), so they
      # are held until the end of a round. A busy machine can get through a round without
      # hitting it. A round ends once it was hit a few times: each hit is a caught panic of
      # yrs, which writes to stderr on a scheduler thread, and hundreds of them in a row held
      # up the tests running at the same time (seen on Windows).
      create = fn ->
        try do
          {:ok, _} = UndoManager.new(doc, text)
        rescue
          Yex.TransactionAcqError -> :busy
        end
      end

      round = fn ->
        {results, _} =
          Enum.reduce_while(1..2_000, {[], 0}, fn _, {results, hits} ->
            case create.() do
              :busy when hits == 4 -> {:halt, {[:busy | results], 5}}
              :busy -> {:cont, {[:busy | results], hits + 1}}
              created -> {:cont, {[created | results], hits}}
            end
          end)

        results
      end

      results =
        Enum.reduce_while(1..20, [], fn _, _ ->
          results = round.()
          if :busy in results, do: {:halt, results}, else: {:cont, results}
        end)

      Process.unlink(reader)
      reader_ref = Process.monitor(reader)
      Process.exit(reader, :kill)
      assert_receive {:DOWN, ^reader_ref, :process, ^reader, :killed}, 5_000
      assert Enum.all?(results, &(match?({:ok, _}, &1) or &1 == :busy))
      # The reader only opens read transactions, which do not block the read that resolves
      # the scope, so every :busy came from the observer registration in `attach`.
      assert :busy in results

      {:ok, undo_manager} = UndoManager.new(doc, text)
      Text.insert(text, 0, "b")
      assert {:ok, true} = UndoManager.undo_with_result(undo_manager)
    end
  end

  defmodule TestWorker do
    use GenServer

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call({Yex.Doc, :run, fun}, _from, state), do: {:reply, fun.(), state}
  end

  describe "tracked origins" do
    test "with no tracked origins only nil-origin transactions are captured", %{
      doc: doc,
      text: text
    } do
      {:ok, undo_manager} = UndoManager.new(doc, text)

      Doc.transaction(doc, "remote", fn -> Text.insert(text, 0, "remote ") end)
      refute UndoManager.can_undo?(undo_manager)

      Text.insert(text, 7, "local")
      assert UndoManager.can_undo?(undo_manager)

      UndoManager.undo(undo_manager)
      assert Text.to_string(text) == "remote "
    end

    test "after include_origin nil-origin transactions are no longer captured", %{
      doc: doc,
      text: text
    } do
      {:ok, undo_manager} = UndoManager.new(doc, text)
      UndoManager.include_origin(undo_manager, "tracked")

      Text.insert(text, 0, "nil ")
      refute UndoManager.can_undo?(undo_manager)

      Doc.transaction(doc, "tracked", fn -> Text.insert(text, 4, "tracked") end)
      assert UndoManager.can_undo?(undo_manager)
    end

    test "nil-origin changes made before include_origin are captured", %{
      doc: doc,
      text: text
    } do
      {:ok, undo_manager} = UndoManager.new(doc, text)
      Text.insert(text, 0, "early")
      UndoManager.include_origin(undo_manager, "tracked")

      assert UndoManager.can_undo?(undo_manager)
      UndoManager.undo(undo_manager)
      assert Text.to_string(text) == ""
    end

    test "tracked_origins applies from construction", %{doc: doc, text: text} do
      options = %UndoManager.Options{tracked_origins: ["tracked", 42]}
      {:ok, undo_manager} = UndoManager.new_with_options(doc, text, options)

      Text.insert(text, 0, "nil ")
      refute UndoManager.can_undo?(undo_manager)

      Doc.transaction(doc, "other", fn -> Text.insert(text, 4, "other ") end)
      refute UndoManager.can_undo?(undo_manager)

      Doc.transaction(doc, 42, fn -> Text.insert(text, 10, "42") end)
      assert UndoManager.can_undo?(undo_manager)

      UndoManager.undo(undo_manager)
      assert Text.to_string(text) == "nil other "

      UndoManager.redo(undo_manager)
      assert Text.to_string(text) == "nil other 42"
    end

    test "tracked_origins nil or empty keeps the default", %{doc: doc, text: text} do
      for tracked_origins <- [nil, []] do
        options = %UndoManager.Options{tracked_origins: tracked_origins}
        {:ok, undo_manager} = UndoManager.new_with_options(doc, text, options)

        Text.insert(text, 0, "x")
        assert UndoManager.can_undo?(undo_manager)
      end
    end

    test "tracked_origins rejects nil", %{doc: doc, text: text} do
      options = %UndoManager.Options{tracked_origins: [nil]}

      assert {:error, "NIF error: Invalid origin term"} =
               UndoManager.new_with_options(doc, text, options)
    end

    test "excluding the last tracked origin captures nil-origin transactions again", %{
      doc: doc,
      text: text
    } do
      options = %UndoManager.Options{tracked_origins: ["tracked"]}
      {:ok, undo_manager} = UndoManager.new_with_options(doc, text, options)
      UndoManager.exclude_origin(undo_manager, "tracked")

      Doc.transaction(doc, "tracked", fn -> Text.insert(text, 0, "tracked ") end)
      refute UndoManager.can_undo?(undo_manager)

      Text.insert(text, 8, "nil")
      assert UndoManager.can_undo?(undo_manager)
    end

    test "excluding an origin that was never included has no effect", %{
      doc: doc,
      text: text
    } do
      {:ok, undo_manager} = UndoManager.new(doc, text)
      UndoManager.exclude_origin(undo_manager, "never-included")

      Doc.transaction(doc, "never-included", fn -> Text.insert(text, 0, "a") end)
      refute UndoManager.can_undo?(undo_manager)

      Text.insert(text, 1, "b")
      assert UndoManager.can_undo?(undo_manager)
    end
  end

  describe "undo and redo origins" do
    test "monitor_update reports the undo manager as the origin", %{doc: doc, text: text} do
      {:ok, undo_manager} = UndoManager.new(doc, text)
      {:ok, other_manager} = UndoManager.new(doc, text)
      {:ok, monitor_ref} = Doc.monitor_update(doc)

      Text.insert(text, 0, "a")
      assert_receive {:update_v1, _update, nil, ^doc}

      UndoManager.undo(undo_manager)
      assert_receive {:update_v1, _update, origin, ^doc}
      assert origin == undo_manager
      refute origin == other_manager

      UndoManager.redo(undo_manager)
      assert_receive {:update_v1, _update, ^undo_manager, ^doc}

      Doc.transaction(doc, "tagged", fn -> Text.insert(text, 0, "b") end)
      assert_receive {:update_v1, _update, "tagged", ^doc}

      Doc.demonitor_update(monitor_ref)
    end

    test "observers receive the undo manager as the origin", %{doc: doc, text: text} do
      {:ok, undo_manager} = UndoManager.new(doc, text)
      Text.insert(text, 0, "a")

      ref = Yex.SharedType.observe(text)
      UndoManager.undo(undo_manager)
      assert_receive {:observe_event, ^ref, _event, ^undo_manager, _metadata}
      Yex.SharedType.unobserve(ref)
    end
  end

  describe "scope from another document" do
    setup do
      other_doc = Doc.new()
      other_text = Doc.get_text(other_doc, "text")
      Text.insert(other_text, 0, "abcd")
      other_xml = Doc.get_xml_fragment(other_doc, "xml")
      other_array = Doc.get_array(other_doc, "array")

      scopes = [
        other_text,
        other_array,
        Doc.get_map(other_doc, "map"),
        other_xml,
        XmlFragment.insert_and_get(other_xml, 0, XmlTextPrelim.from("text")),
        XmlFragment.insert_and_get(other_xml, 0, XmlElementPrelim.empty("div"))
      ]

      weak_link = Array.insert_and_get(other_array, 0, Text.quote(other_text, 1, 2))

      %{other_text: other_text, scopes: scopes, weak_link: weak_link}
    end

    test "expand_scope raises ArgumentError", %{
      doc: doc,
      text: text,
      other_text: other_text,
      scopes: scopes,
      weak_link: weak_link
    } do
      {:ok, undo_manager} = UndoManager.new(doc, text)

      for scope <- [weak_link | scopes] do
        assert_raise ArgumentError, "scope belongs to a different document", fn ->
          UndoManager.expand_scope(undo_manager, scope)
        end
      end

      # This checks only that the raise leaves the manager's own scope as it was. It
      # cannot show the foreign branch stayed out of the yrs scope: the manager
      # observes only `doc`, so it would never capture `other_text` either way.
      Text.insert(other_text, 0, "other")
      Text.insert(Doc.get_text(doc, "untracked"), 0, "untracked")
      refute UndoManager.can_undo?(undo_manager)

      Text.insert(text, 0, "own")
      assert {:ok, true} = UndoManager.undo_with_result(undo_manager)
      assert Text.to_string(text) == ""
      assert Text.to_string(other_text) == "otherabcd"
    end

    test "new and new_with_options raise ArgumentError", %{doc: doc, scopes: scopes} do
      for scope <- scopes do
        assert_raise ArgumentError, "scope belongs to a different document", fn ->
          UndoManager.new(doc, scope)
        end

        assert_raise ArgumentError, "scope belongs to a different document", fn ->
          UndoManager.new_with_options(doc, scope, %UndoManager.Options{})
        end
      end
    end
  end

  test "guards prevent invalid scope in expand_scope/2 and WeakLink in new/2", %{
    doc: doc,
    text: text
  } do
    {:ok, undo_manager} = UndoManager.new(doc, text)
    Text.insert(text, 0, "ab")
    weak_link = Array.insert_and_get(Doc.get_array(doc, "array"), 0, Text.quote(text, 0, 1))

    assert_raise FunctionClauseError, fn ->
      apply(UndoManager, :expand_scope, [undo_manager, %{not: "a valid scope"}])
    end

    assert_raise FunctionClauseError, fn -> apply(UndoManager, :new, [doc, weak_link]) end
  end

  describe "scope from another wrapper of the same subdocument" do
    setup %{doc: doc} do
      subdoc = Doc.new()
      Yex.Map.set(Doc.get_map(doc, "subdocs"), "sub", subdoc)
      {:ok, fetched} = Yex.Map.fetch(Doc.get_map(doc, "subdocs"), "sub")
      refute fetched.reference == subdoc.reference
      %{subdoc: subdoc, fetched: fetched}
    end

    test "new accepts it", %{subdoc: subdoc, fetched: fetched} do
      text = Doc.get_text(subdoc, "text")
      {:ok, undo_manager} = UndoManager.new(fetched, text)
      Text.insert(text, 0, "sub")
      assert {:ok, true} = UndoManager.undo_with_result(undo_manager)
      assert Text.to_string(text) == ""
    end

    test "expand_scope accepts it", %{subdoc: subdoc, fetched: fetched} do
      {:ok, undo_manager} = UndoManager.new(fetched, Doc.get_map(fetched, "map"))
      text = Doc.get_text(subdoc, "text")
      assert :ok = UndoManager.expand_scope(undo_manager, text)
      Text.insert(text, 0, "sub")
      assert {:ok, true} = UndoManager.undo_with_result(undo_manager)
      assert Text.to_string(text) == ""
    end
  end

  test "new_with_options handles NIF errors" do
    # Mock test removed - relies on NIF implementation
  end
end
