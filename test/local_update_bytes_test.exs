defmodule Yex.LocalUpdateBytesTest do
  # Updates put together byte by byte: forms that are allowed but that no writer here makes,
  # and what is cut off or broken in the middle.
  use ExUnit.Case, async: true
  alias Yex.LocalDoc
  alias Yex.LocalDoc.{Array, Snapshot, Text, Update}

  @t LocalDoc.text("t")
  @a LocalDoc.array("a")

  # an update of `{client, clock, structs}`
  defp v1(blocks, deleted \\ <<0>>) do
    blocks =
      for {client, clock, structs} <- blocks do
        [uint(length(structs)), uint(client), uint(clock), structs]
      end

    IO.iodata_to_binary([uint(length(blocks)), blocks, deleted])
  end

  defp uint(n) when n < 128, do: <<n>>
  defp uint(n), do: <<1::1, rem(n, 128)::7>> <> uint(div(n, 128))
  defp name(s), do: [uint(byte_size(s)), s]

  # structs: one in a root, one after an id, a gap
  defp first(ref, content, root \\ "t"), do: [<<ref, 1>>, name(root), content]
  defp after_id({c, k}, ref, content), do: [<<Bitwise.bor(ref, 0x80)>>, uint(c), uint(k), content]
  defp gap(n), do: [<<10>>, uint(n)]

  # a v2 update: its columns, and what is in none
  @columns [:keys, :clients, :lefts, :rights, :infos, :strings, :parents, :types, :lengths]
  defp v2(columns, rest) do
    empty = %{strings: <<0>>}

    columns = for c <- @columns, do: name(columns[c] || empty[c] || <<>>)
    IO.iodata_to_binary([0, columns, rest])
  end

  defp apply!(doc, update, version \\ :v1) do
    assert {:ok, doc} = LocalDoc.apply_update(doc, update, version)
    doc
  end

  defp read(update, version \\ :v1),
    do: apply!(LocalDoc.new(client_id: 99), update, version)

  defp string(doc), do: Text.to_string(doc, @t)

  defp refused(update, version \\ :v1) do
    doc = LocalDoc.new()
    assert {:error, {:encoding_exception, message}} = LocalDoc.apply_update(doc, update, version)
    assert {:error, {:encoding_exception, ^message}} = Update.meta(update, version)
    message
  end

  describe "several blocks of one client" do
    test "are one, in either order" do
      one = {1, 0, [first(4, name("ab"))]}
      two = {1, 2, [after_id({1, 1}, 4, name("cd"))]}

      for blocks <- [[one, two], [two, one]] do
        update = v1(blocks)
        assert string(read(update)) == "abcd"
        assert Update.meta(update) == {:ok, %{from: %{1 => 0}, to: %{1 => 4}}}
        assert {:ok, v2} = Update.to_v2(v1([one, two]))
        assert string(read(v2, :v2)) == "abcd"
      end
    end

    test "in the v2 format" do
      # "ab" in the root "t", then "cd" after its end
      update =
        v2(
          %{
            clients: <<1, 1, 1>>,
            lefts: <<2>>,
            infos: <<4, 0, 0x84, 0>>,
            strings: <<5, "tabcd", 1, 2, 2>>,
            parents: <<1>>
          },
          <<2, 1, 0, 1, 2, 0>>
        )

      assert string(read(update, :v2)) == "abcd"
    end

    test "and several of its deletions" do
      doc = read(v1([{1, 0, [first(4, name("abcdef"))]}]))
      assert doc |> apply!(v1([], <<2, 1, 1, 0, 1, 1, 1, 3, 1>>)) |> string() == "bcef"
      # (v2 lengths are one less)
      assert doc |> apply!(v2(%{}, <<0, 2, 1, 1, 0, 0, 1, 1, 3, 0>>), :v2) |> string() == "bcef"
    end
  end

  test "ids of three bytes" do
    client = 20_000
    typed = String.duplicate("a", 20_000)
    doc = read(v1([{client, 0, [first(4, name(typed))]}]))
    doc = apply!(doc, v1([{client, 20_000, [after_id({client, 19_999}, 4, name("b"))]}]))
    assert string(doc) == typed <> "b"
  end

  describe "a gap" do
    # clocks 0-1, a gap of two, and 4-5
    defp with_gap do
      v1([{1, 0, [first(4, name("ab")), gap(2), after_id({1, 1}, 4, name("ef"))]}])
    end

    test "is waited for, and filled later" do
      for {update, version} <- [{with_gap(), :v1}, {elem(Update.to_v2(with_gap()), 1), :v2}] do
        doc = read(update, version)
        assert string(doc) == "ab"
        assert LocalDoc.pending_update(doc) != nil
        doc = apply!(doc, v1([{1, 2, [after_id({1, 1}, 4, name("cd"))]}]))
        assert LocalDoc.pending_update(doc) == nil
        assert string(doc) |> String.to_charlist() |> Enum.sort() == ~c"abcdef"
      end
    end

    test "goes through the v2 format, and a merge that fills it" do
      assert {:ok, v2} = Update.to_v2(with_gap())
      assert Update.to_v1(v2) == {:ok, with_gap()}
      filling = v1([{1, 2, [after_id({1, 1}, 4, name("cd"))]}])
      assert {:ok, merged} = Update.merge([with_gap(), filling])
      doc = read(merged)
      assert byte_size(string(doc)) == 6
      assert LocalDoc.pending_update(doc) == nil
    end
  end

  describe "merging updates that overlap" do
    defp overlap(content_ref, content, tail) do
      full = v1([{1, 0, [first(content_ref, content)]}])
      part = v1([{1, 3, [after_id({1, 2}, content_ref, tail)]}])
      assert {:ok, one} = Update.merge([full, part])
      assert {:ok, two} = Update.merge([part, full])
      assert one == two
      one
    end

    test "keeps each clock once" do
      # "abcde" and "defgh"
      merged = overlap(4, name("abcde"), name("defgh"))
      assert Update.meta(merged) == {:ok, %{from: %{1 => 0}, to: %{1 => 8}}}
      assert string(read(merged)) == "abcdefgh"

      # deleted ones
      merged = overlap(1, uint(5), uint(5))
      assert Update.meta(merged) == {:ok, %{from: %{1 => 0}, to: %{1 => 8}}}
      assert LocalDoc.encode_state_vector(read(merged)) == <<1, 1, 8>>

      # collected ones, and one inside another
      gcs = &v1([{1, &1, [[<<0>>, uint(&2)]]}])
      assert {:ok, merged} = Update.merge([gcs.(0, 5), gcs.(3, 5), gcs.(1, 2)])
      assert Update.meta(merged) == {:ok, %{from: %{1 => 0}, to: %{1 => 8}}}
    end
  end

  describe "strings of each length of character" do
    @strings ["ࠀ", "퟿", "é", "日", "\u{E000}", "\u{10000}", "\u{40000}", "\u{10FFFF}"]

    test "are read" do
      for s <- @strings do
        update = v1([{1, 0, [first(4, name(s <> "a"))]}])
        assert string(read(update)) == s <> "a"
        units = div(byte_size(:unicode.characters_to_binary(s, :utf8, :utf16)), 2)
        assert Update.meta(update) == {:ok, %{from: %{1 => 0}, to: %{1 => units + 1}}}
      end
    end

    test "are refused when they are none" do
      for bytes <- [<<0xE0, 0x80, 0x80>>, <<0xED, 0xA0, 0x80>>, <<0xF4, 0x90, 0x80, 0x80>>] do
        assert refused(v1([{1, 0, [first(4, name(bytes))]}])) =~ "UTF-8"
      end
    end
  end

  test "JSON values of one client, one after the other" do
    json = fn values -> [uint(length(values)), Enum.map(values, &name/1)] end
    one = first(2, json.(["1", "\"a\""]), "a")
    update = v1([{1, 0, [one, after_id({1, 1}, 2, json.(["undefined", "{\"k\":[]}"]))]}])
    values = [1.0, "a", :undefined, %{"k" => []}]

    doc = read(update)
    assert Array.to_list(doc, @a) == values
    # they are one struct now, in both formats
    assert {:ok, debug} = Update.debug(LocalDoc.encode_state_as_update!(doc))
    assert debug =~ "1:0-3 json ["

    for version <- [:v1, :v2] do
      again = LocalDoc.encode_state_as_update!(doc, nil, version)
      assert again |> read(version) |> Array.to_list(@a) == values
    end

    # and one more
    more = v1([{1, 4, [after_id({1, 3}, 2, json.(["2"]))]}])
    assert doc |> apply!(more) |> Array.to_list(@a) == values ++ [2.0]
    # a value in the middle goes out
    assert doc |> Array.delete(@a, 1, 1) |> Array.to_list(@a) == List.delete_at(values, 1)
  end

  describe "embedded JSON" do
    defp embed(json), do: v1([{1, 0, [first(5, name(json))]}])

    test "with long objects and numbers of any size" do
      object = Map.new(1..60, &{"key #{&1}", [%{"n" => &1 * 1.0}]})
      doc = read(embed(Jason.encode!(object)))
      assert Text.to_delta(doc, @t) == [%{insert: object}]
      assert refused(embed("1e999")) =~ "JSON"
      assert refused(embed(String.duplicate("{\"k\":", 600) <> "1" <> String.duplicate("}", 600)))
    end

    test "bytes are a list of numbers" do
      doc = Text.insert_embed(LocalDoc.new(), @t, 0, %Yex.Buffer{data: <<1, 255>>})
      update = LocalDoc.encode_state_as_update!(doc)
      assert Text.to_delta(read(update), @t) == [%{insert: [1.0, 255.0]}]
    end
  end

  test "a number too large for 32 bits" do
    doc = Array.insert_list(LocalDoc.new(), @a, 0, [1.0e300, -1.0e300, 1.5])

    assert doc |> LocalDoc.encode_state_as_update!() |> read() |> Array.to_list(@a) ==
             [1.0e300, -1.0e300, 1.5]
  end

  test "debug/2 shows bytes and links to a whole type" do
    bytes = first(3, name(<<1, 2>>), "a")
    whole = after_id({1, 0}, 7, <<7, 1 + 8 + 16 + 32, 1, ?t, 1, ?t>>)
    assert {:ok, debug} = Update.debug(v1([{1, 0, [bytes, whole]}]))
    assert debug =~ "1:0 binary"
    assert debug =~ ~s("t")
  end

  describe "an update that ends too early" do
    test "in the middle of a struct, or before the next one" do
      full = v1([{1, 0, [first(4, name("ab")), after_id({1, 1}, 4, name("cd"))]}])

      for size <- 0..(byte_size(full) - 1) do
        refused(binary_part(full, 0, size))
      end
    end

    test "in the v2 format, in each of its columns" do
      doc =
        LocalDoc.new(client_id: 1)
        |> Text.insert(@t, 0, "ab", %{"b" => true})
        |> Array.insert_list(@a, 0, [1, "x"])
        |> Text.insert(@t, 1, "c")
        |> Text.delete(@t, 0, 1)

      full = LocalDoc.encode_state_as_update!(doc, nil, :v2)
      for size <- 0..(byte_size(full) - 1), do: refused(binary_part(full, 0, size), :v2)

      # no column holds anything
      refused(v2(%{}, <<1, 1, 0>>), :v2)
      refused(v2(%{clients: <<1>>}, <<1, 1, 0>>), :v2)
      # a string longer than what is left is what is left, as in Yjs; half a character is none
      columns = %{clients: <<1>>, infos: <<4>>, parents: <<1>>, strings: <<2, "ta", 1, 5>>}
      assert string(read(v2(columns, <<1, 1, 0, 0>>), :v2)) == "a"
      refused(v2(%{columns | strings: <<5, "t😀", 1, 1>>}, <<1, 1, 0, 0>>), :v2)
      # a number without an end
      refused(v2(%{clients: <<0xFF>>}, <<1, 1, 0, 0>>), :v2)
      refused(v2(%{clients: String.duplicate(<<0xFF>>, 12)}, <<1, 1, 0, 0>>), :v2)
    end

    test "in a value" do
      for value <- [<<125>>, <<119, 5, "a">>, <<117, 2, 126>>, <<118, 1>>, <<116>>] do
        refused(v1([{1, 0, [first(8, [1, value], "a")]}], <<>>))
      end
    end
  end

  test "content of an unknown kind is refused" do
    assert refused(v1([{1, 0, [first(11, <<0>>)]}]))
    columns = %{clients: <<1>>, infos: <<11>>, parents: <<1>>, strings: <<1, "t", 1>>}
    assert refused(v2(columns, <<1, 1, 0, 0>>), :v2)
  end

  test "keys that an update in the v2 format repeats" do
    # two formats of one text: the second names its key by the clock of the first

    columns = fn keys, strings ->
      %{
        clients: <<1, 1>>,
        lefts: <<0>>,
        infos: <<6, 0, 0x86, 0>>,
        parents: <<1>>,
        keys: keys,
        strings: strings
      }
    end

    # keys: 0 then 0 again; strings "t", "b" and no second name
    update = v2(columns.(<<1, 0>>, <<2, "tb", 1, 1>>), <<1, 2, 0, 120, 121, 0>>)
    assert {:ok, v1} = Update.to_v1(update)
    assert {:ok, debug} = Update.debug(v1)
    assert debug =~ ~s(format "b" true)
    assert debug =~ ~s(format "b" false)
  end

  test "a snapshot that lists a client without deletions" do
    assert {:ok, snapshot} = Snapshot.decode(<<1, 7, 0, 1, 1, 3>>)
    assert Snapshot.decode(<<0, 1, 1, 3>>) == {:ok, snapshot}
  end

  test "a snapshot taken inside what is one struct now" do
    doc = LocalDoc.new(client_id: 1, skip_gc: true) |> Text.insert(@t, 0, "He")
    snapshot = LocalDoc.snapshot(doc)
    doc = Text.insert(doc, @t, 2, "llo")
    assert {:ok, update} = LocalDoc.encode_state_from_snapshot(doc, snapshot)
    assert string(read(update)) == "He"
  end

  describe "content where no writer here puts it" do
    # "ab", a value, JSON and "cd" in one type
    defp mixed(root) do
      structs = [
        first(4, name("ab"), root),
        after_id({1, 1}, 8, <<1, 119, 1, "v">>),
        after_id({1, 2}, 2, <<1, 1, "7">>),
        after_id({1, 3}, 4, name("cd"))
      ]

      apply!(LocalDoc.new(client_id: 99, skip_gc: true), v1([{1, 0, structs}]))
    end

    test "characters in an array are elements" do
      doc = mixed("a")
      values = ["a", "b", "v", 7.0, "c", "d"]
      assert Array.to_list(doc, @a) == values
      assert LocalDoc.to_json(doc, @a) == values
      assert for(i <- 0..5, do: Array.fetch(doc, @a, i)) == Enum.map(values, &{:ok, &1})
    end

    test "values in a text are not in its string" do
      doc = mixed("t")
      assert string(doc) == "abcd"
      assert Text.to_delta(doc, @t) == [%{insert: "abcd"}]
      assert LocalDoc.as_prelim(doc, @t) == Yex.TextPrelim.from([%{insert: "abcd"}])
      snapshot = LocalDoc.snapshot(doc)
      assert Text.to_delta(doc, @t, snapshot, nil) == [%{insert: "abcd"}]

      # (they count for the positions)
      assert Text.length(doc, @t) == 6
      assert string(Text.insert(doc, @t, 5, "x", %{"b" => true})) == "abcxd"
      assert string(Text.delete(doc, @t, 1, 4)) == "ad"
    end

    test "values in an XML fragment are in its string" do
      fragment = LocalDoc.xml_fragment("x")
      assert LocalDoc.XmlFragment.to_string(mixed("x"), fragment) == "abv7cd"
    end

    test "JSON and characters as entries of a map show their last" do
      entry = fn info, key, content -> [<<info, 1>>, name("m"), name(key), content] end
      json = entry.(0x22, "j", <<2, 1, "1", 1, "2">>)
      doc = read(v1([{1, 0, [json, entry.(0x24, "s", name("ab"))]}]))
      assert LocalDoc.Map.to_map(doc, LocalDoc.map("m")) == %{"j" => 2.0, "s" => "b"}
    end

    test "a sub document whose options are no map" do
      doc = read(v1([{1, 0, [first(9, [name("g"), <<126>>], "a")]}]))
      assert Array.to_list(doc, @a) == [%LocalDoc.Subdoc{guid: "g"}]
      assert LocalDoc.subdocs(doc) == [%LocalDoc.Subdoc{guid: "g"}]
    end
  end

  describe "a link" do
    # in the list [1, 2], itself in the array "a", which also has the link; "t" holds "abc"
    defp linked(source) do
      theirs = [
        first(4, name("abc")),
        first(7, <<0>>, "a"),
        [<<8, 0, 1, 3>>, <<2, 125, 1, 125, 2>>]
      ]

      doc = read(v1([{1, 0, theirs}, {2, 0, [after_id({1, 3}, 7, [7, source])]}]))
      [_, link] = Array.to_list(doc, @a)
      {doc, link}
    end

    # flags: 1 a range, 2 and 4 behind its start and its end, 8 and 16 from and to an end
    # of the type, 32 a root type
    for {what, source, string, list, in_text?} <- [
          {"a root type", [57, 1, "t", 1, "t"], "abc", ["a", "b", "c"], true},
          {"the start of a root type to an element", [45, 1, "t", 1, 1], "ab", ["a", "b"], true},
          {"an element to the end of a root type", [51, 1, 0, 1, "t"], "bc", ["b", "c"], true},
          {"a root type that is empty", [57, 2, "no", 2, "no"], "", [], false},
          {"a nested type", [25, 1, 3, 1, 3], "", [1.0, 2.0], false},
          {"a nested type that is not here", [25, 5, 3, 5, 3], "", [], false},
          {"elements that are not here", [1, 5, 3, 5, 4], "", [], false},
          {"an element that is not here", [0, 5, 3], "", [], false},
          {"what is behind the last element", [7, 1, 2, 1, 2], "", [], false}
        ] do
      test "of #{what}" do
        source = unquote(IO.iodata_to_binary(source))
        {doc, link} = linked(source)
        assert LocalDoc.WeakLink.to_string(doc, link) == unquote(string)
        assert LocalDoc.WeakLink.to_list(doc, link) == unquote(list)
        assert LocalDoc.as_prelim(doc, link) == %Yex.WeakPrelim{reference: source}

        # and in a copy, elsewhere
        doc = Array.push(doc, @a, LocalDoc.as_prelim(doc, link))
        doc = read(LocalDoc.encode_state_as_update!(doc))
        assert [_, _, copy] = Array.to_list(doc, @a)
        assert LocalDoc.WeakLink.to_list(doc, copy) == unquote(list)

        # a change of the text shows in a link into it
        changed = Text.insert(doc, @t, 1, "z")
        assert LocalDoc.changes_deep(doc, changed, @a) != nil == unquote(in_text?)
      end
    end
  end

  test "what was collected elsewhere, in a snapshot of a document that keeps everything" do
    doc =
      LocalDoc.new(client_id: 1)
      |> Array.push(@a, %Yex.ArrayPrelim{list: [1, 2]})
      |> Array.delete(@a, 0, 1)
      |> Text.insert(@t, 0, "x")

    keeps = apply!(LocalDoc.new(skip_gc: true), LocalDoc.encode_state_as_update!(doc))
    assert {:ok, state} = LocalDoc.encode_state_from_snapshot(keeps, LocalDoc.snapshot(keeps))
    assert string(read(state)) == "x"
  end
end
