defmodule Yex.LocalDocTextIndexTest do
  use ExUnit.Case, async: true
  alias Yex.LocalDoc
  alias Yex.LocalDoc.Text
  doctest Yex.LocalDoc.Text.Index

  @chars ["a", "bc", "é", "日本", "😀", "x😀y"]

  defp random_doc(seed, opts) do
    :rand.seed(:exsss, {seed, 5, 9})
    text = LocalDoc.text("t")

    Enum.reduce(1..200, LocalDoc.new([client_id: 1] ++ opts), fn _, doc ->
      n = Text.length(doc, text)
      safe(fn -> edit(doc, text, n) end, doc)
    end)
  end

  defp edit(doc, text, n) do
    case :rand.uniform(7) do
      x when x <= 4 or n == 0 ->
        Text.insert(doc, text, :rand.uniform(n + 1) - 1, Enum.random(@chars))

      5 ->
        Text.insert_embed(doc, text, :rand.uniform(n + 1) - 1, %{"img" => 1})

      6 ->
        i = :rand.uniform(n) - 1
        Text.format(doc, text, i, min(3, n - i), %{"b" => true})

      _ ->
        i = :rand.uniform(n) - 1
        Text.delete(doc, text, i, min(:rand.uniform(3), n - i))
    end
  end

  # byte offsets can fall inside a character; skip the edits the text refuses
  defp safe(fun, old) do
    fun.()
  rescue
    ArgumentError -> old
  end

  defp plain(doc, text) do
    doc
    |> Text.to_delta(text)
    |> Enum.map(fn
      %{insert: s} when is_binary(s) -> s
      _ -> ""
    end)
    |> IO.iodata_to_binary()
  end

  for kind <- [:bytes, :utf16] do
    test "slice and sticky_index agree with a walk (#{kind})" do
      text = LocalDoc.text("t")

      for seed <- 1..15 do
        doc = random_doc(seed, offset_kind: unquote(kind))
        {:ok, update} = LocalDoc.encode_state_as_update(doc)

        {:ok, remote} =
          LocalDoc.apply_update(LocalDoc.new(client_id: 2, offset_kind: unquote(kind)), update)

        for d <- [doc, remote] do
          index = Text.index(d, text)
          n = Text.length(d, text)
          assert Text.Index.length(index) == n
          assert Text.slice(index, 0, n + 5) == plain(d, text)

          for i <- 0..n, assoc <- [:before, :after] do
            assert Text.sticky_index(index, i, assoc) == LocalDoc.sticky_index(d, text, i, assoc)
          end

          assert Text.sticky_index(index, -1, :after) ==
                   LocalDoc.sticky_index(d, text, -1, :after)

          assert_raise ArgumentError, fn -> Text.sticky_index(index, n + 2, :after) end
        end
      end
    end
  end

  test "slices a range" do
    text = LocalDoc.text("t")
    doc = LocalDoc.new() |> Text.insert(text, 0, "hello") |> Text.insert(text, 5, " world")
    index = Text.index(doc, text)
    assert Text.slice(index, 3, 5) == "lo wo"
    assert Text.slice(index, 11, 3) == ""
    assert Text.slice(index, 20, 3) == ""
    assert Text.slice(Text.index(LocalDoc.new(), text), 0, 3) == ""
  end
end
