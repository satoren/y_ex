defmodule Yex.ContentTailTest do
  use ExUnit.Case, async: true

  alias Yex.LocalDoc
  alias Yex.Pure.Content

  # (the same values can be in one list or in chunks)
  defp values(c) when elem(c, 0) in [:any, :any_chunks], do: {:any, Content.values(c)}
  defp values(c), do: c

  defp check(content) do
    len = Content.len(content)

    for offset <- 1..(len - 1)//1 do
      {_, right} = Content.split(content, offset)

      assert values(Content.tail(content, offset, len)) == values(right),
             "#{inspect(content)} at #{offset}"
    end
  end

  test "tail/3 is the right side of split/2" do
    for s <- ["abcdef", "aéb", "日本語テキスト", "a😀b日😀😀é", "😀", "é", "👨‍👩‍👧x"] do
      check({:string, s})
    end

    check({:any, [1, "two", nil, 4]})
    check({:any_chunks, [{1, [6]}, {2, [4, 5]}, {3, [1, 2, 3]}], 6})
    check({:json, ["1", "2", "3"]})
  end

  test "a long content is split where split/2 does it" do
    values = Enum.to_list(1..3000)
    ones = for i <- 3000..1//-1, do: {1, [i]}

    for offset <- [1, 255, 256, 257, 1500, 2816, 2999] do
      {left, right} = Enum.split(values, offset)

      for c <- [{:any, values}, {:json, values}, {:any_chunks, ones, 3000}] do
        {a, b} = Content.split(c, offset, 3000)
        assert {Content.ref(a), Content.ref(b)} == {Content.ref(c), Content.ref(c)}
        assert {Content.values(a), Content.len(a)} == {left, offset}
        assert {Content.values(b), Content.len(b)} == {right, 3000 - offset}
        assert a |> Content.merge(b) |> Content.values() == values
      end

      for s <- [String.duplicate("a", 3000), String.duplicate("日😀", 1000)] do
        assert Content.split({:string, s}, offset, 3000) == Content.split({:string, s}, offset)
      end
    end
  end

  test "each keystroke goes out alone, whatever it was merged into" do
    text = LocalDoc.text("t")
    peer = LocalDoc.new(client_id: 2)

    "héllo 日本語 😀 done"
    |> String.graphemes()
    |> Enum.reduce({LocalDoc.new(client_id: 1), peer, ""}, fn char, {doc, peer, typed} ->
      next = LocalDoc.Text.insert(doc, text, LocalDoc.Text.length(doc, text), char)

      update = LocalDoc.encode_state_as_update!(next, LocalDoc.encode_state_vector(doc))
      {:ok, peer} = LocalDoc.apply_update(peer, update)
      assert LocalDoc.Text.to_string(peer, text) == typed <> char
      assert byte_size(update) < 40
      {next, peer, typed <> char}
    end)
  end
end
