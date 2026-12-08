defmodule Yex.Pure.NativeTest do
  # The Rust NIFs (Yex.Pure.Native) must produce exactly what the Elixir code they
  # replace produces. These compare both on documents covering every content kind.
  use ExUnit.Case, async: true

  alias Yex.{Doc, Text, Array, Map, XmlFragment, XmlElement, XmlText}
  alias Yex.Pure.{DocProc, Native, Store, Update, UpdateV2}

  @moduletag skip: not Native.enabled?()

  defp store(%Doc{reference: pid}), do: DocProc.raw(pid, fn s -> {s, s} end)

  defp elixir_encode(s, sv) do
    clients =
      s
      |> Store.public_sv()
      |> Enum.filter(fn {c, k} -> Update.newer?(sv, c, k) end)
      |> Enum.sort_by(fn {c, _} -> -c end)

    specs =
      Enum.map(clients, fn {c, _} ->
        clock = max(Elixir.Map.get(sv, c, 0), Store.first_clock(s, c) || 0)
        lo = with {_, k} <- Store.find_start(s, {c, clock}), do: k, else: (_ -> clock)
        {c, clock, lo}
      end)

    {specs, IO.iodata_to_binary(Update.encode_structs_elixir(s, specs))}
  end

  # Both encoders for the full state and for state vectors cutting into structs.
  defp assert_same_encoding(doc) do
    s = store(doc)

    svs =
      [%{}, s.sv] ++
        for seed <- 1..5 do
          :rand.seed(:exsss, {seed, 7, 11})
          Elixir.Map.new(s.sv, fn {c, k} -> {c, :rand.uniform(k + 1) - 1} end)
        end

    for sv <- svs do
      {specs, expected} = elixir_encode(s, sv)
      assert {:ok, ^expected} = Native.encode_structs(s.items, s.index, specs)

      ds = Store.ds_from_store(s)
      expected_v2 = UpdateV2.encode_state_as_update_elixir(s, specs, ds)

      assert {:ok, ^expected_v2} =
               Native.encode_store_v2(s.items, s.index, specs, UpdateV2.encode_ds(ds))
    end
  end

  defp assert_same_v2(v1_update) do
    {clients, ds, _} = Update.decode_elixir(v1_update)

    list =
      clients
      |> Enum.reject(fn {_, l} -> l == [] end)
      |> Enum.sort_by(fn {c, _} -> -c end)
      |> Enum.map(fn {c, l} -> {c, Enum.sort_by(l, fn %{id: {_, k}} -> k end)} end)

    v2 = UpdateV2.encode_decoded_elixir(list, ds, true)
    assert {:ok, ^v2} = Native.encode_decoded_v2(list, UpdateV2.encode_ds(ds))
    assert {:ok, decoded} = Native.decode_v2(v2)
    assert decoded == UpdateV2.decode_elixir(v2)
  end

  defp assert_same_decoding(update) do
    assert {:ok, decoded} = Native.decode_v1(update)
    assert decoded == Update.decode_elixir(update)
  end

  defp check(doc) do
    {:ok, update} = Yex.encode_state_as_update(doc)
    assert_same_decoding(update)
    assert_same_v2(update)
    assert_same_encoding(doc)

    # diffs against a partial state vector decode the same too (split structs)
    s = store(doc)

    for {c, k} <- s.sv, k > 1 do
      sv = Update.encode_sv(%{c => div(k, 2)})
      {:ok, diff} = Yex.encode_state_as_update(doc, sv)
      assert_same_decoding(diff)
      assert_same_v2(diff)
    end
  end

  test "text with multi byte and astral characters, deletes and formats" do
    doc = Doc.new()
    t = Doc.get_text(doc, "t")
    Text.insert(t, 0, "héllo 😀 wörld 日本語 🎉🎉 end")
    Text.delete(t, 3, 4)
    Text.insert(t, 2, "ab😀c")
    Text.format(t, 1, 5, %{"bold" => true, "color" => "#ff0000", "n" => 3, "m" => nil})
    Text.format(t, 4, 2, %{"nested" => %{"a" => [1, "x", false], "b" => "q\"\\/\n\t\u0001"}})
    Text.insert_embed(t, 3, %{"image" => "a.png", "size" => [1, 2]})

    other = Doc.new()
    ot = Doc.get_text(other, "t")
    Text.insert(ot, 0, "concurrent 🎉")
    {:ok, u} = Yex.encode_state_as_update(other)
    :ok = Yex.apply_update(doc, u)
    Text.insert(t, 5, "after merge")
    Text.delete(t, 0, 2)
    check(doc)
  end

  test "array and map values of every lib0 type" do
    doc = Doc.new()
    a = Doc.get_array(doc, "a")

    values = [
      1,
      -1,
      0,
      2_147_483_647,
      -2_147_483_647,
      2_147_483_648,
      -9_007_199_254_740_991,
      9_007_199_254_740_993,
      1.5,
      -0.1,
      1.0e300,
      0.0,
      "str",
      "",
      "😀",
      true,
      false,
      nil,
      [1, [2, ["deep", %{"k" => 1}]]],
      %{"a" => 1, "b" => %{"c" => [true]}, "" => "empty key"},
      Yex.Buffer.from(<<0, 1, 255>>)
    ]

    Array.insert_list(a, 0, values)
    Array.delete(a, 2)
    Array.insert_list(a, 3, Enum.to_list(1..50))
    Array.delete_range(a, 10, 5)

    m = Doc.get_map(doc, "m")
    for {v, i} <- Enum.with_index(values), do: Map.set(m, "k#{i}", v)
    Map.set(m, "k0", "overwritten")
    Map.delete(m, "k1")
    check(doc)
  end

  test "maps past 32 keys are left to the Elixir encoder" do
    doc = Doc.new()
    m = Doc.get_map(doc, "m")
    Map.set(m, "big", Enum.into(1..40, %{}, &{"key#{&1}", &1}))
    s = store(doc)
    {specs, expected} = elixir_encode(s, %{})
    assert Native.encode_structs(s.items, s.index, specs) == :fallback
    ds_bin = UpdateV2.encode_ds(Store.ds_from_store(s))
    assert Native.encode_store_v2(s.items, s.index, specs, ds_bin) == :fallback
    assert IO.iodata_to_binary(Update.encode_structs(s, %{})) == expected
    {:ok, update} = Yex.encode_state_as_update(doc)
    assert_same_decoding(update)
  end

  test "nested shared types and xml" do
    doc = Doc.new()
    a = Doc.get_array(doc, "a")
    Array.push(a, Yex.MapPrelim.from(%{"x" => Yex.TextPrelim.from("inner 😀")}))
    Array.push(a, Yex.ArrayPrelim.from([1, 2, 3]))

    f = Doc.get_xml_fragment(doc, "x")
    XmlFragment.push(f, Yex.XmlTextPrelim.from("hello"))
    XmlFragment.push(f, Yex.XmlElementPrelim.empty("div"))
    {:ok, el} = XmlFragment.fetch(f, 1)
    XmlElement.insert_attribute(el, "class", "c1")
    XmlElement.push(el, Yex.XmlTextPrelim.from("inside"))
    {:ok, xt} = XmlFragment.fetch(f, 0)
    XmlText.format(xt, 0, 3, %{"b" => true})
    XmlFragment.delete(f, 0, 1)
    check(doc)
  end

  test "sub documents" do
    doc = Doc.new()
    m = Doc.get_map(doc, "m")
    Map.set(m, "sub", Yex.Doc.new())
    check(doc)
  end

  test "random edits by several clients" do
    docs =
      for i <- 1..3, do: Doc.with_options(%Yex.Doc.Options{client_id: i, offset_kind: :utf16})

    :rand.seed(:exsss, {3, 2, 1})
    chars = ["a", "é", "日", "😀", "xyz"]

    for round <- 1..30 do
      for d <- docs do
        t = Doc.get_text(d, "t")
        len = Text.length(t)

        if len > 4 and :rand.uniform() < 0.3,
          do: Text.delete(t, :rand.uniform(len - 2), 2),
          else: Text.insert(t, :rand.uniform(len + 1) - 1, Enum.random(chars))
      end

      if rem(round, 5) == 0 do
        for d1 <- docs, d2 <- docs, d1 != d2 do
          {:ok, sv} = Yex.encode_state_vector(d2)
          {:ok, u} = Yex.encode_state_as_update(d1, sv)
          :ok = Yex.apply_update(d2, u)
        end
      end
    end

    Enum.each(docs, &check/1)
  end

  test "a Yjs document from the test data" do
    update = File.read!(Path.expand("test_data/blocknote_data.bin", __DIR__))
    assert_same_decoding(update)
    assert_same_v2(update)
    doc = Doc.new()
    :ok = Yex.apply_update(doc, update)
    assert_same_encoding(doc)
  end

  test "updates the NIF leaves to Elixir fall back" do
    # malformed: truncated, trailing garbage in a var int
    assert Native.decode_v1(<<1, 1>>) == :fallback
    assert Native.decode_v1(<<>>) == :fallback

    assert Native.decode_v1(<<255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255>>) ==
             :fallback

    # invalid UTF-8 in a string content is repaired by the Elixir decoder
    bad = <<1, 1, 1, 0, 4, 1, 1, ?t, 2, 0xFF, 0xFE, 0>>
    assert Native.decode_v1(bad) == :fallback
    assert {_, _, _} = Update.decode(bad)
  end

  test "JSON content decodes like JSON.decode!/1" do
    for json <- [
          ~s({"a":1,"a":2}),
          ~s([1e2, 1.5, -0, 0.1, 123456789012]),
          ~s("\\ud83d\\ude00 \\u00e9 \\n"),
          ~s( { "x" : [ true , false , null ] } ),
          ~s("plain")
        ] do
      update = format_update(json)
      assert_same_decoding(update)
    end

    for json <- [~s("\\ud800"), "1e400", "[1,]", "undefined", "12345678901234567890"] do
      update = format_update(json)
      assert Native.decode_v1(update) == :fallback
      assert {_, _, _} = Update.decode(update)
    end
  end

  # one ContentFormat item {"k" => json} in root text "t" of client 1
  defp format_update(json) do
    IO.iodata_to_binary([
      <<1, 1, 1, 0, 6, 1, 1, ?t, 1, ?k>>,
      Yex.Pure.Lib0.var_string(json),
      <<0>>
    ])
  end
end
