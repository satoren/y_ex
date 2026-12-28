defmodule Yex.LocalXmlTest do
  # The XML types of Yex.LocalDoc, their strings compared to those of yrs.
  use ExUnit.Case, async: true
  alias Yex.{Doc, LocalDoc, XmlElementPrelim, XmlFragmentPrelim, XmlTextPrelim}
  alias Yex.LocalDoc.{XmlElement, XmlFragment, XmlText}

  @x LocalDoc.xml_fragment("x")

  defp yrs_string(doc) do
    yrs = Doc.new()
    :ok = Yex.apply_update(yrs, LocalDoc.encode_state_as_update!(doc))
    Yex.XmlFragment.to_string(Doc.get_xml_fragment(yrs, "x"))
  end

  defp with_element(children \\ []) do
    XmlFragment.insert_and_get(LocalDoc.new(), @x, 0, XmlElementPrelim.new("div", children))
  end

  defp with_text(string) do
    XmlFragment.insert_and_get(LocalDoc.new(), @x, 0, XmlTextPrelim.from(string))
  end

  describe "XmlElement" do
    test "insert_and_get/4 returns the new child, which child_index/3 finds" do
      {doc, div} = with_element([XmlTextPrelim.from("a")])
      {doc, p} = XmlElement.insert_and_get(doc, div, 1, XmlElementPrelim.empty("p"))
      {doc, b} = XmlElement.insert_and_get(doc, p, 0, XmlElementPrelim.empty("b"))

      assert XmlElement.tag(doc, p) == "p"
      assert XmlElement.child_index(doc, div, p) == 1
      assert XmlElement.child_index(doc, div, b) == nil
      assert XmlElement.parent(doc, b) == p
    end

    test "descendants/2 are in document order and elements/4 picks a tag" do
      li = &XmlElementPrelim.new(&1, [XmlTextPrelim.from(&2)])
      ul = XmlElementPrelim.new("ul", [li.("li", "1"), li.("LI", "2")])
      {doc, div} = with_element([ul, li.("li", "3")])

      assert for(n <- XmlElement.descendants(doc, div), do: n.__struct__.to_string(doc, n)) ==
               ["<ul><li>1</li><LI>2</LI></ul>", "<li>1</li>", "1", "<LI>2</LI>", "2"] ++
                 ["<li>3</li>", "3"]

      strings = fn elements -> Enum.map(elements, &XmlElement.to_string(doc, &1)) end
      all = ["<li>1</li>", "<LI>2</LI>", "<li>3</li>"]
      assert strings.(XmlElement.elements(doc, div, "li")) == all
      assert strings.(XmlElement.elements(doc, div, "li", 2)) == Enum.take(all, 2)
      assert XmlElement.elements(doc, div, "table") == []
    end

    test "siblings skip what was deleted" do
      {doc, div} = with_element(for tag <- ~w[a b c], do: XmlElementPrelim.empty(tag))
      [a, _b, c] = XmlElement.children(doc, div)
      doc = XmlElement.delete(doc, div, 1, 1)

      assert XmlElement.next_sibling(doc, a) == c
      assert XmlElement.previous_sibling(doc, c) == a
      assert XmlElement.next_sibling(doc, c) == nil
      assert XmlElement.previous_sibling(doc, a) == nil
    end
  end

  describe "XmlText" do
    test "length/2, attributes and siblings" do
      {doc, text} = with_text("hello")
      {doc, p} = XmlFragment.insert_and_get(doc, @x, 1, XmlElementPrelim.empty("p"))
      doc = XmlText.set_attribute(doc, text, "lang", "fr")

      assert XmlText.length(doc, text) == 5
      assert XmlText.attribute(doc, text, "lang") == "fr"
      assert XmlText.attributes(doc, text) == %{"lang" => "fr"}
      assert XmlText.next_sibling(doc, text) == p
      assert XmlText.previous_sibling(doc, text) == nil
      assert XmlElement.previous_sibling(doc, p) == text

      doc = XmlText.delete_attribute(doc, text, "lang")
      assert XmlText.attribute(doc, text, "lang") == nil
      assert XmlText.attributes(doc, text) == %{}
    end

    test "quote_range/4 makes a link that shows the range" do
      {doc, text} = with_text("hello")
      links = LocalDoc.array("links")
      prelim = XmlText.quote_range(doc, text, 1, 3)
      {doc, link} = LocalDoc.Array.insert_and_get(doc, links, 0, prelim)
      assert LocalDoc.WeakLink.to_string(doc, link) == "ell"
      assert XmlText.quote_range(doc, text, 4, 3) == {:error, :out_of_bounds}
    end

    test "to_delta/4 marks what changed since a snapshot" do
      {doc, text} =
        XmlFragment.insert_and_get(
          LocalDoc.new(skip_gc: true),
          @x,
          0,
          XmlTextPrelim.from("ab")
        )

      before = LocalDoc.snapshot(doc)
      doc = XmlText.insert(doc, text, 2, "c")

      assert XmlText.to_delta(doc, text, before, nil) == [%{insert: "ab"}]

      assert [%{insert: "ab"}, %{insert: "c", attributes: %{"ychange" => _}}] =
               XmlText.to_delta(doc, text, nil, before)
    end
  end

  describe "to_string" do
    values = [
      {"null", nil, "null"},
      {"true", true, "true"},
      {"false", false, "false"},
      {"an integer", 42, "42"},
      {"a float", 1.5, "1.5"},
      {"a whole float", 2.0, "2"},
      {"a string", "s", "s"},
      {"a list", [1, "a", nil], "[1, a, null]"},
      {"a map", %{"k" => [true]}, "{k: [true]}"}
    ]

    for {name, value, string} <- values do
      test "writes #{name} as yrs, embedded and as an attribute" do
        value = unquote(Macro.escape(value))
        {doc, text} = with_text("t")
        doc = XmlText.insert_embed(doc, text, 1, value)
        assert XmlFragment.to_string(doc, @x) == "t" <> unquote(string)
        assert XmlFragment.to_string(doc, @x) == yrs_string(doc)

        {doc, div} = with_element()
        doc = XmlElement.set_attribute(doc, div, "a", value)
        assert XmlFragment.to_string(doc, @x) == ~s(<div a="#{unquote(string)}"></div>)
        assert XmlFragment.to_string(doc, @x) == yrs_string(doc)
      end
    end

    test "writes bytes as yrs" do
      {doc, div} = with_element()
      doc = XmlElement.set_attribute(doc, div, "a", Yex.Buffer.from(<<1, 200>>))
      assert XmlFragment.to_string(doc, @x) == ~s(<div a="0x01c8"></div>)
      assert XmlFragment.to_string(doc, @x) == yrs_string(doc)
    end

    test "writes bytes in an attribute as hex, and in a text as numbers, as yrs" do
      bytes = Yex.Buffer.from(<<65, 66>>)
      {doc, div} = with_element()
      doc = XmlElement.set_attribute(doc, div, "a", [bytes, %{"k" => bytes}])
      assert XmlFragment.to_string(doc, @x) == ~s(<div a="[0x4142, {k: 0x4142}]"></div>)
      assert XmlFragment.to_string(doc, @x) == yrs_string(doc)

      {doc, text} = with_text("t")

      doc =
        XmlText.insert_embed(doc, text, 1, bytes, %{
          "b" => %{"v" => bytes, "w" => [bytes, %{"k" => bytes}]}
        })

      string = ~s(t<b v="[65, 66]" w="[[65, 66], {k: [65, 66]}]">[65, 66]</b>)
      assert XmlFragment.to_string(doc, @x) == string
      # (the attributes of a format are in no order in yrs)
      other = ~s(t<b w="[[65, 66], {k: [65, 66]}]" v="[65, 66]">[65, 66]</b>)
      assert yrs_string(doc) in [string, other]
    end

    test "writes formats as nested tags" do
      {doc, text} = with_text("abc")
      doc = XmlText.format(doc, text, 1, 1, %{"b" => %{"w" => 7}, "i" => true})
      assert XmlFragment.to_string(doc, @x) == ~s(a<b w="7"><i>b</i></b>c)
      assert XmlFragment.to_string(doc, @x) == yrs_string(doc)
    end

    test "writes a fragment inside an element" do
      fragment = XmlFragmentPrelim.new([XmlTextPrelim.from("in"), XmlElementPrelim.empty("p")])
      {doc, _div} = with_element([fragment])
      assert XmlFragment.to_string(doc, @x) == "<div>in<p></p></div>"
      assert XmlFragment.to_string(doc, @x) == yrs_string(doc)
    end
  end

  test "what is no node cannot be a child" do
    {doc, div} = with_element()

    for bad <- ["text", 1, Yex.MapPrelim.from(%{})] do
      assert_raise ErlangError, ~r/invalid_variant/, fn -> XmlElement.insert(doc, div, 0, bad) end
    end
  end
end
