defmodule Yex.Pure.NativeTest do
  # The Rust NIFs (Yex.Pure.Native) must produce exactly what the Elixir code they
  # replace produces. These compare both on documents covering every content kind.
  use ExUnit.Case, async: true

  alias Yex.{Doc, Text, Array, Map, XmlFragment, XmlElement, XmlText}
  alias Yex.Pure.{Lib0, DocProc, Native, Store, Update, UpdateV2}

  @moduletag skip: not Native.enabled?()

  defp store(%Doc{reference: pid}), do: DocProc.raw(pid, fn s -> {s, s} end)

  defp elixir_encode(s, sv) do
    specs = Update.client_specs(s, sv)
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

      ds = Store.ds_from_store(s)
      expected_v2 = UpdateV2.encode_state_as_update_elixir(s, specs, ds)

      ds_v2 = UpdateV2.encode_ds(ds)
      native = Update.native_specs(s, specs)

      # with lookups and with a pass over all items
      for most <- [false, true] do
        assert {:ok, ^expected} = Native.encode_structs(s.items, s.index, native, {0, most})

        assert {:ok, ^expected_v2} =
                 Native.encode_store_v2(s.items, s.index, native, ds_v2, {0, most})
      end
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

  # Loading into an empty store natively must give the store the Elixir path builds.
  defp assert_same_load(update, opts \\ []) do
    empty =
      struct(Store,
        client_id: 99,
        offset_kind: Keyword.get(opts, :offset_kind, :bytes),
        skip_gc: Keyword.get(opts, :skip_gc, false)
      )

    {structs, ds, _} =
      if opts[:v2], do: UpdateV2.decode_elixir(update), else: Update.decode_elixir(update)

    expected =
      empty
      |> Yex.Pure.Txn.begin(nil, make_ref())
      |> then(&%{&1 | txn: %{&1.txn | local: false}})
      |> Update.apply(structs, ds)
      |> Yex.Pure.Txn.commit()

    assert {:ok, got} = Update.load_into_empty(empty, update, if(opts[:v2], do: :v2, else: :v1))
    assert got.items == expected.items
    assert got.sv == expected.sv
    assert got.branches == expected.branches
    assert got.extra[:fmt] == expected.extra[:fmt]
    assert Store.ds_from_store(got) == Store.ds_from_store(expected)
    assert expected.pending == nil and expected.pending_ds == nil

    idx = fn s ->
      Elixir.Map.new(s.index, fn {c, i} -> {c, Yex.Pure.ClockIndex.to_list(i)} end)
    end

    assert idx.(got) == idx.(expected)
  end

  defp check(doc, load \\ true) do
    {:ok, update} = Yex.encode_state_as_update(doc)

    if load do
      assert_same_load(update)
      assert_same_load(update, offset_kind: :utf16)
      assert_same_load(update, skip_gc: true)
      assert_same_load(elem(Yex.encode_state_as_update_v2(doc), 1), v2: true)
    end

    assert_same_decoding(update)
    assert_same_v2(update)
    assert_same_encoding(doc)

    st = store(doc)
    ds = Yex.Pure.Store.ds_from_store(st)
    assert Update.store_ds_bin(st) == IO.iodata_to_binary(Update.encode_ds_elixir(ds))
    assert Update.store_ds_bin(st, true) == Yex.Pure.UpdateV2.encode_ds_elixir(ds)
    # with deletions not yet folded into the delete set
    pend = %{st | dsx: {%{}, for({c, r} <- ds, {k, l} <- r, do: {c, k, l})}}
    assert Update.store_ds_bin(pend) == IO.iodata_to_binary(Update.encode_ds_elixir(ds))

    assert IO.iodata_to_binary(Update.encode_ds(ds)) ==
             IO.iodata_to_binary(Update.encode_ds_elixir(ds))

    assert Yex.Pure.UpdateV2.encode_ds(ds) == Yex.Pure.UpdateV2.encode_ds_elixir(ds)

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

  test "arrays grown by pushes (chunked value lists) encode like a single insert" do
    doc = Doc.with_options(%Doc.Options{client_id: 1})
    a = Doc.get_array(doc, "a")
    for i <- 1..600, do: Array.push(a, i)

    s = store(doc)
    assert [{:any_chunks, _, 600}] = for({_, it} <- s.items, do: elem(it, 9))
    assert_same_encoding(doc)

    flat = Doc.with_options(%Doc.Options{client_id: 1})
    Array.insert_list(Doc.get_array(flat, "a"), 0, Enum.to_list(1..600))
    {:ok, flat_u} = Yex.encode_state_as_update(flat)
    {:ok, u} = Yex.encode_state_as_update(doc)
    # same struct layout as one insert
    assert u == flat_u

    # splitting a chunked list (insert and delete in the middle)
    Array.insert(a, 300, "x")
    Array.delete_range(a, 10, 5)
    assert_same_encoding(doc)

    copy = Doc.new()
    {:ok, u} = Yex.encode_state_as_update(doc)
    :ok = Yex.apply_update(copy, u)
    assert Array.to_list(Doc.get_array(copy, "a")) == Array.to_list(a)
    assert length(Array.to_list(a)) == 596
  end

  test "an update's delete set equal to the receiver's own is skipped undecoded" do
    d = Doc.new()
    t = Doc.get_text(d, "t")
    Text.insert(t, 0, "hello world")
    Text.delete(t, 2, 3)
    Text.delete(t, 6, 1)
    {:ok, sv} = Yex.encode_state_vector(d)
    {:ok, sv2} = Yex.encode_state_vector_v2(d)
    Text.insert(t, 1, "x")
    {:ok, u1} = Yex.encode_state_as_update(d, sv)
    {:ok, u2} = Yex.encode_state_as_update_v2(d, sv2)

    s = store(d)
    {own1, s} = Update.ds_bin(s)
    {own2, s} = Update.ds_bin(s, true)
    assert {own1, own2} == {Update.store_ds_bin(s), Update.store_ds_bin(s, true)}

    {structs, ds, rest} = Update.decode(u1)
    assert ds != %{}
    assert {^structs, ds0, ^rest} = Update.decode(u1, own1)
    assert ds0 == %{}

    {structs2, ds2, rest2} = UpdateV2.decode(u2)
    assert ds2 == ds
    assert {^structs2, ds20, ^rest2} = UpdateV2.decode(u2, own2)
    assert ds20 == %{}

    # another delete set is decoded in full
    other = Doc.new()
    Text.insert(Doc.get_text(other, "t"), 0, "abc")
    Text.delete(Doc.get_text(other, "t"), 0, 1)
    {other1, _} = Update.ds_bin(store(other))
    assert {^structs, ^ds, ^rest} = Update.decode(u1, other1)
  end

  # 100,000 structs of one deleted clock each, in run-length encoded columns
  defp packed_v2(n) do
    uint = &IO.iodata_to_binary(Lib0.var_uint(&1))
    buf = &(uint.(byte_size(&1)) <> &1)
    lens = <<0x41>> <> uint.(n - 2)
    empty = buf.("")

    <<0>> <>
      empty <>
      buf.(<<7>>) <>
      empty <>
      empty <>
      buf.(<<0>>) <>
      buf.(empty) <> empty <> empty <> buf.(lens) <> uint.(1) <> uint.(n) <> uint.(0) <> uint.(0)
  end

  test "a small update that is much work leaves the normal scheduler" do
    update = packed_v2(100_000)
    assert byte_size(update) < 40
    assert Native.decode_update_v2(update, "") == :dirty
    assert Native.load_update_v2(update, [], false, false) == :dirty

    assert {:ok, {%{7 => structs}, _, _}} = Native.decode_v2(update)
    assert length(structs) == 100_000

    doc = Doc.new()
    assert :ok = Yex.apply_update_v2(doc, update)

    assert {:ok, <<1, 1, 7, 0, 0, 160, 141, 6, 1, 7, 1, 0, 160, 141, 6>>} =
             Yex.encode_state_as_update(doc)
  end

  test "a few structs holding much data leave the normal scheduler" do
    doc = Doc.new()
    m = Doc.get_map(doc, "m")
    for i <- 1..40, do: Map.set(m, "k#{i}", i)
    Map.set(m, "big", %Yex.Buffer{data: :binary.copy(<<255, 0>>, 200_000)})
    s = store(doc)
    {specs, expected} = elixir_encode(s, %{})
    native = Update.native_specs(s, specs)
    ds = UpdateV2.encode_ds(Store.ds_from_store(s))

    assert Native.encode_structs_v1(s.items, s.index, native, true) == :dirty
    assert Native.encode_store_v2_nif(s.items, s.index, native, ds, true) == :dirty
    assert Native.encode_structs(s.items, s.index, native, {41, true}) == {:ok, expected}

    assert Native.encode_store_v2(s.items, s.index, native, ds, {41, true}) ==
             {:ok, UpdateV2.encode_state_as_update_elixir(s, specs, {:encoded, ds})}
  end

  test "a long run of structs merges into one when loaded" do
    uint = &IO.iodata_to_binary(Lib0.var_uint(&1))
    n = 5_000

    for {content, check} <- [
          {fn i -> <<4, 1, ?a + rem(i, 26)>> end, &Text.to_string(Doc.get_text(&1, "t"))},
          {fn i -> <<8, 1, 125, rem(i, 60)>> end, &Array.to_list(Doc.get_array(&1, "t"))}
        ] do
      structs =
        for i <- 0..(n - 1), into: <<>> do
          <<cref, rest::binary>> = content.(i)

          if i == 0,
            do: <<cref, 1, 1, "t", rest::binary>>,
            else: <<cref + 0x80, 5>> <> uint.(i - 1) <> rest
        end

      update = <<1>> <> uint.(n) <> <<5, 0>> <> structs <> <<0>>
      doc = Doc.new()
      assert :ok = Yex.apply_update(doc, update)
      assert map_size(store(doc).items) == 1

      # one struct already there: integrated in Elixir instead
      other = Doc.new()
      Map.set(Doc.get_map(other, "m"), "x", 1)
      assert :ok = Yex.apply_update(other, update)
      assert check.(doc) == check.(other)
    end
  end

  test "both schedulers' variants of the delete set encoder give the same bytes" do
    ds = %{7 => for(i <- 0..6_000, do: {i * 3, 1}), 9 => [{0, 4}]}
    pend = [{7, 1, 1}, {8, 5, 2}]

    for v2 <- [false, true] do
      assert {:ok, bin} = Native.encode_ds_dirty(ds, pend, v2)
      # :dirty when a busy machine used up its time
      assert Native.encode_ds_nif(ds, pend, v2) in [{:ok, bin}, :dirty]
      assert {:ok, ^bin} = Native.encode_ds(ds, pend, v2)
    end

    assert {:ok, bin} = Native.encode_ds(ds, [], false)
    assert bin == IO.iodata_to_binary(Update.encode_ds(ds))
  end

  test "a kept text string follows remote edits" do
    a = Doc.with_options(%Yex.Doc.Options{client_id: 1})
    b = Doc.with_options(%Yex.Doc.Options{client_id: 2})
    ta = Doc.get_text(a, "t")
    tb = Doc.get_text(b, "t")
    :rand.seed(:exsss, {4, 5, 6})

    for i <- 1..300 do
      {:ok, sv} = Yex.encode_state_vector(b)
      len = Text.length(ta)

      case :rand.uniform(4) do
        1 when len > 5 -> Text.delete(ta, :rand.uniform(len - 3), 2)
        2 when len > 5 -> Text.format(ta, :rand.uniform(len - 3), 2, %{"b" => i})
        _ -> Text.insert(ta, :rand.uniform(len + 1) - 1, "<#{i}>")
      end

      {:ok, u} = Yex.encode_state_as_update(a, sv)
      :ok = Yex.apply_update(b, u)
      kept = Text.to_string(tb)
      assert kept == Text.to_string(ta)
    end
  end

  test "peers with different deletions converge through apply_update" do
    a = Doc.with_options(%Yex.Doc.Options{client_id: 1})
    b = Doc.with_options(%Yex.Doc.Options{client_id: 2})
    Text.insert(Doc.get_text(a, "t"), 0, "abcdefghij")
    {:ok, u} = Yex.encode_state_as_update(a)
    :ok = Yex.apply_update(b, u)

    for {da, db, v2} <- [{a, b, false}, {b, a, true}, {a, b, true}, {b, a, false}] do
      Text.delete(Doc.get_text(da, "t"), 1, 1)
      Text.delete(Doc.get_text(db, "t"), 3, 2)
      {:ok, sva} = if(v2, do: Yex.encode_state_vector_v2(da), else: Yex.encode_state_vector(da))
      {:ok, svb} = if(v2, do: Yex.encode_state_vector_v2(db), else: Yex.encode_state_vector(db))

      if v2 do
        {:ok, ua} = Yex.encode_state_as_update_v2(da, svb)
        {:ok, ub} = Yex.encode_state_as_update_v2(db, sva)
        :ok = Yex.apply_update_v2(db, ua)
        :ok = Yex.apply_update_v2(da, ub)
      else
        {:ok, ua} = Yex.encode_state_as_update(da, svb)
        {:ok, ub} = Yex.encode_state_as_update(db, sva)
        :ok = Yex.apply_update(db, ua)
        :ok = Yex.apply_update(da, ub)
      end

      assert Text.to_string(Doc.get_text(da, "t")) == Text.to_string(Doc.get_text(db, "t"))
      assert Update.store_ds_bin(store(da)) == Update.store_ds_bin(store(db))
    end

    assert Text.to_string(Doc.get_text(a, "t")) == "a"
  end

  test "text_string reads the live strings in list order" do
    s = Yex.LocalDoc.new().store
    {s, bid} = Store.get_or_create_root(s, "t", :text)
    txn = fn s, f -> s |> Yex.Pure.Txn.begin(nil, make_ref()) |> f.() |> Yex.Pure.Txn.commit() end
    s = txn.(s, &Yex.Pure.Text.insert(&1, bid, 0, "héllo 😀 world"))
    s = txn.(s, &Yex.Pure.Text.insert(&1, bid, 3, "XY"))
    s = txn.(s, &Yex.Pure.Text.delete(&1, bid, 1, 2))
    s = txn.(s, &Yex.Pure.Text.format(&1, bid, 0, 4, %{"b" => true}))

    walk = fn walk, id, acc ->
      case id && Store.item(s, id) do
        nil -> acc
        {:item, _, _, _, r, _, _, _, _, {:string, u}, _, false, _, _} -> walk.(walk, r, acc <> u)
        it -> walk.(walk, elem(it, 4), acc)
      end
    end

    expected = walk.(walk, Store.branch(s, bid).start, "")
    assert {:ok, ^expected} = Native.text_string(s.items, Store.branch(s, bid).start, 0)
    assert Yex.Pure.Text.to_string(s, bid) == expected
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

    assert Native.encode_structs(s.items, s.index, Update.native_specs(s, specs), {0, true}) ==
             :fallback

    ds_bin = UpdateV2.encode_ds(Store.ds_from_store(s))

    assert Native.encode_store_v2(
             s.items,
             s.index,
             Update.native_specs(s, specs),
             ds_bin,
             {0, true}
           ) ==
             :fallback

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

  test "deleted nested types, overwritten map keys and split deletions load the same" do
    doc = Doc.new()
    m = Doc.get_map(doc, "m")
    Map.set(m, "t", Yex.TextPrelim.from("nested text 😀"))
    Map.set(m, "a", Yex.ArrayPrelim.from([1, Yex.MapPrelim.from(%{"x" => "y"})]))
    Map.set(m, "k", 1)
    Map.set(m, "k", 2)
    Map.set(m, "k", "three")
    Map.delete(m, "t")
    t = Doc.get_text(doc, "text")
    Text.insert(t, 0, "abcdefghij")
    Text.delete(t, 2, 3)
    Text.insert(t, 4, "XY")
    Text.delete(t, 0, 1)
    a = Doc.get_array(doc, "arr")
    Array.insert_list(a, 0, Enum.to_list(1..20))
    Array.delete_range(a, 3, 10)
    check(doc)

    # remote deletions arrive in the update's delete set, splitting structs
    other = Doc.new()
    :ok = Yex.apply_update(other, Yex.encode_state_as_update!(doc))
    Text.delete(Doc.get_text(other, "text"), 1, 2)
    Map.delete(Doc.get_map(other, "m"), "a")
    check(other)
  end

  test "sub documents" do
    doc = Doc.new()
    m = Doc.get_map(doc, "m")
    Map.set(m, "sub", Yex.Doc.new())
    # sub documents are integrated by the Elixir code
    assert Update.load_into_empty(%Store{}, Yex.encode_state_as_update!(doc)) == :fallback
    check(doc, false)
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

  test "loading concurrent edits of text, arrays and maps (fuzz)" do
    for seed <- 1..25 do
      :rand.seed(:exsss, {seed, 5, 9})

      docs =
        for i <- 1..3,
            do: Doc.with_options(%Yex.Doc.Options{client_id: i * 7, offset_kind: :utf16})

      for round <- 1..40 do
        for d <- docs do
          t = Doc.get_text(d, "t")
          a = Doc.get_array(d, "a")
          m = Doc.get_map(d, "m")
          tl = Text.length(t)
          al = Array.length(a)

          case :rand.uniform(7) do
            1 when tl > 3 -> Text.delete(t, :rand.uniform(tl - 1) - 1, 2)
            2 when al > 2 -> Array.delete(a, :rand.uniform(al) - 1)
            3 -> Map.set(m, "k#{:rand.uniform(4)}", :rand.uniform(100))
            4 -> Map.delete(m, "k#{:rand.uniform(4)}")
            5 -> Array.insert(a, :rand.uniform(al + 1) - 1, Enum.random(["x", 1, nil, [1]]))
            _ -> Text.insert(t, :rand.uniform(tl + 1) - 1, Enum.random(["ab", "é", "😀", "z"]))
          end
        end

        if rem(round, :rand.uniform(6)) == 0 do
          for d1 <- docs, d2 <- docs, d1 != d2 do
            {:ok, sv} = Yex.encode_state_vector(d2)
            :ok = Yex.apply_update(d2, Yex.encode_state_as_update!(d1, sv))
          end
        end
      end

      for d <- docs do
        update = Yex.encode_state_as_update!(d)
        assert_same_load(update)
        assert_same_load(update, offset_kind: :utf16)
        assert_same_load(elem(Yex.encode_state_as_update_v2(d), 1), v2: true)
      end
    end
  end

  # Edits made apart meet for the first time in the merged update, so loading it has to
  # clean up the formats they repeat.
  test "loading concurrent formats cleans them up (fuzz)" do
    cleaned =
      for seed <- 1..60 do
        :rand.seed(:exsss, {seed, 2, 4})
        base = Doc.with_options(%Yex.Doc.Options{client_id: 100, offset_kind: :utf16})
        Text.insert(Doc.get_text(base, "t"), 0, "some text 😀 to format")
        nested = Array.push_and_get(Doc.get_array(base, "a"), Yex.TextPrelim.from("inner text"))
        Text.format(nested, 1, 4, %{"b" => true})
        start = Yex.encode_state_as_update!(base)

        updates =
          for client <- 1..3 do
            d = Doc.with_options(%Yex.Doc.Options{client_id: client, offset_kind: :utf16})
            :ok = Yex.apply_update(d, start)

            texts =
              if rem(seed, 3) == 0,
                do: [Array.fetch!(Doc.get_array(d, "a"), 0)],
                else: [Doc.get_text(d, "t"), Array.fetch!(Doc.get_array(d, "a"), 0)]

            for _ <- 1..6, do: format_or_edit(Enum.random(texts))
            Yex.encode_state_as_update!(d)
          end

        {:ok, update} = Yex.merge_updates(updates)
        assert_same_load(update)
        assert_same_load(update, offset_kind: :utf16)
        assert_same_load(update, skip_gc: true)
        assert_same_load(UpdateV2.from_v1(update), v2: true)

        {:ok, loaded} = Update.load_into_empty(%Store{}, update)
        {_, ds, _} = Update.decode(update)
        Store.ds_from_store(loaded) != Store.normalize_ds(ds)
      end

    assert Enum.any?(cleaned)
  end

  defp format_or_edit(text) do
    len = Text.length(text)
    at = :rand.uniform(max(len - 4, 1)) - 1
    value = Enum.random([true, nil, "x"])

    case :rand.uniform(4) do
      1 when len > 4 -> Text.delete(text, at, :rand.uniform(3))
      2 -> Text.insert(text, at, "new", %{Enum.random(["b", "i"]) => value})
      _ -> Text.format(text, at, :rand.uniform(4), %{Enum.random(["b", "i"]) => value})
    end
  end

  # The states of the scenarios Yex.YjsScenarioTest compares with Yjs, loaded natively.
  test "loading the states of the Yjs scenarios" do
    config = %{offset_kind: :utf16, steps: 160, check_every: 16, undo: [], skip_gc: false}

    for ids <- [[10, 20, 30], [4_294_967_290, 77]], seed <- 1..12 do
      {_ops, obs} = Yex.YrsScenario.generate(Elixir.Map.put(config, :client_ids, ids), seed)

      for %{v1: v1, v2: v2} <- states(obs) do
        assert_same_decoding(v1)
        assert_same_load(v1)
        assert_same_load(v1, offset_kind: :utf16, skip_gc: true)
        assert_same_load(v2, v2: true)
      end
    end
  end

  test "an update with something missing waits, also in an empty document" do
    [first, second] =
      for text <- ["one", "two"],
          reduce: {Doc.with_options(%Yex.Doc.Options{client_id: 1}), []} do
        {doc, updates} ->
          {:ok, sv} = Yex.encode_state_vector(doc)
          Text.insert(Doc.get_text(doc, "t"), 0, text)
          {doc, updates ++ [Yex.encode_state_as_update!(doc, sv)]}
      end
      |> elem(1)

    assert Update.load_into_empty(%Store{}, second) == :fallback

    doc = Doc.new()
    :ok = Yex.apply_update(doc, second)
    assert Text.to_string(Doc.get_text(doc, "t")) == ""

    # what waits is part of the state, in both formats
    for {encode, apply} <- [
          {&Yex.encode_state_as_update_v1/1, &Yex.apply_update_v1/2},
          {&Yex.encode_state_as_update_v2/1, &Yex.apply_update_v2/2}
        ] do
      {:ok, state} = encode.(doc)
      copy = Doc.new()
      :ok = apply.(copy, state)
      :ok = Yex.apply_update(copy, first)
      assert Text.to_string(Doc.get_text(copy, "t")) == "twoone"
    end
  end

  defp states(%{v1: _, v2: _, pending: _} = state), do: [state]
  defp states(%{} = m) when not is_struct(m), do: m |> Elixir.Map.values() |> states()
  defp states(l) when is_list(l), do: Enum.flat_map(l, &states/1)
  defp states(t) when is_tuple(t), do: t |> Tuple.to_list() |> states()
  defp states(_), do: []

  test "an XmlHook keeps its name" do
    # one struct of client 1: XmlHook "hook" in the root "x"
    update = <<1, 1, 1, 0, 7, 1, 1, "x", 5, 4, "hook", 0>>
    assert_same_load(update)
    assert_same_load(UpdateV2.from_v1(update), v2: true)
    assert_same_decoding(update)
    assert_same_v2(update)

    doc = Doc.new()
    :ok = Yex.apply_update(doc, update)
    assert_same_encoding(doc)
    assert Yex.encode_state_as_update!(doc) == update
  end

  test "a Yjs document from the test data" do
    update = File.read!(Path.expand("test_data/blocknote_data.bin", __DIR__))
    assert_same_load(update)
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
  end

  # (test/invalid_text_test.exs checks the errors the Elixir code then gives)
  test "updates with text that is no UTF-8, JSON that is none or an unknown type fall back" do
    in_root = fn info, content -> <<1, 1, 1, 0, info, 1, 1, ?a, content::binary, 0>> end

    for {good, bad} <- [
          # the root's name, the key of a map entry
          {<<1, 1, 1, 0, 4, 1, 1, ?a, 1, ?x, 0>>, <<1, 1, 1, 0, 4, 1, 1, 0xFF, 1, ?x, 0>>},
          {in_root.(0x28, <<1, ?k, 1, 126>>), in_root.(0x28, <<1, 0xFF, 1, 126>>)},
          # text, JSON, embed, format
          {in_root.(4, <<1, ?x>>), in_root.(4, <<1, 0xFF>>)},
          {in_root.(2, <<1, 9, "undefined">>), in_root.(2, <<1, 3, ?", 0xFF, ?">>)},
          {in_root.(5, <<4, "null">>), in_root.(5, <<9, "undefined">>)},
          {in_root.(6, <<1, ?b, 4, "true">>), in_root.(6, <<1, 0xFF, 4, "true">>)},
          {in_root.(6, <<1, ?b, 1, ?1>>), in_root.(6, <<1, ?b, 2, "tr">>)},
          # tag, unknown type
          {in_root.(7, <<3, 1, ?p>>), in_root.(7, <<3, 1, 0xFF>>)},
          {in_root.(7, <<6>>), in_root.(7, <<8>>)},
          # values: a string, a key
          {in_root.(8, <<1, 119, 1, ?x>>), in_root.(8, <<1, 119, 1, 0xFF>>)},
          {in_root.(8, <<1, 118, 1, 1, ?k, 126>>), in_root.(8, <<1, 118, 1, 1, 0xFF, 126>>)}
        ] do
      assert {:ok, _} = Native.decode_v1(good)
      assert {:ok, _} = Update.load_into_empty(%Store{client_id: 9}, good)
      assert Native.decode_v1(bad) == :fallback
      assert Update.load_into_empty(%Store{client_id: 9}, bad) == :fallback
    end
  end

  test "delete sets encode like the Elixir encoders" do
    for ds <- [
          %{},
          %{1 => []},
          %{5 => [{3, 2}, {0, 1}, {1, 2}], 2 => [{10, 5}, {12, 1}], 9 => [{0, 1}, {2, 1}]}
        ] do
      assert IO.iodata_to_binary(Update.encode_ds(ds)) ==
               IO.iodata_to_binary(Update.encode_ds_elixir(ds))

      assert Yex.Pure.UpdateV2.encode_ds(ds) == Yex.Pure.UpdateV2.encode_ds_elixir(ds)
    end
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

    # (half of a surrogate pair, an integer past 64 bits)
    for json <- [~s("\\ud800"), "12345678901234567890"] do
      update = format_update(json)
      assert Native.decode_v1(update) == :fallback
      assert {_, _, _} = Update.decode(update)
    end

    for json <- ["1e400", "[1,]", "undefined"] do
      update = format_update(json)
      assert Native.decode_v1(update) == :fallback
      assert catch_throw(Update.decode(update)) == :invalid_json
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
