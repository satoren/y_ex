defmodule Yex.LocalPrelimTest do
  use ExUnit.Case, async: true

  alias Yex.{ArrayPrelim, LocalDoc, MapPrelim, TextPrelim}
  alias Yex.{XmlElementPrelim, XmlFragmentPrelim, XmlTextPrelim}
  alias Yex.LocalDoc.Subdoc

  @map LocalDoc.map("m")
  @array LocalDoc.array("a")
  @text LocalDoc.text("t")
  @xml LocalDoc.xml_fragment("x")

  # every kind of shared type, nested in each other
  defp full_doc do
    element =
      XmlElementPrelim.new(
        "div",
        [XmlTextPrelim.from("one"), XmlElementPrelim.empty("br")],
        %{"class" => "c", "data" => MapPrelim.from(%{"k" => 1})}
      )

    LocalDoc.new(client_id: 1)
    |> LocalDoc.Map.set(@map, "plain", %{"list" => [1, 2.5, nil, "s"], "bytes" => <<255>>})
    |> LocalDoc.Map.set(@map, "array", ArrayPrelim.from([1, MapPrelim.from(%{"in" => true})]))
    |> LocalDoc.Array.push(@array, TextPrelim.from("nested"))
    |> LocalDoc.Array.push(@array, "last")
    |> LocalDoc.Text.insert(@text, 0, "Hello")
    |> LocalDoc.Text.format(@text, 1, 2, %{"bold" => true})
    |> LocalDoc.Text.insert_embed(@text, 5, MapPrelim.from(%{"type" => "p"}), %{"w" => 1})
    |> LocalDoc.Text.insert_embed(@text, 0, %{"image" => "a.png"})
    |> LocalDoc.XmlFragment.insert(@xml, 0, element)
    |> then(fn doc ->
      [_, _] = LocalDoc.XmlElement.children(doc, hd(LocalDoc.XmlFragment.children(doc, @xml)))
      doc
    end)
  end

  defp set_and_get(doc, map, key, value) do
    doc = LocalDoc.Map.set(doc, map, key, value)
    {doc, LocalDoc.Map.get(doc, map, key)}
  end

  describe "as_prelim" do
    test "gives what the functions on yrs give" do
      doc = full_doc()
      yrs = Yex.Doc.new()
      :ok = Yex.apply_update(yrs, LocalDoc.encode_state_as_update!(doc))

      assert LocalDoc.as_prelim(doc, @map) == Yex.Map.as_prelim(Yex.Doc.get_map(yrs, "m"))
      assert LocalDoc.as_prelim(doc, @array) == Yex.Array.as_prelim(Yex.Doc.get_array(yrs, "a"))
      assert LocalDoc.as_prelim(doc, @text) == Yex.Text.as_prelim(Yex.Doc.get_text(yrs, "t"))

      assert %XmlFragmentPrelim{children: [%XmlElementPrelim{tag: "div"}]} =
               prelim = LocalDoc.as_prelim(doc, @xml)

      assert prelim == Yex.XmlFragment.as_prelim(Yex.Doc.get_xml_fragment(yrs, "x"))
    end

    test "makes a copy that is independent, in the same document and in another" do
      doc = full_doc()

      for target <- [doc, LocalDoc.new()], type <- [@map, @array, @text, @xml] do
        {target, copy} =
          set_and_get(
            target,
            LocalDoc.map("copies"),
            "k",
            LocalDoc.as_prelim(doc, type)
          )

        assert copy.__struct__ == type.__struct__
        assert LocalDoc.to_json(target, copy) == LocalDoc.to_json(doc, type)
        assert LocalDoc.as_prelim(target, copy) == LocalDoc.as_prelim(doc, type)
      end

      {doc, copy} = set_and_get(doc, @map, "copy", LocalDoc.as_prelim(doc, @array))
      doc = LocalDoc.Text.insert(doc, LocalDoc.Array.get(doc, copy, 0), 0, "re-")

      assert LocalDoc.to_json(doc, copy) == ["re-nested", "last"]
      assert LocalDoc.to_json(doc, @array) == ["nested", "last"]
    end

    test "a weak link is copied to the same place, a sub document with its guid" do
      subdoc = %Subdoc{guid: "g", auto_load: true}
      doc = LocalDoc.Text.insert(LocalDoc.new(), @text, 0, "abcd")

      doc =
        doc
        |> LocalDoc.Array.push(@array, LocalDoc.Text.quote_range(doc, @text, 1, 2))
        |> LocalDoc.Array.push(@array, subdoc)

      {doc, copy} = set_and_get(doc, @map, "copy", LocalDoc.as_prelim(doc, @array))
      assert [link, ^subdoc] = LocalDoc.Array.to_list(doc, copy)
      assert LocalDoc.WeakLink.to_string(doc, link) == "bc"
    end

    test "a value that is no shared type is returned, and a deleted type raises" do
      assert LocalDoc.as_prelim(LocalDoc.new(), %{"a" => 1.0}) == %{"a" => 1.0}

      {doc, nested} =
        LocalDoc.Array.insert_and_get(LocalDoc.new(), @array, 0, MapPrelim.from(%{"a" => 1}))

      doc = LocalDoc.Array.delete(doc, @array, 0, 1)
      assert_raise Yex.DeletedSharedTypeError, fn -> LocalDoc.as_prelim(doc, nested) end
    end
  end

  describe "Update.debug" do
    defp lines(update, version \\ :v1) do
      {:ok, debug} = LocalDoc.Update.debug(update, version)
      String.split(debug, "\n", trim: true)
    end

    test "shows every struct and deletion, the same for v1 and v2" do
      doc =
        LocalDoc.new(client_id: 1)
        |> LocalDoc.Text.insert(@text, 0, "a\n😀")
        |> LocalDoc.Text.format(@text, 0, 1, %{"b" => true})
        |> LocalDoc.Text.insert_embed(@text, 0, %{"i" => 1})
        |> LocalDoc.Map.set(@map, "k", [1, 1.5, :undefined])
        |> LocalDoc.Map.set(@map, "k", MapPrelim.from(%{"q" => <<255>>}))
        |> LocalDoc.Array.push(@array, %Subdoc{guid: "g", auto_load: true})
        |> LocalDoc.XmlFragment.insert(@xml, 0, XmlElementPrelim.empty("div"))

      doc = LocalDoc.Array.push(doc, @array, LocalDoc.Text.quote_range(doc, @text, 1, 1))

      expected = [
        ~S(1:0 string "a" in "t"),
        ~S(1:1-3 string "\n😀" after 1:0),
        ~S(1:4 format "b" true before 1:0),
        ~S(1:5 format "b" nil after 1:0 before 1:1),
        ~S(1:6 embed %{"i" => 1} before 1:4),
        ~S(1:7 deleted in "m" key "k"),
        ~S(1:8 map after 1:7),
        ~S(1:9 any [%Yex.Buffer{data: <<255>>}] in 1:8 key "q"),
        ~S(1:10 doc "g" %{"autoLoad" => true} in "a"),
        ~S(1:11 xml_element "div" in "x"),
        ~S(1:12 weak_link from before 1:0 to before 1:1 after 1:10),
        "delete 1:7"
      ]

      assert lines(LocalDoc.encode_state_as_update!(doc)) == expected
      {:ok, v2} = LocalDoc.encode_state_as_update(doc, nil, :v2)
      assert lines(v2, :v2) == expected
    end

    test "shows what was collected, and gaps" do
      first = LocalDoc.new(client_id: 1) |> LocalDoc.Array.push(@array, ArrayPrelim.from([1]))
      second = LocalDoc.Array.delete(first, @array, 0, 1)
      third = LocalDoc.Array.push(second, @array, "x")
      fourth = LocalDoc.Array.push(third, @array, "y")

      assert ["1:0 deleted in \"a\"", "1:1 gc", "delete 1:0-1"] =
               lines(LocalDoc.encode_state_as_update!(second))

      {:ok, merged} =
        LocalDoc.Update.merge([
          LocalDoc.encode_state_as_update!(first),
          LocalDoc.diff(third, fourth)
        ])

      assert [_, _, "1:2 skip", "1:3 any [\"y\"] after 1:2 before 1:0"] = lines(merged)
    end

    test "an empty update is an empty text, a malformed one an error" do
      assert LocalDoc.Update.debug(<<0, 0>>) == {:ok, ""}

      for version <- [:v1, :v2] do
        assert {:error, {:encoding_exception, _}} = LocalDoc.Update.debug(<<1, 2, 3>>, version)
      end
    end
  end
end
