defmodule Yex.LookupTest do
  # What finds its way with an index, compared with a plain search through everything.
  use ExUnit.Case, async: true

  import Yex.Pure.Item
  alias Yex.LocalDoc
  alias Yex.LocalDoc.{Array, Text}
  alias Yex.Pure.Store

  setup do
    :rand.seed(:exsss, {4, 5, 6})
    :ok
  end

  test "ds_covers?/2 answers like ds_contains?/2" do
    for _ <- 1..50 do
      ds =
        Store.normalize_ds(%{
          1 => for(_ <- 1..Enum.random(1..12), do: {Enum.random(0..80), Enum.random(1..5)}),
          2 => [{3, 2}]
        })

      lookup = Store.ds_lookup(ds)

      for c <- 1..3, k <- 0..90 do
        assert Store.ds_covers?(lookup, {c, k}) == Store.ds_contains?(ds, {c, k})
      end
    end
  end

  test "of the redo links that name a clock the newest counts" do
    for _ <- 1..200 do
      links = for i <- 1..8, do: {Enum.random(0..30), Enum.random(1..9), {9, i * 100}}

      s =
        Enum.reduce(links, %Store{}, fn {k, len, id}, s ->
          Store.put_redone(s, itm(id: {1, k}, len: len), id)
        end)

      for k <- 0..45 do
        newest = Enum.find(Enum.reverse(links), fn {at, len, _} -> k >= at and k < at + len end)
        expected = with {at, _, {c, to}} <- newest, do: {c, to + k - at}
        assert Store.redone(s, itm(id: {1, k}, len: 1)) == expected
      end
    end
  end

  test "sticky indexes are the same with and without search markers" do
    text = LocalDoc.text("t")
    list = LocalDoc.array("a")

    for kind <- [:bytes, :utf16] do
      doc = LocalDoc.new(client_id: 1, offset_kind: kind)

      Enum.reduce(1..150, doc, fn i, doc ->
        doc = doc |> edit_text(text) |> edit_list(list, i)
        plain = %{doc | store: %{doc.store | marks: %{}}}

        for {type, len} <- [{text, Text.length(doc, text)}, {list, Array.length(doc, list)}],
            index <- Enum.uniq([0, len, Enum.random(0..len), Enum.random(0..len)]),
            assoc <- [:before, :after] do
          sticky = LocalDoc.sticky_index(doc, type, index, assoc)
          assert sticky == LocalDoc.sticky_index(plain, type, index, assoc)

          assert LocalDoc.sticky_index_offset(doc, sticky) ==
                   LocalDoc.sticky_index_offset(plain, sticky)
        end

        doc
      end)
    end
  end

  defp edit_text(doc, text) do
    len = Text.length(doc, text)
    at = Enum.random(0..len)

    case Enum.random(1..6) do
      1 when len > 5 -> Text.delete(doc, text, at, 3)
      2 when len > 5 -> Text.format(doc, text, at, 4, %{"b" => Enum.random([true, nil])})
      _ -> Text.insert(doc, text, at, Enum.random(["ab", "é日", "x😀"]))
    end
  end

  defp edit_list(doc, list, i) do
    len = Array.length(doc, list)

    if len > 5 and rem(i, 4) == 0,
      do: Array.delete(doc, list, Enum.random(0..(len - 2)), 2),
      else: Array.insert_list(doc, list, Enum.random(0..len), [i, i + 1])
  end
end
