defmodule Yex.Pure.ContentUnitsTest do
  use ExUnit.Case, async: true

  alias Yex.Pure.Content

  # the first and last characters of each length in UTF-8, where the counting could go wrong
  @chars [
    ?a,
    0x7F,
    0x80,
    0x7FF,
    0x800,
    ?日,
    0xFFFD,
    0xFFFF,
    0x10000,
    0x1F600,
    0x10FFFF
  ]

  # one character at a time; one that is partly covered counts whole
  defp units(_, nbytes) when nbytes <= 0, do: 0
  defp units("", _), do: 0

  defp units(<<c::utf8, rest::binary>>, nbytes),
    do: if(c > 0xFFFF, do: 2, else: 1) + units(rest, nbytes - byte_size(<<c::utf8>>))

  test "units_for_bytes/2 counts UTF-16 units up to any byte" do
    :rand.seed(:exsss, {1, 2, 3})

    for _ <- 1..500 do
      s = for _ <- 1..:rand.uniform(25), into: "", do: <<Enum.random(@chars)::utf8>>

      for n <- -1..(byte_size(s) + 3),
          do: assert(Content.units_for_bytes(s, n) == units(s, n), inspect({s, n}))
    end
  end

  test "text goes in at a byte offset of a long text, whatever its characters are" do
    text = Yex.LocalDoc.text("t")

    for c <- ["a", "é", "日", "😀", "aé日😀"] do
      whole = String.duplicate(c, 1000)
      at = 700 * byte_size(c)

      doc =
        Yex.LocalDoc.new()
        |> Yex.LocalDoc.Text.insert(text, 0, whole)
        |> Yex.LocalDoc.Text.insert(text, at, "|")

      assert Yex.LocalDoc.Text.to_string(doc, text) ==
               binary_part(whole, 0, at) <> "|" <> String.duplicate(c, 300)
    end
  end
end
