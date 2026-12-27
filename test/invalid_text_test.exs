defmodule Yex.InvalidTextTest do
  # Strings that are no UTF-8, and JSON that is none: Yjs cannot read an update that holds
  # one, so neither an update nor a call may bring one into a document.
  use ExUnit.Case, async: true
  alias Yex.{LocalApi, LocalAwareness}
  alias Yex.LocalApi.{Array, Doc, Map, Text, XmlFragment, XmlText}

  @bad <<0xFF>>

  # client 1, one struct at clock 0 in the root `name`; `content` follows the parent
  defp update(info, content, name \\ "a"),
    do: <<1, 1, 1, 0, info, 1, byte_size(name)>> <> name <> content <> <<0>>

  defp assert_rejected(update, reason) do
    doc = Doc.new()
    before = LocalApi.encode_state_as_update!(doc)
    assert {:error, {:encoding_exception, message}} = LocalApi.apply_update(doc, update)
    assert message =~ reason
    assert LocalApi.encode_state_as_update!(doc) == before
  end

  describe "an update is rejected for" do
    test "names that are no UTF-8" do
      assert_rejected(update(4, <<1, ?x>>, @bad), "UTF-8")
      # the key of a map entry
      assert_rejected(<<1, 1, 1, 0, 0x28, 1, 1, ?m, 1, 0xFF, 1, 119, 1, ?x, 0>>, "UTF-8")
      # the tag of an XML element, the name of an XML hook
      assert_rejected(update(7, <<3, 1, 0xFF>>), "UTF-8")
      assert_rejected(update(7, <<5, 1, 0xFF>>), "UTF-8")
      # the name of a format, the guid of a subdocument
      assert_rejected(update(6, <<1, 0xFF, 4, "true">>), "UTF-8")
      assert_rejected(update(9, <<1, 0xFF, 118, 0>>), "UTF-8")
    end

    test "text and values that are no UTF-8" do
      assert_rejected(update(4, <<2, ?x, 0xFF>>), "UTF-8")
      # half of a surrogate pair, encoded as if it were a character
      assert_rejected(update(4, <<3, 0xED, 0xA0, 0x80>>), "UTF-8")
      assert_rejected(update(8, <<1, 119, 1, 0xFF>>), "UTF-8")
      assert_rejected(update(8, <<1, 118, 1, 1, 0xFF, 126>>), "UTF-8")
      assert_rejected(update(2, <<1, 3, ?", 0xFF, ?">>), "UTF-8")
    end

    test "JSON that is none" do
      assert_rejected(update(2, <<1, 1, ?{>>), "JSON")
      assert_rejected(update(5, <<3, "{a}">>), "JSON")
      assert_rejected(update(6, <<1, ?b, 2, "tr">>), "JSON")
      # only a list of JSON values may hold undefined
      assert_rejected(update(5, <<9, "undefined">>), "JSON")
    end

    test "strings that are no UTF-8 in the v2 format" do
      doc = Doc.new()
      Text.insert(Doc.get_text(doc, "root"), 0, "text")
      {:ok, v2} = LocalApi.encode_state_as_update(doc, nil, :v2)

      for part <- ["root", "text"] do
        bad = :binary.replace(v2, part, @bad <> binary_part(part, 1, 3))
        assert bad != v2

        assert {:error, {:encoding_exception, message}} =
                 LocalApi.apply_update(Doc.new(), bad, :v2)

        assert message =~ "UTF-8"
      end
    end
  end

  test "JSON of a Yjs peer that JavaScript can write is read" do
    doc = Doc.new()
    # half of a surrogate pair, next to a whole one and an escaped backslash
    json = ~S("\ud83d-\ud83d\ude00-\\ud83d")
    :ok = LocalApi.apply_update(doc, update(5, <<byte_size(json)>> <> json, "t"))
    assert Text.to_delta(Doc.get_text(doc, "t")) == [%{insert: "\uFFFD-😀-\\ud83d"}]

    doc = Doc.new()
    :ok = LocalApi.apply_update(doc, update(5, <<21, "123456789012345680000">>, "t"))
    assert [%{insert: float}] = Text.to_delta(Doc.get_text(doc, "t"))
    assert float === 123_456_789_012_345_680_000.0

    # what the document writes, it reads again
    {:ok, v1} = LocalApi.encode_state_as_update(doc)
    {:ok, v2} = LocalApi.encode_state_as_update(doc, nil, :v2)
    {a, b} = {Doc.new(), Doc.new()}
    :ok = LocalApi.apply_update(a, v1)
    :ok = LocalApi.apply_update(b, v2, :v2)
    assert Text.to_delta(Doc.get_text(a, "t")) == [%{insert: float}]
    assert Text.to_delta(Doc.get_text(b, "t")) == [%{insert: float}]

    # an integer too large for a float
    huge = "1" <> String.duplicate("0", 400)
    bad = <<1, 1, 1, 0, 5, 1, 1, ?t, 0x91, 3>> <> huge <> <<0>>
    assert {:error, _} = LocalApi.apply_update(Doc.new(), bad)
  end

  test "undefined in an embed is written as null, as JSON has none" do
    doc = Doc.new()
    text = Doc.get_text(doc, "t")
    Text.insert_embed(text, 0, :undefined)
    other = Doc.new()
    :ok = LocalApi.apply_update(other, LocalApi.encode_state_as_update!(doc))
    assert Text.to_delta(Doc.get_text(other, "t")) == [%{insert: nil}]
  end

  describe "a call raises for" do
    setup do
      %{doc: Doc.new()}
    end

    test "names that are no UTF-8", %{doc: doc} do
      map = Doc.get_map(doc, "m")
      fragment = Doc.get_xml_fragment(doc, "x")
      text = XmlFragment.insert_and_get(fragment, 0, Yex.XmlTextPrelim.from("a"))
      before = LocalApi.encode_state_as_update!(doc)

      for fun <- [
            fn -> Doc.get_text(doc, @bad) end,
            fn -> Doc.get_map(doc, @bad) end,
            fn -> Map.set(map, @bad, 1) end,
            fn -> Map.fetch(map, @bad) end,
            fn -> Map.delete(map, @bad) end,
            fn -> XmlText.set_attribute(text, @bad, "v") end,
            fn -> Text.insert(Doc.get_text(doc, "t"), 0, @bad) end,
            fn -> Text.insert(Doc.get_text(doc, "t"), 0, "a", %{@bad => true}) end,
            fn -> Doc.new(guid: @bad) end
          ] do
        assert_raise ArgumentError, fun
      end

      for value <- [
            %{@bad => 1},
            Yex.MapPrelim.from(%{@bad => 1}),
            Yex.XmlElementPrelim.new(@bad, [], %{}),
            Yex.XmlElementPrelim.new("p", [], %{@bad => "1"})
          ] do
        assert_raise ErlangError, ~r/invalid_variant/, fn -> Map.set(map, "k", value) end
      end

      assert LocalApi.encode_state_as_update!(doc) == before
    end

    test "but takes other binaries as values, which go in as Yex.Buffer", %{doc: doc} do
      array = Doc.get_array(doc, "a")
      Array.push(array, @bad)
      assert Array.to_list(array) == [%Yex.Buffer{data: @bad}]

      text = Doc.get_text(doc, "t")
      Text.apply_delta(text, [%{insert: @bad}])
      assert Text.to_delta(text) == [%{insert: %Yex.Buffer{data: @bad}}]
    end
  end

  describe "an awareness update" do
    # client 2 at clock 1 with the state `json`
    defp state(json), do: <<2, 1, byte_size(json)>> <> json

    test "with a state that is no JSON is rejected as a whole" do
      for json <- ["{a}", "", <<?", 0xFF, ?">>, "1 2"] do
        update = <<2, 3, 1, 2, "{}", state(json)::binary>>

        assert {:error, {:encoding_exception, _}} =
                 LocalAwareness.apply_update(LocalAwareness.new(1), update)
      end
    end

    test "is read with half of a surrogate pair in it, or bytes after it" do
      update = <<1>> <> state(~S({"n":"\ud83d"})) <> "rest"
      {:ok, awareness, _} = LocalAwareness.apply_update(LocalAwareness.new(1), update)
      assert LocalAwareness.get_states(awareness) == %{2 => %{"n" => "\uFFFD"}}
    end
  end
end
