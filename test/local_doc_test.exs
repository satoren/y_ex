defmodule Yex.LocalDocTest do
  use ExUnit.Case, async: true
  alias Yex.{LocalDoc, LocalDocUndo}
  alias Yex.LocalDocEvents, as: Events
  doctest LocalDoc
  doctest LocalDoc.Text
  doctest LocalDoc.Array
  doctest LocalDoc.Map
  doctest LocalDoc.XmlFragment

  @t LocalDoc.text("t")
  @a LocalDoc.array("a")
  @m LocalDoc.map("m")
  @x LocalDoc.xml_fragment("x")

  test "syncs with a process-backed Yex.Doc in both directions" do
    local =
      LocalDoc.new(client_id: 10)
      |> LocalDoc.Text.insert(@t, 0, "hello")
      |> LocalDoc.Array.insert_list(@a, 0, [1, "two"])
      |> LocalDoc.Map.set(@m, "k", %{"x" => 1})

    doc = Yex.Doc.new()
    {:ok, u} = LocalDoc.encode_state_as_update(local)
    :ok = Yex.apply_update(doc, u)
    assert Yex.Text.to_string(Yex.Doc.get_text(doc, "t")) == "hello"
    assert Yex.Array.to_list(Yex.Doc.get_array(doc, "a")) == [1.0, "two"]

    Yex.Text.insert(Yex.Doc.get_text(doc, "t"), 5, " world")
    sv = LocalDoc.encode_state_vector(local)
    {:ok, diff} = Yex.encode_state_as_update(doc, sv)
    {:ok, local} = LocalDoc.apply_update(local, diff)
    assert LocalDoc.Text.to_string(local, @t) == "hello world"
    assert LocalDoc.Map.to_map(local, @m) == %{"k" => %{"x" => 1}}

    assert LocalDoc.encode_state_as_update!(local, sv) ==
             elem(LocalDoc.encode_state_as_update(local, sv), 1)

    assert_raise ArgumentError, ~r/malformed state vector/, fn ->
      LocalDoc.encode_state_as_update!(local, <<255>>)
    end
  end

  test "transaction commits once and deletes" do
    doc =
      LocalDoc.new()
      |> LocalDoc.transaction(fn d ->
        Enum.reduce(1..100, d, fn i, d -> LocalDoc.Text.insert(d, @t, i - 1, "x") end)
      end)
      |> LocalDoc.Text.delete(@t, 10, 80)

    assert LocalDoc.Text.length(doc, @t) == 20
    assert {:error, {:encoding_exception, _}} = LocalDoc.apply_update(doc, <<1, 2, 3>>)
  end

  describe "transaction_with_update/3" do
    test "returns exactly the change, which brings a synced peer up to date" do
      doc = LocalDoc.new(client_id: 1) |> LocalDoc.Text.insert(@t, 0, "hello world")
      {:ok, state} = LocalDoc.encode_state_as_update(doc)
      {:ok, peer} = LocalDoc.apply_update(LocalDoc.new(client_id: 2), state)
      sv = LocalDoc.encode_state_vector(doc)

      {doc, update} =
        LocalDoc.transaction_with_update(doc, fn d ->
          d
          |> LocalDoc.Text.insert(@t, 11, "!")
          |> LocalDoc.Text.delete(@t, 0, 6)
          |> LocalDoc.Map.set(@m, "k", 1)
          |> LocalDoc.Array.push(@a, "x")
        end)

      # no earlier delete exists, so it equals the diff against the state before it
      assert LocalDoc.encode_state_as_update(doc, sv) == {:ok, update}

      {:ok, peer} = LocalDoc.apply_update(peer, update)
      assert LocalDoc.Text.to_string(peer, @t) == "world!"
      assert LocalDoc.Map.to_map(peer, @m) == %{"k" => 1.0}
      assert LocalDoc.Array.to_list(peer, @a) == ["x"]
    end

    test "a delete alone gives an update, no change gives nil" do
      doc = LocalDoc.new() |> LocalDoc.Text.insert(@t, 0, "abc")
      {:ok, state} = LocalDoc.encode_state_as_update(doc)
      {:ok, peer} = LocalDoc.apply_update(LocalDoc.new(), state)

      {doc, update} = LocalDoc.transaction_with_update(doc, &LocalDoc.Text.delete(&1, @t, 0, 1))
      {:ok, peer} = LocalDoc.apply_update(peer, update)
      assert LocalDoc.Text.to_string(peer, @t) == "bc"

      assert {_, nil} = LocalDoc.transaction_with_update(doc, & &1)
      assert {_, nil} = LocalDoc.transaction_with_update(doc, &LocalDoc.Map.delete(&1, @m, "k"))
    end

    test "is the update a Yex.Doc in the same state broadcasts" do
      {:ok, state} =
        LocalDoc.new(client_id: 7)
        |> LocalDoc.Text.insert(@t, 0, "abcdef")
        |> LocalDoc.Text.delete(@t, 1, 1)
        |> LocalDoc.encode_state_as_update()

      doc = Yex.Doc.with_options(%Yex.Doc.Options{client_id: 8})
      :ok = Yex.apply_update(doc, state)
      {:ok, _} = Yex.Doc.monitor_update(doc)
      :ok = Yex.Text.insert(Yex.Doc.get_text(doc, "t"), 2, "Z")
      assert_receive {:update_v1, broadcast, _, _}

      {:ok, local} = LocalDoc.apply_update(LocalDoc.new(client_id: 8), state)

      assert {_, ^broadcast} =
               LocalDoc.transaction_with_update(local, &LocalDoc.Text.insert(&1, @t, 2, "Z"))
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

    list = LocalDoc.Array.to_list(doc, @a)
    assert %LocalDoc.Map{} = List.last(list)
    assert LocalDoc.to_json(doc, @a) == [1.0, nil, %{"x" => [1.0]}, %{"nested" => "hi"}]
    assert LocalDoc.Array.length(doc, @a) == length(list)

    for i <- -6..6,
        do: assert(LocalDoc.Array.fetch(doc, @a, i) == Enum.fetch(list, i))

    map = LocalDoc.Map.to_map(doc, @m)
    assert %{"nil" => nil, "k" => "new", "arr" => %LocalDoc.Array{}} = map
    assert LocalDoc.to_json(doc, @m)["arr"] == [1.0, true]

    for k <- ["nil", "k", "arr", "gone", "never"] do
      assert LocalDoc.Map.fetch(doc, @m, k) == Map.fetch(map, k)
      assert LocalDoc.Map.get(doc, @m, k, :none) == Map.get(map, k, :none)
      assert LocalDoc.Map.has_key?(doc, @m, k) == Map.has_key?(map, k)
    end

    assert LocalDoc.Array.get(doc, @a, 99, :none) == :none
    none = LocalDoc.array("none")
    assert LocalDoc.Array.fetch(doc, none, 0) == :error
    assert LocalDoc.Array.length(doc, none) == 0
    assert LocalDoc.Map.fetch(doc, LocalDoc.map("none"), "k") == :error
  end

  defp copy(doc) do
    {:ok, u} = LocalDoc.encode_state_as_update(doc)
    {:ok, copy} = LocalDoc.apply_update(LocalDoc.new(), u)
    copy
  end

  test "nested types come out as their own struct and are edited through it" do
    doc =
      LocalDoc.new()
      |> LocalDoc.Map.set(@m, "list", Yex.ArrayPrelim.from([1]))
      |> LocalDoc.Map.set(@m, "plain", 1)

    assert {:ok, %LocalDoc.Array{id: {:nested, _, _} = id} = list} =
             LocalDoc.Map.fetch(doc, @m, "list")

    assert LocalDoc.resolve(doc, id) == {:ok, list}
    assert LocalDoc.Map.to_map(doc, @m) == %{"list" => list, "plain" => 1.0}

    {doc, %LocalDoc.Map{} = item} =
      LocalDoc.Array.insert_and_get(doc, list, -1, Yex.MapPrelim.from(%{}))

    doc = LocalDoc.Map.set(doc, item, "done", true)
    assert LocalDoc.Array.to_list(doc, list) == [1.0, item]
    assert LocalDoc.to_json(doc, @m) == %{"list" => [1.0, %{"done" => true}], "plain" => 1.0}
    assert LocalDoc.json_path(doc, "$.m.list[1].done") == {:ok, [true]}
    assert LocalDoc.json_path(doc, "$.m.list[1]") == {:ok, [item]}

    # the struct means the same type in another replica
    assert LocalDoc.Map.to_map(copy(doc), item) == %{"done" => true}

    doc = LocalDoc.Map.delete(doc, @m, "list")
    refute LocalDoc.alive?(doc, list)
    assert LocalDoc.resolve(doc, id) == {:error, :deleted}

    assert_raise Yex.DeletedSharedTypeError, "Array has been deleted", fn ->
      LocalDoc.Array.push(doc, list, 1)
    end
  end

  test "a type is only accepted as what it is" do
    doc = LocalDoc.new() |> LocalDoc.Text.insert(@t, 0, "x")

    # not the module's struct (apply/3 hides the mistake from the compiler)
    for {mod, fun, args} <- [
          {LocalDoc.Map, :set, [doc, @t, "k", 1]},
          {LocalDoc.Map, :set, [doc, "m", "k", 1]},
          {LocalDoc.Map, :set, [doc, @m, :k, 1]},
          {LocalDoc.Text, :insert, [doc, @a, 0, "x"]},
          {LocalDoc, :to_json, [doc, "t"]},
          {LocalDoc, :changes, [doc, doc, %Yex.Text{doc: nil, reference: <<0, "t">>}]}
        ],
        do: assert_raise(FunctionClauseError, fn -> apply(mod, fun, args) end)

    # the root exists as another kind
    message = ~s({:root, "t"} is a Text, not a Map)

    assert_raise ArgumentError, message, fn ->
      LocalDoc.Map.set(doc, LocalDoc.map("t"), "k", 1)
    end

    assert_raise ArgumentError, message, fn -> LocalDoc.Map.to_map(doc, LocalDoc.map("t")) end

    # a root that only arrived through an update takes the kind it is first used as
    assert LocalDoc.roots(copy(doc)) == [{"t", :untyped}]
    assert LocalDoc.Text.to_string(copy(doc), @t) == "x"

    assert_raise MatchError, fn -> LocalDoc.transaction(doc, fn _ -> :ok end) end
  end

  test "formatted text, embeds, snapshots and sticky indexes" do
    doc =
      LocalDoc.new(skip_gc: true)
      |> LocalDoc.Text.insert(@t, 0, "hello")
      |> LocalDoc.Text.format(@t, 0, 2, %{"bold" => true})
      |> LocalDoc.Text.insert(@t, -1, "!", %{"em" => true})
      |> LocalDoc.Text.insert_embed(@t, -1, %{"img" => "x"})

    expected = [
      %{insert: "he", attributes: %{"bold" => true}},
      %{insert: "llo"},
      %{insert: "!", attributes: %{"em" => true}},
      %{insert: %{"img" => "x"}}
    ]

    assert LocalDoc.Text.to_delta(doc, @t) == expected

    sticky = LocalDoc.sticky_index(doc, @t, 3, :after)
    %LocalDoc.Snapshot{} = snapshot = LocalDoc.snapshot(doc)
    doc = LocalDoc.Text.apply_delta(doc, @t, [%{insert: "ab"}, %{delete: 1}])
    assert {:ok, %{index: 4}} = LocalDoc.sticky_index_offset(doc, sticky)

    assert LocalDoc.Text.to_delta(doc, @t, snapshot, nil) == expected
    {:ok, old} = LocalDoc.encode_state_from_snapshot(doc, snapshot)
    {:ok, old} = LocalDoc.apply_update(LocalDoc.new(), old)
    assert LocalDoc.Text.to_delta(old, @t) == expected
  end

  test "xml nodes" do
    alias LocalDoc.{XmlElement, XmlFragment, XmlText}

    p = Yex.XmlElementPrelim.new("p", [Yex.XmlTextPrelim.from("hi")])
    {doc, %XmlElement{} = p} = XmlFragment.insert_and_get(LocalDoc.new(), @x, 0, p)
    doc = XmlElement.set_attribute(doc, p, "id", "1")
    doc = XmlFragment.insert(doc, @x, -1, Yex.XmlElementPrelim.new("hr", []))

    [^p, %XmlElement{} = hr] = XmlFragment.children(doc, @x)
    [%XmlText{} = text] = XmlElement.children(doc, p)
    doc = XmlText.insert(doc, text, -1, "!")

    assert XmlFragment.to_string(doc, @x) == ~s(<p id="1">hi!</p><hr></hr>)
    assert XmlElement.to_string(doc, p) == ~s(<p id="1">hi!</p>)
    assert XmlText.to_string(doc, text) == "hi!"
    assert XmlFragment.descendants(doc, @x) == [p, text, hr]
    assert XmlFragment.elements(doc, @x, "HR") == [hr]
    assert XmlFragment.child_index(doc, @x, hr) == 1
    assert XmlFragment.child_index(doc, @x, text) == nil
    assert XmlFragment.fetch(doc, @x, -1) == {:ok, hr}
    assert XmlFragment.fetch(doc, @x, 2) == :error
    assert XmlElement.next_sibling(doc, p) == hr
    assert XmlElement.previous_sibling(doc, p) == nil
    assert XmlText.parent(doc, text) == p
    assert XmlElement.parent(doc, p) == @x
    assert XmlElement.tag(doc, p) == "p"
    assert XmlElement.attributes(doc, p) == %{"id" => "1"}
    assert XmlElement.attribute(doc, p, "none") == nil
    assert doc |> XmlFragment.delete(@x, 0, 1) |> XmlFragment.to_string(@x) == "<hr></hr>"
  end

  test "events are taken from the document and nothing is sent" do
    {doc, _} = Events.observe(LocalDoc.new(), @m, :shallow)
    {doc, deep} = Events.observe_deep(doc, @m, :deep)
    {doc, _} = Events.monitor(doc, :update_v1, :update)

    {doc, update} =
      LocalDoc.transaction_with_update(doc, :me, fn d ->
        LocalDoc.Map.set(d, @m, "t", Yex.TextPrelim.from("a"))
      end)

    {doc, events} = Events.take_events(doc)

    assert [
             {:shallow, %Yex.MapEvent{target: @m, keys: keys}, :me},
             {:deep, [%Yex.MapEvent{path: []}], :me},
             {:update, ^update, :me}
           ] = events

    assert keys == %{"t" => %{action: :add, new_value: LocalDoc.Map.get(doc, @m, "t")}}

    {:ok, %LocalDoc.Text{} = t} = LocalDoc.Map.fetch(doc, @m, "t")
    doc = LocalDoc.Text.insert(doc, t, 1, "b")

    assert {doc, [{:deep, [%Yex.TextEvent{target: ^t, path: ["t"]}], nil}, {:update, _, nil}]} =
             Events.take_events(doc)

    doc = doc |> Events.unsubscribe(deep) |> LocalDoc.Text.insert(t, 0, "c")
    assert {doc, [{:update, _, nil}]} = Events.take_events(doc)
    assert {_, []} = Events.take_events(doc)
    refute_received _
  end

  test "undo tracks its scope and origins" do
    opts = %Yex.UndoManager.Options{tracked_origins: [:me], capture_timeout: 0}
    {doc, um} = LocalDocUndo.new(LocalDoc.new(), @t, opts)
    {doc, _} = Events.observe_undo(doc, um, :undo)

    doc =
      doc
      |> LocalDoc.transaction(:me, &LocalDoc.Text.insert(&1, @t, 0, "mine"))
      |> LocalDoc.transaction(:other, &LocalDoc.Text.insert(&1, @t, 0, "theirs "))

    assert LocalDocUndo.stack_sizes(doc, um) == %{undo: 1, redo: 0}

    assert {doc, [{:undo, %Yex.UndoManager.StackItemEvent{type: :added, item: item}, :me}]} =
             Events.take_events(doc)

    {:ok, doc} = LocalDocUndo.put_meta(doc, um, item, :cursor)
    assert LocalDocUndo.get_meta(doc, um, item) == {:ok, :cursor}
    assert LocalDocUndo.get_meta(doc, um, -1) == {:error, :not_found}

    {undone, true} = LocalDocUndo.undo(doc, um)
    assert LocalDoc.Text.to_string(undone, @t) == "theirs "
    assert {^undone, false} = LocalDocUndo.undo(undone, um)
    {redone, true} = LocalDocUndo.redo(undone, um)
    assert LocalDoc.Text.to_string(redone, @t) == "theirs mine"

    # the document is a value: the one before the undo is untouched
    assert LocalDoc.Text.to_string(doc, @t) == "theirs mine"
    assert LocalDocUndo.clear(doc, um) |> LocalDocUndo.stack_sizes(um) == %{undo: 0, redo: 0}

    assert_raise Yex.TransactionAcqError, fn ->
      LocalDoc.transaction(doc, fn d -> d |> LocalDocUndo.undo(um) |> elem(0) end)
    end
  end

  test "a sub document is only its guid, without a process" do
    parent = Yex.Doc.new()
    sub = Yex.Doc.with_options(%Yex.Doc.Options{guid: "sub-1"})
    Yex.Map.set(Yex.Doc.get_map(parent, "m"), "sub", sub)
    {:ok, u} = Yex.encode_state_as_update(parent)

    {doc, _} = Events.monitor(LocalDoc.new(), :subdocs, :sub)
    {:links, links} = Process.info(self(), :links)
    {:monitored_by, monitors} = Process.info(self(), :monitored_by)
    {:ok, doc} = LocalDoc.apply_update(doc, u)
    # a document process monitors its creator
    assert Process.info(self(), :links) == {:links, links}
    assert Process.info(self(), :monitored_by) == {:monitored_by, monitors}

    assert LocalDoc.subdocs(doc) == [%LocalDoc.Subdoc{guid: "sub-1"}]
    assert LocalDoc.Map.get(doc, @m, "sub") == %LocalDoc.Subdoc{guid: "sub-1"}

    assert {doc, [{:sub, %{added: [%LocalDoc.Subdoc{guid: "sub-1"}]}, _}]} =
             Events.take_events(doc)

    doc = LocalDoc.Map.delete(doc, @m, "sub")

    assert {_, [{:sub, %{removed: [%LocalDoc.Subdoc{guid: "sub-1"}]}, _}]} =
             Events.take_events(doc)

    assert_raise ArgumentError, ~r/put in a %Yex.LocalDoc.Subdoc/, fn ->
      LocalDoc.Map.set(doc, @m, "sub", Yex.Doc.new())
    end
  end

  test "v2 updates and pending structs" do
    doc = LocalDoc.new() |> LocalDoc.Text.insert(@t, 0, "one")
    sv = LocalDoc.encode_state_vector(doc, :v2)
    doc = LocalDoc.Text.insert(doc, @t, 3, " two")
    {:ok, all} = LocalDoc.encode_state_as_update(doc, nil, :v2)
    {:ok, peer} = LocalDoc.apply_update(LocalDoc.new(), all, :v2)
    assert LocalDoc.Text.to_string(peer, @t) == "one two"

    {:ok, diff} = LocalDoc.encode_state_as_update(doc, sv, :v2)
    {:ok, waiting} = LocalDoc.apply_update(LocalDoc.new(), diff, :v2)
    assert LocalDoc.Text.to_string(waiting, @t) == ""
    assert is_binary(LocalDoc.pending_update(waiting))
    assert LocalDoc.pending_delete_set(waiting) == nil
    assert {pruned, <<_, _::binary>>} = LocalDoc.prune_pending(waiting)
    assert {^pruned, nil} = LocalDoc.prune_pending(pruned)
    {:ok, waiting} = LocalDoc.apply_update(waiting, all, :v2)
    assert LocalDoc.Text.to_string(waiting, @t) == "one two"
    assert LocalDoc.pending_update(waiting) == nil
  end

  test "weak links quote a range" do
    doc = LocalDoc.new() |> LocalDoc.Text.insert(@t, 0, "hello world")

    {doc, link} =
      LocalDoc.Array.insert_and_get(doc, @a, 0, LocalDoc.Text.quote_range(doc, @t, 0, 5))

    doc = LocalDoc.Text.insert(doc, @t, 1, "_")
    assert LocalDoc.WeakLink.to_string(doc, link) == "h_ello"
    assert LocalDoc.Text.quote_range(doc, @t, 50, 1) == {:error, :out_of_bounds}
  end
end
