defmodule Yex.LocalNumbersTest do
  # NaN and the infinities, which JavaScript writes as numbers and Erlang has no floats for
  use ExUnit.Case, async: true
  alias Yex.{LocalAwareness, LocalDoc, Yjs}

  @array LocalDoc.array("a")
  @values [:NaN, :inf, :"-inf", 1.5, %{"in" => [:NaN]}]

  defp doc do
    Enum.reduce(@values, LocalDoc.new(client_id: 1), &LocalDoc.Array.push(&2, @array, &1))
  end

  test "go through updates v1 and v2" do
    for version <- [:v1, :v2] do
      {:ok, update} = LocalDoc.encode_state_as_update(doc(), nil, version)
      {:ok, copy} = LocalDoc.apply_update(LocalDoc.new(), update, version)
      assert LocalDoc.Array.to_list(copy, @array) == @values
      assert LocalDoc.to_json(copy, @array) == @values
    end
  end

  test "any bits that are no number are read" do
    for {bytes, value} <- [
          {<<123, 0x7FF8000000000000::64>>, :NaN},
          {<<123, 0xFFF0000000000001::64>>, :NaN},
          {<<124, 0x7FC00000::32>>, :NaN},
          {<<123, 0x7FF0000000000000::64>>, :inf},
          {<<123, 0xFFF0000000000000::64>>, :"-inf"},
          {<<124, 0xFF800000::32>>, :"-inf"}
        ] do
      update = <<1, 1, 1, 0, 8, 1, 1, ?a, 1, bytes::binary, 0>>
      {:ok, doc} = LocalDoc.apply_update(LocalDoc.new(), update)
      assert LocalDoc.Array.to_list(doc, @array) == [value]
    end
  end

  test "are nil where a document holds JSON, and text in an XML attribute" do
    text = LocalDoc.text("t")

    doc =
      LocalDoc.new()
      |> LocalDoc.Text.insert_embed(text, 0, %{"n" => @values}, %{"w" => %{"n" => @values}})
      |> LocalDoc.XmlFragment.insert(
        LocalDoc.xml_fragment("x"),
        0,
        Yex.XmlElementPrelim.new("p", [], %{"n" => :"-inf"})
      )

    {:ok, copy} = LocalDoc.apply_update(LocalDoc.new(), LocalDoc.encode_state_as_update!(doc))
    nils = [nil, nil, nil, 1.5, %{"in" => [nil]}]

    assert [%{insert: %{"n" => nils}, attributes: %{"w" => %{"n" => nils}}}] ==
             LocalDoc.Text.to_delta(copy, text)

    assert LocalDoc.XmlFragment.to_string(copy, LocalDoc.xml_fragment("x")) ==
             ~S(<p n="-Infinity"></p>)

    aw = LocalAwareness.set_local_state(LocalAwareness.new(1), %{"n" => @values})
    assert LocalAwareness.get_local_state(aw) == %{"n" => nils}
  end

  @tag :yjs
  test "are the numbers Yjs has, written with the same bytes" do
    bridge = start_supervised!(Yjs)

    update =
      Yjs.eval!(bridge, ~S"""
      const d = new Y.Doc()
      d.clientID = 1
      for (const v of [NaN, Infinity, -Infinity, 1.5, { in: [NaN] }]) d.getArray('a').push([v])
      return Y.encodeStateAsUpdate(d)
      """)

    assert LocalDoc.encode_state_as_update!(doc()) == update
    {:ok, read} = LocalDoc.apply_update(LocalDoc.new(), update)
    assert LocalDoc.Array.to_list(read, @array) == @values
  end
end
