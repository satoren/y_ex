defmodule Yex.ContentTailTest do
  use ExUnit.Case, async: true

  alias Yex.LocalDoc
  alias Yex.Pure.Content

  defp values({:any_chunks, _, _} = c), do: elem(Content.split(c, 0), 1)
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
    check({:any_chunks, [[6], [4, 5], [1, 2, 3]], 6})
    check({:json, ["1", "2", "3"]})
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
