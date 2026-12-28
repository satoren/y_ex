defmodule Yex.LocalDocEdgesTest do
  # The edges of the public functions of Yex.LocalDoc and its types: empty and deleted
  # types, ranges without anything in them, and arguments that are refused.
  use ExUnit.Case, async: true
  alias Yex.LocalDoc

  alias Yex.LocalDoc.{
    Array,
    Snapshot,
    StickyIndex,
    Text,
    UndoHistory,
    Update,
    WeakLink,
    XmlElement,
    XmlFragment,
    XmlText
  }

  alias Yex.{
    ArrayPrelim,
    MapPrelim,
    TextPrelim,
    XmlElementPrelim,
    XmlFragmentPrelim,
    XmlTextPrelim
  }

  @t LocalDoc.text("t")
  @a LocalDoc.array("a")
  @m LocalDoc.map("m")
  @x LocalDoc.xml_fragment("x")

  defp doc(opts \\ []), do: LocalDoc.new([client_id: 1] ++ opts)

  defp copy(doc) do
    {:ok, copy} =
      LocalDoc.apply_update(LocalDoc.new(client_id: 99), LocalDoc.encode_state_as_update!(doc))

    copy
  end

  describe "a range with nothing in it" do
    test "deletes nothing" do
      doc = doc() |> Text.insert(@t, 0, "abc") |> Array.insert_list(@a, 0, [1, 2])
      assert doc |> Text.delete(@t, 1, 0) |> Text.to_string(@t) == "abc"
      assert doc |> Text.delete(@t, 3, 1) |> Text.to_string(@t) == "abc"
      assert doc |> Array.delete(@a, 1, 0) |> Array.to_list(@a) == [1.0, 2.0]
      assert doc |> Array.delete(@a, 2, 5) |> Array.to_list(@a) == [1.0, 2.0]
    end

    test "inserts nothing" do
      doc = doc() |> Text.insert(@t, 0, "abc")
      assert LocalDoc.diff(doc, Text.insert(doc, @t, 1, "")) == nil
      assert LocalDoc.diff(doc, Array.insert_list(doc, @a, 0, [])) == nil
    end

    test "cannot be quoted" do
      doc = doc() |> Text.insert(@t, 0, "abc")
      assert Text.quote_range(doc, @t, 3, 1) == {:error, :out_of_bounds}
      assert Array.quote_range(doc, @a, 0, 1) == {:error, :out_of_bounds}
      assert LocalDoc.Map.link(doc, @m, "k") == nil
    end
  end

  describe "a text index" do
    test "of an empty text" do
      index = Text.index(doc(), @t)
      assert Text.slice(index, 0, 5) == ""

      assert %StickyIndex{scope: {:root, "t"}, assoc: :after} =
               Text.sticky_index(index, 0, :after)

      assert_raise ArgumentError, fn -> Text.sticky_index(index, 1, :after) end
      assert_raise ArgumentError, fn -> Text.sticky_index(index, -1, :after) end
    end

    test "gives the positions sticky_index/4 gives, in a nested text too" do
      {doc, nested} = Array.insert_and_get(doc(), @a, 0, TextPrelim.from("héy"))
      doc = Text.insert(doc, @t, 0, "héllo")

      for text <- [@t, nested], assoc <- [:before, :after] do
        index = Text.index(doc, text)
        assert Text.slice(index, 1, 0) == ""

        for i <- 0..Text.length(doc, text) do
          assert Text.sticky_index(index, i, assoc) == LocalDoc.sticky_index(doc, text, i, assoc)
        end
      end
    end

    test "gives the end of a text whose last characters were deleted" do
      doc = doc() |> Text.insert(@t, 0, "abcd") |> Text.delete(@t, 2, 2)

      for assoc <- [:before, :after], i <- 0..2 do
        sticky = LocalDoc.sticky_index(doc, @t, i, assoc)
        assert Text.sticky_index(Text.index(doc, @t), i, assoc) == sticky
        assert LocalDoc.sticky_index_offset(doc, sticky) == {:ok, %{index: i, assoc: assoc}}
      end
    end
  end

  describe "a sticky index" do
    test "one past the end, before it, is the end, as in yrs" do
      text = LocalDoc.text("t")
      doc = LocalDoc.new() |> LocalDoc.Text.insert(text, 0, "ab")
      index = LocalDoc.Text.index(doc, text)
      end_ = LocalDoc.sticky_index(doc, text, 2, :before)
      assert LocalDoc.sticky_index(doc, text, 3, :before) == end_
      assert LocalDoc.Text.sticky_index(index, 3, :before) == end_

      for {at, assoc} <- [{3, :after}, {4, :before}] do
        assert_raise ArgumentError, fn -> LocalDoc.sticky_index(doc, text, at, assoc) end
        assert_raise ArgumentError, fn -> LocalDoc.Text.sticky_index(index, at, assoc) end
      end
    end

    test "cannot be made outside the type" do
      doc = doc() |> Text.insert(@t, 0, "abc")
      assert_raise ArgumentError, fn -> LocalDoc.sticky_index(doc, @t, 4, :after) end
      assert_raise ArgumentError, fn -> LocalDoc.sticky_index(doc, @t, -4, :after) end
    end

    test "of content that is not here, or no longer, has no offset" do
      doc = doc() |> Text.insert(@t, 0, "abc")
      {doc, nested} = Array.insert_and_get(doc, @a, 0, TextPrelim.from("in"))
      inside = LocalDoc.sticky_index(doc, nested, 1, :after)
      at_end = LocalDoc.sticky_index(doc, nested, 2, :after)
      assert %{scope: {:nested, _}} = at_end
      assert LocalDoc.sticky_index_offset(doc, inside) == {:ok, %{index: 1, assoc: :after}}
      assert LocalDoc.sticky_index_offset(doc, at_end) == {:ok, %{index: 2, assoc: :after}}

      for sticky <- [inside, at_end] do
        assert LocalDoc.sticky_index_offset(doc(), sticky) == :error
        assert LocalDoc.sticky_index_offset(Array.delete(doc, @a, 0, 1), sticky) == :error
      end

      # one that names something that is no type
      no_type = %StickyIndex{scope: {:nested, {1, 0}}, assoc: :after}
      assert LocalDoc.sticky_index_offset(doc, no_type) == :error
    end

    test "follows what an undo brought back" do
      old = doc() |> Text.insert(@t, 0, "abcdef")
      sticky = LocalDoc.sticky_index(old, @t, 4, :after)
      new = Text.delete(old, @t, 2, 3)
      assert LocalDoc.sticky_index_offset(new, sticky) == {:ok, %{index: 2, assoc: :after}}

      {:ok, back, _} = UndoHistory.new() |> UndoHistory.record(old, new) |> UndoHistory.undo(new)
      assert Text.to_string(back, @t) == "abcdef"
      assert LocalDoc.sticky_index_offset(back, sticky) == {:ok, %{index: 4, assoc: :after}}
    end

    test "is not read from JSON that is none" do
      for json <- [
            "1",
            "[]",
            "nil",
            ~s({}),
            ~s({"tname":1}),
            ~s({"tname":"t","assoc":1}),
            ~s({"tname":"t","assoc":"0"}),
            ~s({"tname":"t","more":1}),
            ~s({"item":{"client":1}}),
            ~s({"item":{"client":-1,"clock":0}}),
            ~s({"type":[1,0]})
          ] do
        assert StickyIndex.from_json(json) == {:error, :invalid_json}, json
      end
    end

    test "is not read from bytes that are none" do
      for bytes <- [<<>>, <<3, 0>>, <<0, 1>>], version <- [:v1, :v2] do
        assert {:error, {:encoding_exception, _}} = StickyIndex.decode(bytes, version)
      end

      # the kind of the place, in the last column of the v2 format
      {:ok, v2} =
        {:ok, StickyIndex.encode(%StickyIndex{scope: {:nested, {1, 0}}, assoc: :after}, :v2)}

      size = byte_size(v2) - 4
      assert <<head::binary-size(^size), 2, 1, 0, 0>> = v2
      assert {:error, {:encoding_exception, _}} = StickyIndex.decode(head <> <<3, 1, 0, 0>>, :v2)
    end
  end

  test "a type is refused as another, with the names of both" do
    doc =
      doc()
      |> Text.insert(@t, 0, "a")
      |> Array.insert_list(@a, 0, [1, 2])
      |> XmlFragment.insert(@x, 0, XmlElementPrelim.empty("p"))
      |> XmlFragment.insert(@x, 1, XmlTextPrelim.from("b"))

    {doc, link} = Array.insert_and_get(doc, @a, 2, Array.quote_range(doc, @a, 0, 1))
    [p, b] = XmlFragment.children(doc, @x)

    for {type, name} <- [
          {@t, "Text"},
          {@a, "Array"},
          {@x, "XmlFragment"},
          {p, "XmlElement"},
          {b, "XmlText"},
          {link, "WeakLink"}
        ] do
      assert_raise ArgumentError, ~r/is a #{name}, not a Map/, fn ->
        LocalDoc.Map.to_map(doc, %LocalDoc.Map{id: type.id})
      end
    end
  end

  test "resolve/2 tells why there is no type" do
    {doc, nested} = Array.insert_and_get(doc(), @a, 0, MapPrelim.from(%{"k" => 1}))
    assert LocalDoc.resolve(doc, nested.id) == {:ok, nested}
    assert LocalDoc.resolve(doc, {:root, "none"}) == {:error, :not_found}
    assert LocalDoc.resolve(doc, {:nested, 1, 77}) == {:error, :not_found}
    assert LocalDoc.resolve(doc, {:nested, 1, 1}) == {:error, :deleted}
    assert LocalDoc.resolve(Array.delete(doc, @a, 0, 1), nested.id) == {:error, :deleted}

    kept = [skip_gc: true] |> doc()
    {kept, nested} = Array.insert_and_get(kept, @a, 0, MapPrelim.from(%{}))
    assert LocalDoc.resolve(Array.delete(kept, @a, 0, 1), nested.id) == {:error, :deleted}

    # a root that only came in an update has no kind yet
    assert LocalDoc.resolve(copy(doc), {:root, "a"}) == {:error, :untyped}
  end

  describe "refused arguments:" do
    test "a snapshot without skip_gc" do
      doc = doc() |> Text.insert(@t, 0, "a")
      snapshot = LocalDoc.snapshot(doc)

      assert_raise ArgumentError, ~r/skip_gc: true/, fn ->
        Text.to_delta(doc, @t, snapshot, nil)
      end
    end

    test "prelims with something else in them" do
      for prelim <- [
            %XmlElementPrelim{tag: "p", attributes: :none, children: []},
            %XmlElementPrelim{tag: "p", attributes: %{}, children: :none},
            %XmlElementPrelim{tag: "p", attributes: %{}, children: [1]},
            %XmlFragmentPrelim{children: :none}
          ] do
        assert_raise ErlangError, fn -> XmlFragment.insert(doc(), @x, 0, prelim) end
      end

      assert_raise ErlangError, fn -> Array.insert(doc(), @a, 0, %ArrayPrelim{list: %{}}) end
      assert_raise ErlangError, fn -> Array.insert(doc(), @a, 0, %MapPrelim{map: []}) end
    end
  end

  describe "a delta" do
    test "can have string keys, and atoms for the names of attributes" do
      delta = [
        %{"insert" => "ab", "attributes" => %{"b" => true}, "other" => 1},
        %{"insert" => "c", "attributes" => %{i: true}}
      ]

      doc = Text.apply_delta(doc(), @t, delta)

      assert Text.to_delta(doc, @t) == [
               %{insert: "ab", attributes: %{"b" => true}},
               %{insert: "c", attributes: %{"i" => true}}
             ]

      doc =
        Text.apply_delta(doc, @t, [
          %{"retain" => 1, "attributes" => %{b: nil}},
          %{"delete" => 1}
        ])

      assert_raise ArgumentError, fn -> Text.apply_delta(doc, @t, [%{"unknown" => 1}]) end

      assert Text.to_delta(doc, @t) == [
               %{insert: "a"},
               %{insert: "c", attributes: %{"i" => true}}
             ]
    end
  end

  test "a document at a snapshot, in the v2 format" do
    old = doc(skip_gc: true) |> Text.insert(@t, 0, "Hello")
    snapshot = LocalDoc.snapshot(old)
    new = old |> Text.delete(@t, 0, 5) |> Text.insert(@t, 0, "Bye") |> Text.insert(@t, 3, "!")
    assert {:ok, v1} = LocalDoc.encode_state_from_snapshot(new, snapshot)
    assert {:ok, v2} = LocalDoc.encode_state_from_snapshot(new, snapshot, :v2)
    assert Update.to_v1(v2) == {:ok, v1}
    assert {:ok, doc} = LocalDoc.apply_update(doc(), v2, :v2)
    assert Text.to_string(doc, @t) == "Hello"
  end

  test "to_delta/4 shows types, formats and what was removed" do
    old =
      doc(skip_gc: true)
      |> Text.insert(@t, 0, "abc", %{"b" => true})
      |> Text.insert_embed(@t, 3, MapPrelim.from(%{"k" => 1}), %{})

    one = LocalDoc.snapshot(old)
    new = old |> Text.delete(@t, 0, 1) |> Text.format(@t, 0, 1, %{"i" => true})
    two = LocalDoc.snapshot(new)
    [_, %{insert: map}] = Text.to_delta(old, @t)

    assert [%{insert: "abc", attributes: %{"b" => true}}, %{insert: ^map}] =
             Text.to_delta(new, @t, one, nil)

    assert [
             %{insert: "a", attributes: %{"b" => true, "ychange" => %{"type" => "removed"}}},
             %{insert: "b", attributes: %{"b" => true, "i" => true}},
             %{insert: "c", attributes: %{"b" => true}},
             %{insert: ^map}
           ] = Text.to_delta(new, @t, two, one)
  end

  describe "an undo history" do
    test "has no metadata when it is empty" do
      history = UndoHistory.new()
      assert UndoHistory.get_meta(history, :undo) == nil
      assert UndoHistory.get_meta(history, :redo) == nil
      assert UndoHistory.put_meta(history, :undo, 1) == :empty
    end

    test "records nothing for a document that did not change" do
      doc = doc() |> Text.insert(@t, 0, "a")

      for history <- [UndoHistory.new(), UndoHistory.new(scope: [@t])] do
        assert UndoHistory.record(history, doc, doc) == history
      end
    end
  end

  test "the JSON of a sub document, and of values in a map" do
    sub = %LocalDoc.Subdoc{guid: "g"}
    doc = doc() |> Array.insert(@a, 0, sub) |> LocalDoc.Map.set(@m, "s", sub)
    assert LocalDoc.to_json(doc, @a) == [%{"guid" => "g"}]
    assert LocalDoc.to_json(doc, @m) == %{"s" => %{"guid" => "g"}}
  end

  test "json_path goes through a type of an unknown kind" do
    # what a peer with other shared types wrote: XmlHook
    update = <<1, 1, 1, 0, 7, 1, 1, ?a, 5, 1, ?h, 0>>
    typed = LocalDoc.new(client_id: 2) |> Array.insert(@a, 0, 1) |> Array.delete(@a, 0, 1)
    {:ok, doc} = LocalDoc.apply_update(typed, update)
    assert [%{__struct__: LocalDoc.UnknownType} = hook] = Array.to_list(doc, @a)
    assert LocalDoc.json_path(doc, "$.a[0]") == {:ok, [hook]}
    assert LocalDoc.json_path(doc, "$.a[0].*") == {:ok, []}
    assert LocalDoc.resolve(doc, hook.id) == {:error, :unsupported}
    assert_raise ArgumentError, ~r/no prelim/, fn -> LocalDoc.as_prelim(doc, hook) end
  end

  describe "XML" do
    test "values as their attributes and in their texts" do
      values = [nil: "null", undefined: "undefined", nan: "NaN", infinity: "Infinity"]
      {doc, p} = XmlFragment.insert_and_get(doc(), @x, 0, XmlElementPrelim.empty("p"))

      for {value, string} <- values do
        assert doc |> XmlElement.set_attribute(p, "k", value) |> XmlElement.to_string(p) ==
                 ~s(<p k="#{string}"></p>)
      end

      for {prelim, string} <- [
            {TextPrelim.from("in"), "in"},
            {XmlTextPrelim.from("in"), "in"},
            {XmlElementPrelim.empty("b"), "<b></b>"}
          ] do
        assert doc |> XmlElement.set_attribute(p, "k", prelim) |> XmlElement.to_string(p) ==
                 ~s(<p k="#{string}"></p>)
      end
    end

    test "a node that is in no XML type has no parent and no siblings" do
      {doc, p} = Array.insert_and_get(doc(), @a, 0, XmlElementPrelim.empty("p"))
      assert XmlElement.parent(doc, p) == nil
      assert XmlElement.next_sibling(doc, p) == nil
      doc = Text.insert(doc, @t, 0, "a")
      root = %XmlText{id: {:root, "r"}}
      doc = XmlText.insert(doc, root, 0, "a")
      assert XmlText.parent(doc, root) == nil
      assert XmlText.next_sibling(doc, root) == nil
      assert XmlText.previous_sibling(doc, root) == nil
    end

    test "a type embedded in a text is not in its string" do
      doc = doc() |> XmlFragment.insert(@x, 0, XmlTextPrelim.from("ab"))
      [text] = XmlFragment.children(doc, @x)
      doc = XmlText.insert_embed(doc, text, 1, MapPrelim.from(%{}))
      assert XmlText.to_string(doc, text) == "ab"
    end
  end

  test "a link to a map entry that is a sub document" do
    sub = %LocalDoc.Subdoc{guid: "g"}
    doc = doc() |> LocalDoc.Map.set(@m, "k", sub)
    {doc, link} = Array.insert_and_get(doc, @a, 0, LocalDoc.Map.link(doc, @m, "k"))
    assert WeakLink.deref(doc, link) == sub
  end

  test "a link shows the embeds of a text only in its list" do
    doc = doc() |> Text.insert(@t, 0, "abc") |> Text.insert_embed(@t, 1, %{"e" => 1})
    {doc, link} = Array.insert_and_get(doc, @a, 0, Text.quote_range(doc, @t, 0, 3))
    assert WeakLink.to_string(doc, link) == "ab"
  end

  test "a snapshot is not made of other bytes" do
    snapshot = LocalDoc.snapshot(doc())
    doc = doc(skip_gc: true) |> Text.insert(@t, 0, "a")

    for bytes <- [<<255>>, nil] do
      assert_raise ArgumentError, fn ->
        Text.to_delta(doc, @t, %{snapshot | bytes: bytes}, nil)
      end
    end

    assert {:error, {:encoding_exception, _}} = Snapshot.decode(<<255>>)
  end
end
