defmodule Yex.LocalDocTest do
  use ExUnit.Case, async: true
  alias Yex.LocalDoc
  doctest LocalDoc

  test "syncs with a process-backed Yex.Doc in both directions" do
    local =
      LocalDoc.new(client_id: 10)
      |> LocalDoc.text_insert("t", 0, "hello")
      |> LocalDoc.array_insert_list("a", 0, [1, "two"])
      |> LocalDoc.map_set("m", "k", %{"x" => 1})

    doc = Yex.Doc.new()
    {:ok, u} = LocalDoc.encode_state_as_update(local)
    :ok = Yex.apply_update(doc, u)
    assert Yex.Text.to_string(Yex.Doc.get_text(doc, "t")) == "hello"
    assert Yex.Array.to_list(Yex.Doc.get_array(doc, "a")) == [1.0, "two"]

    Yex.Text.insert(Yex.Doc.get_text(doc, "t"), 5, " world")
    {:ok, sv} = LocalDoc.encode_state_vector(local)
    {:ok, diff} = Yex.encode_state_as_update(doc, sv)
    {:ok, local} = LocalDoc.apply_update(local, diff)
    assert LocalDoc.text_to_string(local, "t") == "hello world"
    assert LocalDoc.map_to_map(local, "m") == %{"k" => %{"x" => 1}}
  end

  test "transaction commits once and deletes" do
    doc =
      LocalDoc.new()
      |> LocalDoc.transaction(fn d ->
        Enum.reduce(1..100, d, fn i, d -> LocalDoc.text_insert(d, "t", i - 1, "x") end)
      end)
      |> LocalDoc.text_delete("t", 10, 80)

    assert LocalDoc.text_length(doc, "t") == 20
    assert {:error, {:encoding_exception, _}} = LocalDoc.apply_update(doc, <<1, 2, 3>>)
  end

  describe "transaction_with_update/3" do
    test "returns exactly the change, which brings a synced peer up to date" do
      doc = LocalDoc.new(client_id: 1) |> LocalDoc.text_insert("t", 0, "hello world")
      {:ok, state} = LocalDoc.encode_state_as_update(doc)
      {:ok, peer} = LocalDoc.apply_update(LocalDoc.new(client_id: 2), state)
      {:ok, sv} = LocalDoc.encode_state_vector(doc)

      {doc, update} =
        LocalDoc.transaction_with_update(doc, fn d ->
          d
          |> LocalDoc.text_insert("t", 11, "!")
          |> LocalDoc.text_delete("t", 0, 6)
          |> LocalDoc.map_set("m", "k", 1)
          |> LocalDoc.array_push("a", "x")
        end)

      # no earlier delete exists, so it equals the diff against the state before it
      assert LocalDoc.encode_state_as_update(doc, sv) == {:ok, update}

      {:ok, peer} = LocalDoc.apply_update(peer, update)
      assert LocalDoc.text_to_string(peer, "t") == "world!"
      assert LocalDoc.map_to_map(peer, "m") == %{"k" => 1.0}
      assert LocalDoc.array_to_list(peer, "a") == ["x"]
    end

    test "a delete alone gives an update, no change gives nil" do
      doc = LocalDoc.new() |> LocalDoc.text_insert("t", 0, "abc")
      {:ok, state} = LocalDoc.encode_state_as_update(doc)
      {:ok, peer} = LocalDoc.apply_update(LocalDoc.new(), state)

      {doc, update} = LocalDoc.transaction_with_update(doc, &LocalDoc.text_delete(&1, "t", 0, 1))
      {:ok, peer} = LocalDoc.apply_update(peer, update)
      assert LocalDoc.text_to_string(peer, "t") == "bc"

      assert {_, nil} = LocalDoc.transaction_with_update(doc, & &1)
      assert {_, nil} = LocalDoc.transaction_with_update(doc, &LocalDoc.map_delete(&1, "m", "k"))
    end

    test "is the update a Yex.Doc in the same state broadcasts" do
      {:ok, state} =
        LocalDoc.new(client_id: 7)
        |> LocalDoc.text_insert("t", 0, "abcdef")
        |> LocalDoc.text_delete("t", 1, 1)
        |> LocalDoc.encode_state_as_update()

      doc = Yex.Doc.with_options(%Yex.Doc.Options{client_id: 8})
      :ok = Yex.apply_update(doc, state)
      {:ok, _} = Yex.Doc.monitor_update(doc)
      :ok = Yex.Text.insert(Yex.Doc.get_text(doc, "t"), 2, "Z")
      assert_receive {:update_v1, broadcast, _, _}

      {:ok, local} = LocalDoc.apply_update(LocalDoc.new(client_id: 8), state)

      assert {_, ^broadcast} =
               LocalDoc.transaction_with_update(local, &LocalDoc.text_insert(&1, "t", 2, "Z"))
    end
  end

  test "single reads agree with the whole array and map" do
    source = Yex.Doc.new()
    a = Yex.Doc.get_array(source, "a")
    Yex.Array.insert_list(a, 0, [1, "two", nil, %{"x" => [1]}])
    Yex.Array.push(a, Yex.MapPrelim.from(%{"nested" => Yex.TextPrelim.from("hi")}))
    Yex.Array.delete(a, 1)
    m = Yex.Doc.get_map(source, "m")
    Yex.Map.set(m, "nil", nil)
    Yex.Map.set(m, "k", "old")
    Yex.Map.set(m, "k", "new")
    Yex.Map.set(m, "arr", Yex.ArrayPrelim.from([1, true]))
    Yex.Map.set(m, "gone", 1)
    Yex.Map.delete(m, "gone")

    {:ok, u} = Yex.encode_state_as_update(source)
    {:ok, doc} = LocalDoc.apply_update(LocalDoc.new(), u)

    list = LocalDoc.array_to_list(doc, "a")
    assert List.last(list) == %{"nested" => "hi"}
    assert LocalDoc.array_length(doc, "a") == length(list)

    for i <- -6..6,
        do: assert(LocalDoc.array_fetch(doc, "a", i) == Enum.fetch(list, i))

    map = LocalDoc.map_to_map(doc, "m")
    assert map == %{"nil" => nil, "k" => "new", "arr" => [1.0, true]}

    for k <- ["nil", "k", "arr", "gone", "never"] do
      assert LocalDoc.map_fetch(doc, "m", k) == Map.fetch(map, k)
      assert LocalDoc.map_get(doc, "m", k, :none) == Map.get(map, k, :none)
      assert LocalDoc.map_has_key?(doc, "m", k) == Map.has_key?(map, k)
    end

    assert LocalDoc.array_get(doc, "a", 99, :none) == :none
    assert LocalDoc.array_fetch(doc, "missing", 0) == :error
    assert LocalDoc.array_length(doc, "missing") == 0
    assert LocalDoc.map_fetch(doc, "missing", "k") == :error
  end

  defp copy(doc, opts \\ []) do
    {:ok, u} = LocalDoc.encode_state_as_update(doc)
    {:ok, copy} = LocalDoc.apply_update(LocalDoc.new(opts), u)
    copy
  end

  test "nested types are edited by reference" do
    doc =
      LocalDoc.new()
      |> LocalDoc.map_set("m", "list", Yex.ArrayPrelim.from([1]))
      |> LocalDoc.map_set("m", "plain", 1)

    {:ok, list} = LocalDoc.fetch_ref(doc, "m", "list")
    assert {:nested, _, _} = list
    assert LocalDoc.fetch_ref(doc, "m", "plain") == :error
    assert LocalDoc.fetch_ref(doc, "m", "none") == :error
    assert LocalDoc.resolve(doc, list) == {:ok, list}

    {doc, item} = LocalDoc.array_insert_and_get(doc, list, -1, Yex.MapPrelim.from(%{}))
    doc = LocalDoc.map_set(doc, item, "done", true)
    assert LocalDoc.fetch_ref(doc, list, 1) == {:ok, item}
    assert LocalDoc.to_json(doc, "m") == %{"list" => [1.0, %{"done" => true}], "plain" => 1.0}
    assert LocalDoc.json_path(doc, "$.m.list[1].done") == {:ok, [true]}
    assert LocalDoc.json_path(doc, "$.m.list[1]") == {:ok, [%{"done" => true}]}

    # the reference means the same type in another replica
    assert LocalDoc.map_to_map(copy(doc), item) == %{"done" => true}

    doc = LocalDoc.map_delete(doc, "m", "list")
    refute LocalDoc.alive?(doc, list)
    assert LocalDoc.resolve(doc, list) == {:error, :deleted}

    assert_raise Yex.DeletedSharedTypeError, "Array has been deleted", fn ->
      LocalDoc.array_push(doc, list, 1)
    end
  end

  test "formatted text, embeds and sticky indexes" do
    doc =
      LocalDoc.new(skip_gc: true)
      |> LocalDoc.text_insert("t", 0, "hello")
      |> LocalDoc.text_format("t", 0, 2, %{"bold" => true})
      |> LocalDoc.text_insert("t", -1, "!", %{"em" => true})
      |> LocalDoc.text_insert_embed("t", -1, %{"img" => "x"})

    expected = [
      %{insert: "he", attributes: %{"bold" => true}},
      %{insert: "llo"},
      %{insert: "!", attributes: %{"em" => true}},
      %{insert: %{"img" => "x"}}
    ]

    assert LocalDoc.text_to_delta(doc, "t") == expected

    sticky = LocalDoc.sticky_index(doc, "t", 3, :after)
    snapshot = LocalDoc.snapshot(doc)
    doc = LocalDoc.text_apply_delta(doc, "t", [%{insert: "ab"}, %{delete: 1}])
    assert {:ok, %{index: 4}} = LocalDoc.sticky_index_offset(doc, sticky)

    assert LocalDoc.text_to_delta(doc, "t", snapshot, nil) == expected
    {:ok, old} = LocalDoc.encode_state_from_snapshot(doc, snapshot)
    {:ok, old} = LocalDoc.apply_update(LocalDoc.new(), old)
    assert LocalDoc.text_to_delta(old, "t") == expected
  end

  test "xml nodes are references" do
    doc = LocalDoc.new()
    p = Yex.XmlElementPrelim.new("p", [Yex.XmlTextPrelim.from("hi")])
    {doc, p} = LocalDoc.xml_insert_and_get(doc, "x", 0, p)
    doc = LocalDoc.xml_set_attribute(doc, p, "id", "1")
    doc = LocalDoc.xml_insert(doc, "x", -1, Yex.XmlElementPrelim.new("hr", []))

    [^p, hr] = LocalDoc.xml_children(doc, "x")
    [text] = LocalDoc.xml_children(doc, p)
    doc = LocalDoc.text_insert(doc, text, -1, "!")

    assert LocalDoc.xml_to_string(doc, "x") == ~s(<p id="1">hi!</p><hr></hr>)
    assert LocalDoc.xml_descendants(doc, "x") == [p, text, hr]
    assert LocalDoc.xml_query(doc, "x", "HR") == [hr]
    assert LocalDoc.xml_child_index(doc, "x", hr) == 1
    assert LocalDoc.xml_child_index(doc, "x", text) == nil
    assert LocalDoc.xml_fetch(doc, "x", -1) == {:ok, hr}
    assert LocalDoc.xml_fetch(doc, "x", 2) == :error
    assert LocalDoc.xml_sibling(doc, p, :next) == hr
    assert LocalDoc.xml_sibling(doc, p, :previous) == nil
    assert LocalDoc.xml_parent(doc, text) == p
    assert LocalDoc.xml_tag(doc, p) == "p"
    assert LocalDoc.xml_attributes(doc, p) == %{"id" => "1"}
    assert LocalDoc.xml_delete(doc, "x", 0, 1) |> LocalDoc.xml_to_string("x") == "<hr></hr>"
  end

  test "events are taken from the document and nothing is sent" do
    {doc, _} = LocalDoc.observe(LocalDoc.new(), "m", :shallow)
    {doc, deep} = LocalDoc.observe_deep(doc, "m", :deep)
    {doc, _} = LocalDoc.monitor(doc, :update_v1, :update)

    {doc, update} =
      LocalDoc.transaction_with_update(doc, :me, fn d ->
        LocalDoc.map_set(d, "m", "t", Yex.TextPrelim.from("a"))
      end)

    {doc, events} = LocalDoc.take_events(doc)

    assert [
             {:shallow, %Yex.MapEvent{target: {:root, "m"}, keys: keys}, :me},
             {:deep, [%Yex.MapEvent{path: []}], :me},
             {:update, ^update, :me}
           ] = events

    assert keys == %{"t" => %{action: :add, new_value: "a"}}

    {:ok, t} = LocalDoc.fetch_ref(doc, "m", "t")
    doc = LocalDoc.text_insert(doc, t, 1, "b")

    assert {doc, [{:deep, [%Yex.TextEvent{target: ^t, path: ["t"]}], nil}, {:update, _, nil}]} =
             LocalDoc.take_events(doc)

    doc = doc |> LocalDoc.unsubscribe(deep) |> LocalDoc.text_insert(t, 0, "c")
    assert {doc, [{:update, _, nil}]} = LocalDoc.take_events(doc)
    assert {_, []} = LocalDoc.take_events(doc)
    refute_received _
  end

  test "undo tracks its scope and origins" do
    opts = %Yex.UndoManager.Options{tracked_origins: [:me], capture_timeout: 0}
    {doc, um} = LocalDoc.undo_manager(LocalDoc.new(), "t", opts)
    {doc, _} = LocalDoc.observe_undo(doc, um, :undo)

    doc =
      doc
      |> LocalDoc.transaction(:me, &LocalDoc.text_insert(&1, "t", 0, "mine"))
      |> LocalDoc.transaction(:other, &LocalDoc.text_insert(&1, "t", 0, "theirs "))

    assert LocalDoc.undo_stack_sizes(doc, um) == %{undo: 1, redo: 0}

    assert {doc, [{:undo, %Yex.UndoManager.StackItemEvent{type: :added, item: item}, :me}]} =
             LocalDoc.take_events(doc)

    {:ok, doc} = LocalDoc.undo_put_meta(doc, um, item, :cursor)
    assert LocalDoc.undo_get_meta(doc, um, item) == {:ok, :cursor}
    assert LocalDoc.undo_get_meta(doc, um, -1) == {:error, :not_found}

    {undone, true} = LocalDoc.undo(doc, um)
    assert LocalDoc.text_to_string(undone, "t") == "theirs "
    assert {^undone, false} = LocalDoc.undo(undone, um)
    {redone, true} = LocalDoc.redo(undone, um)
    assert LocalDoc.text_to_string(redone, "t") == "theirs mine"

    # the document is a value: the one before the undo is untouched
    assert LocalDoc.text_to_string(doc, "t") == "theirs mine"
    assert LocalDoc.undo_clear(doc, um) |> LocalDoc.undo_stack_sizes(um) == %{undo: 0, redo: 0}

    assert_raise Yex.TransactionAcqError, fn ->
      LocalDoc.transaction(doc, fn d -> d |> LocalDoc.undo(um) |> elem(0) end)
    end
  end

  test "a sub document is only its guid, without a process" do
    parent = Yex.Doc.new()
    sub = Yex.Doc.with_options(%Yex.Doc.Options{guid: "sub-1"})
    Yex.Map.set(Yex.Doc.get_map(parent, "m"), "sub", sub)
    {:ok, u} = Yex.encode_state_as_update(parent)

    {doc, _} = LocalDoc.monitor(LocalDoc.new(), :subdocs, :sub)
    {:links, links} = Process.info(self(), :links)
    {:monitored_by, monitors} = Process.info(self(), :monitored_by)
    {:ok, doc} = LocalDoc.apply_update(doc, u)
    # a document process monitors its creator
    assert Process.info(self(), :links) == {:links, links}
    assert Process.info(self(), :monitored_by) == {:monitored_by, monitors}

    assert LocalDoc.subdocs(doc) == [%{"guid" => "sub-1"}]
    assert LocalDoc.map_get(doc, "m", "sub") == %{"guid" => "sub-1"}
    assert {doc, [{:sub, %{added: [%{"guid" => "sub-1"}]}, _}]} = LocalDoc.take_events(doc)

    doc = LocalDoc.map_delete(doc, "m", "sub")
    assert {_, [{:sub, %{removed: [%{"guid" => "sub-1"}]}, _}]} = LocalDoc.take_events(doc)

    assert_raise ArgumentError, ~r/only be inserted into another Yex.Doc/, fn ->
      LocalDoc.map_set(doc, "m", "sub", Yex.Doc.new())
    end
  end

  test "v2 updates and pending structs" do
    doc = LocalDoc.new() |> LocalDoc.text_insert("t", 0, "one")
    {:ok, sv} = LocalDoc.encode_state_vector(doc, :v2)
    doc = LocalDoc.text_insert(doc, "t", 3, " two")
    {:ok, all} = LocalDoc.encode_state_as_update(doc, nil, :v2)
    {:ok, peer} = LocalDoc.apply_update(LocalDoc.new(), all, :v2)
    assert LocalDoc.text_to_string(peer, "t") == "one two"

    {:ok, diff} = LocalDoc.encode_state_as_update(doc, sv, :v2)
    {:ok, waiting} = LocalDoc.apply_update(LocalDoc.new(), diff, :v2)
    assert LocalDoc.text_to_string(waiting, "t") == ""
    assert is_binary(LocalDoc.pending_update(waiting))
    assert LocalDoc.pending_delete_set(waiting) == nil
    assert {pruned, <<_, _::binary>>} = LocalDoc.prune_pending(waiting)
    assert {^pruned, nil} = LocalDoc.prune_pending(pruned)
    {:ok, waiting} = LocalDoc.apply_update(waiting, all, :v2)
    assert LocalDoc.text_to_string(waiting, "t") == "one two"
    assert LocalDoc.pending_update(waiting) == nil
  end

  test "weak links quote a range" do
    doc = LocalDoc.new() |> LocalDoc.text_insert("t", 0, "hello world")
    {doc, link} = LocalDoc.array_insert_and_get(doc, "a", 0, LocalDoc.text_quote(doc, "t", 0, 5))
    doc = LocalDoc.text_insert(doc, "t", 1, "_")
    assert LocalDoc.weak_to_string(doc, link) == "h_ello"
    assert LocalDoc.text_quote(doc, "t", 50, 1) == {:error, :out_of_bounds}
  end
end
