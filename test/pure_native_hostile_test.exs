defmodule Yex.Pure.NativeHostileTest do
  # Input that the NIFs must survive as the Elixir code does: ids past 64 bits, updates made
  # to be much work, a process with a limit on its heap.
  use ExUnit.Case, async: true

  alias Yex.LocalDoc
  alias Yex.Pure.{Content, Lib0, Native, Store, Update, UpdateV2}
  import Yex.Pure.Item

  @big 0x1_0000_0000_0000_0000

  defp uint(n), do: Lib0.var_uint(n)
  defp bin(io), do: IO.iodata_to_binary(io)

  # one struct of client 1 in the root "a"
  defp in_root(ref, content), do: bin([1, 1, 1, 0, ref, 1, 1, ?a, content, 0])

  # structs: `[{client, struct}]`, one each, at clock 0
  defp clients(structs) do
    bin([uint(length(structs)), for({c, st} <- structs, do: [1, uint(c), 0, st]), 0])
  end

  defp load(update, version \\ :v1), do: LocalDoc.apply_update(LocalDoc.new(), update, version)

  defp assert_quick(fun) do
    {us, result} = :timer.tc(fun)
    assert us < 3_000_000, "took #{div(us, 1000)} ms"
    result
  end

  describe "numbers past what JavaScript counts exactly" do
    @safe 9_007_199_254_740_991

    # text "xy" with the "x" deleted, the client in the structs and in the delete set
    defp typed(client, deleted_of),
      do: bin([1, 1, uint(client), 0, 4, 1, 1, ?a, 2, "xy", 1, uint(deleted_of), 1, 0, 1])

    # with it as the client of an origin, a right origin and a parent
    defp refers(client) do
      for {info, parent} <- [{0x84, []}, {0x44, []}, {0x04, 0}],
          do: bin([1, 1, 1, 0, info, parent, uint(client), 0, 1, ?x, 0])
    end

    test "are taken as client ids up to there" do
      assert {:ok, doc} = load(typed(@safe, @safe))
      assert LocalDoc.Text.to_string(doc, LocalDoc.text("a")) == "y"
      {:ok, v2} = LocalDoc.encode_state_as_update(doc, nil, :v2)
      assert {:ok, copy} = load(v2, :v2)
      assert copy.store.sv == %{@safe => 2}
    end

    test "are an error as client ids, everywhere in an update" do
      for client <- [@safe + 1, @big],
          update <- [typed(client, client), typed(1, client) | refers(client)] do
        assert {:error, _} = load(update)
        # (the decoder of the NIF leaves the error to Elixir)
        assert Native.decode_v1(update) == :fallback
        assert Update.load_into_empty(%Store{}, update) == :fallback
      end
    end

    test "are an error as client ids in an update v2" do
      gc = &%{kind: :gc, id: {&1, 0}, len: 1}
      bad = &UpdateV2.encode_decoded_elixir([{&1, [gc.(&1)]}], &2)

      assert {:ok, _} = load(bad.(@safe, %{@safe => [{0, 1}]}), :v2)

      for update <- [bad.(@safe + 1, %{}), bad.(@big, %{}), bad.(1, %{(@safe + 1) => [{0, 1}]})] do
        assert {:error, _} = load(update, :v2)
        assert Native.decode_v2(update) == :fallback
        assert Update.load_into_empty(%Store{}, update, :v2) == :fallback
      end
    end

    test "are an error as integers of a value" do
      for {n, ok} <- [{@safe, true}, {-@safe, true}, {@safe + 1, false}, {-@safe - 1, false}] do
        update = in_root(8, [1, 125, Lib0.var_int(n)])
        assert match?({:ok, _}, load(update)) == ok
        assert match?({:ok, _}, Native.decode_v1(update)) == (ok and Native.enabled?())
      end
    end

    @tag skip: not Native.enabled?()
    test "are left to Elixir by every encoder" do
      ds = %{@big => [{0, 1}]}
      gc = %{kind: :gc, id: {@big, 0}, len: 1}
      assert Native.encode_ds(ds, [], false) == :fallback
      assert Native.encode_ds(%{}, [{@big, 0, 1}], true) == :fallback
      assert Native.encode_structs(%{}, %{}, [{@big, 0, 0}], {1, true}) == :fallback
      assert Native.encode_store_v2(%{}, %{}, [{@big, 0, 0}], <<0>>, {1, true}) == :fallback
      assert Native.encode_decoded_v2([{@big, [gc]}], <<0>>) == :fallback
    end
  end

  test "an origin at a clock past 62 bits is written in v2 as Elixir writes it" do
    far = 0x7000_0000_0000_0000
    item = [0x84, uint(2), uint(far), 1, ?x]
    update = clients([{1, item}])
    {clients, ds, _} = Update.decode_elixir(update)
    expected = UpdateV2.encode_decoded_elixir(Map.to_list(clients), ds)
    assert {:ok, ^expected} = LocalDoc.Update.to_v2(update)
  end

  describe "updates made to be much work" do
    @n 100_000

    test "a map with many keys, as a value and as JSON" do
      any = in_root(8, [1, 118, uint(@n), for(i <- 1..@n, do: [Lib0.var_string("k#{i}"), 126])])
      json = ["{", Enum.map_intersperse(1..@n, ",", &~s("k#{&1}":1)), "}"] |> bin()

      for update <- [any, in_root(5, Lib0.var_string(json))] do
        assert {:ok, doc} = assert_quick(fn -> load(update) end)
        assert [%{content: {_, value}}] = elem(Update.decode_elixir(update), 0)[1]
        assert %{} = value |> List.wrap() |> hd()
        assert Store.item(doc.store, {1, 0})
      end
    end

    test "repeated keys among many: the first one stays" do
      keys = Enum.concat(1..40, 1..40)
      any = for {k, i} <- Enum.with_index(keys), do: [Lib0.var_string("k#{k}"), 125, i]
      json = Enum.map_intersperse(Enum.with_index(keys), ",", fn {k, i} -> ~s("k#{k}":#{i}) end)

      for update <- [
            in_root(8, [1, 118, uint(80), any]),
            in_root(5, Lib0.var_string(bin(["{", json, "}"])))
          ] do
        {structs, _, _} = Update.decode(update)
        assert structs == elem(Update.decode_elixir(update), 0)
        [%{content: {_, value}}] = structs[1]
        assert %{"k1" => 0, "k17" => 16, "k40" => 39} = value |> List.wrap() |> hd()
      end
    end

    @tag skip: not Native.enabled?()
    test "many clients: empty, in the delete set, with ids that share their low bits" do
      empty = bin([uint(@n), for(i <- 1..@n, do: [0, uint(i), 0]), 0])
      in_ds = bin([1, 1, 1, 0, 0, 1, uint(@n), for(i <- 1..@n, do: [uint(i), 0])])
      gcs = clients(for i <- 1..@n, do: {i * 0x10_0000_0000, [0, 1]})

      for update <- [empty, in_ds, gcs],
          do: assert({:ok, _} = assert_quick(fn -> load(update) end))
    end

    @tag skip: not Native.enabled?()
    test "clients that wait for each other in a chain, in either direction" do
      n = 50_000
      first = [4, 1, 1, ?a, 1, ?x]
      after_client = &[0x84, uint(&1), 0, 1, ?x]
      up = [{n, first} | for(i <- 1..(n - 1), do: {i, after_client.(i + 1)})]
      down = [{1, first} | for(i <- 2..n, do: {i, after_client.(i - 1)})]

      for structs <- [up, down] do
        update = clients(structs)
        assert {:ok, store} = assert_quick(fn -> Update.load_into_empty(%Store{}, update) end)
        assert map_size(store.sv) == n
        assert Yex.Pure.Text.to_string(store, {:root, "a"}) == String.duplicate("x", n)
      end
    end
  end

  @tag skip: not Native.enabled?()
  test "many entries of one map key that name no other" do
    entries = fn client, n ->
      structs = for i <- 1..n, do: [0x28, 1, 1, ?m, 1, ?k, 1, 125, rem(i, 60)]
      [uint(n), uint(client), 0, structs]
    end

    for {update, n} <- [
          {[1, entries.(1, 50_000), 0], 50_000},
          {[2, entries.(2, 1_000), entries.(1, 1_000), 0], 2_000},
          {[2, entries.(2, 40), entries.(1, 50), 0], 90}
        ] do
      update = IO.iodata_to_binary(update)
      assert {:ok, store} = assert_quick(fn -> Update.load_into_empty(%Store{}, update) end)
      assert store.sv |> Map.values() |> Enum.sum() == n

      {:ok, from_elixir} =
        LocalDoc.apply_update(LocalDoc.Map.set(LocalDoc.new(), LocalDoc.map("x"), "y", 1), update)

      {:ok, loaded} = LocalDoc.apply_update(LocalDoc.new(), update)
      map = LocalDoc.map("m")
      assert LocalDoc.to_json(loaded, map) == %{"k" => 1}
      assert LocalDoc.to_json(from_elixir, map) == %{"k" => 1}
    end
  end

  # Rust gives up on these after some work, and Elixir looks the places up in a tree
  describe "an update made to walk and split a lot" do
    # `n` structs of client 2 behind places in one long struct of client 1
    defp into(n, ref, content, place) do
      structs = for i <- 1..n, do: [0x84, 1, uint(place.(i)), 1, ?b]
      bin([2, uint(n), 2, 0, structs, 1, 1, 0, ref, 1, 1, ?a, content, 0])
    end

    # client 9's structs all go past those of client 1
    defp behind(n) do
      struct = [0x08, 1, 1, ?a, 1, 125, 1]
      list = &List.duplicate(struct, &1)
      first = [0x88, 1, uint(n - 1), 1, 125, 2]
      bin([2, uint(n + 1), uint(9), 0, first, list.(n), uint(n), 1, 0, list.(n), 0])
    end

    defp shapes(n) do
      text = [uint(4 * n), String.duplicate("a", 4 * n)]
      list = [uint(4 * n), List.duplicate([125, 1], 4 * n)]
      far = div(3_500_000, n)

      [
        behind(n),
        into(n, 4, text, &(3 * (n - &1))),
        into(n, 8, list, &(3 * &1)),
        into(n, 8, list, &if(rem(&1, 2) == 0, do: &1, else: 4 * n - &1)),
        into(n, 1, uint(3_500_000), &(far * &1 - 1))
      ]
    end

    # the same without the loader: the document has something in it
    defp in_elixir(update) do
      {:ok, doc} =
        LocalDoc.apply_update(LocalDoc.new(), bin([1, 1, 5, 0, 8, 1, 1, ?z, 1, 125, 1, 0]))

      {:ok, doc} = LocalDoc.apply_update(doc, update)
      LocalDoc.encode_state_as_update!(doc, <<1, 5, 1>>)
    end

    # (what Elixir does with them is counted in apply_order_test.exs)
    @tag skip: not Native.enabled?()
    test "is soon left to Elixir" do
      for update <- shapes(8000) do
        assert :fallback = assert_quick(fn -> Update.load_into_empty(%Store{}, update) end)
      end
    end

    test "gives the same document in Rust and in Elixir" do
      for update <- shapes(100) do
        if Native.enabled?(),
          do: assert({:ok, _} = Update.load_into_empty(%Store{}, update))

        {:ok, doc} = load(update)
        assert LocalDoc.encode_state_as_update!(doc) == in_elixir(update)
      end
    end
  end

  @tag skip: not Native.enabled?()
  test "values in chunks are written as one list" do
    values = Enum.to_list(1..3000)

    for kind <- [:any, :json] do
      content = Content.encode({kind, values})
      {:ok, doc} = load(in_root(Content.ref({kind, nil}), content))
      s = doc.store
      it = Store.item(s, {1, 0})
      {left, right} = Content.split(itm(it, :content), 2500, 3000)
      chunks = Content.merge(left, right)
      assert elem(chunks, 0) in [:any_chunks, :json_chunks]
      chunky = %{s | items: %{s.items | {1, 0} => itm(it, content: chunks)}}

      for from <- [%{}, %{1 => 2600}], version <- [1, 2] do
        native = Update.native_specs(s, Update.client_specs(s, from))
        encode = &Native.encode_structs(&1.items, &1.index, native, {version, true})
        assert {:ok, bytes} = encode.(s)
        assert encode.(chunky) == {:ok, bytes}
      end
    end
  end

  test "loading keeps within the heap limit of the process" do
    big = :binary.copy(<<0>>, 5_000_000)
    map = LocalDoc.map("m")
    doc = LocalDoc.Map.set(LocalDoc.new(), map, "big", %Yex.Buffer{data: big})
    {:ok, update} = LocalDoc.encode_state_as_update(doc)

    task =
      Task.async(fn ->
        words = div(80_000_000, :erlang.system_info(:wordsize))
        Process.flag(:max_heap_size, %{size: words, kill: true, error_logger: false})
        {:ok, doc} = load(update)
        {:ok, %Yex.Buffer{data: data}} = LocalDoc.Map.fetch(doc, map, "big")
        byte_size(data)
      end)

    Process.unlink(task.pid)
    assert {:ok, 5_000_000} = Task.yield(task, 5_000) || Task.shutdown(task)
  end

  @tag skip: not Native.enabled?()
  test "many bytes written as JSON numbers leave the normal scheduler" do
    data = :binary.copy(<<0, 9, 10, 99, 100, 255>>, 500_000)
    embed = %{"b" => %Yex.Buffer{data: data}}
    s = LocalDoc.Text.insert_embed(LocalDoc.new(), LocalDoc.text("t"), 0, embed).store
    specs = Update.client_specs(s, %{})
    native = Update.native_specs(s, specs)
    assert Native.encode_structs_v1(s.items, s.index, native, true) == :dirty

    expected = bin(Update.encode_structs_elixir(s, specs))
    assert Native.encode_structs(s.items, s.index, native, {1, true}) == {:ok, expected}
  end

  test "short and long texts read the same" do
    text = LocalDoc.text("t")

    for n <- [0, 1, 31, 32, 33, 34, 100] do
      doc =
        Enum.reduce(1..n//1, LocalDoc.new(), fn i, doc ->
          doc = LocalDoc.Text.insert(doc, text, 0, <<?a + rem(i, 26)>> <> "é!")
          LocalDoc.Text.delete(doc, text, 0, 1)
        end)

      expected = if n > 0, do: String.duplicate("é!", n), else: ""
      assert LocalDoc.Text.to_string(doc, text) == expected
    end
  end
end
