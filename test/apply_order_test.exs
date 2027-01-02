defmodule Yex.ApplyOrderTest do
  use ExUnit.Case, async: true
  alias Yex.LocalDoc
  alias Yex.LocalDoc.{Array, Map, Text}

  # every transaction's update, from several clients editing concurrently
  defp edit(d, t, a, m) do
    n = Text.length(d, t)
    l = Array.length(d, a)

    case :rand.uniform(5) do
      1 -> Text.insert(d, t, :rand.uniform(n + 1) - 1, "ab")
      2 when n > 0 -> Text.delete(d, t, :rand.uniform(n) - 1, 1)
      3 -> Array.insert(d, a, :rand.uniform(l + 1) - 1, :rand.uniform(9))
      4 when l > 0 -> Array.delete(d, a, :rand.uniform(l) - 1, 1)
      _ -> Map.set(d, m, "k#{:rand.uniform(5)}", :rand.uniform(9))
    end
  end

  defp updates(seed) do
    :rand.seed(:exsss, {seed, 3, 5})
    t = LocalDoc.text("t")
    a = LocalDoc.array("a")
    m = LocalDoc.map("m")

    docs = for c <- 1..4, do: LocalDoc.new(client_id: c)

    {_docs, ups} =
      Enum.reduce(1..120, {docs, []}, fn _, {docs, ups} ->
        k = :rand.uniform(4) - 1
        d = Enum.at(docs, k)

        {d, u} =
          LocalDoc.transaction_with_update(d, &edit(&1, t, a, m))

        # now and then a client catches up with everything so far
        d =
          if :rand.uniform(4) == 1,
            do: ups |> Enum.reverse() |> Enum.reduce(d, &elem(LocalDoc.apply_update(&2, &1), 1)),
            else: d

        {List.replace_at(docs, k, d), if(u, do: [u | ups], else: ups)}
      end)

    Enum.reverse(ups)
  end

  defp view(d) do
    {Text.to_delta(d, LocalDoc.text("t")), Array.to_list(d, LocalDoc.array("a")),
     Map.to_map(d, LocalDoc.map("m")), LocalDoc.pending_update(d)}
  end

  defp apply_all(ups, client) do
    Enum.reduce(ups, LocalDoc.new(client_id: client), fn u, d ->
      {:ok, d} = LocalDoc.apply_update(d, u)
      d
    end)
  end

  test "updates applied in any order give the same document" do
    for seed <- 1..15 do
      ups = updates(seed)
      expected = apply_all(ups, 100)
      assert LocalDoc.pending_update(expected) == nil

      for {order, i} <- Enum.with_index([Enum.reverse(ups), Enum.shuffle(ups), Enum.shuffle(ups)]) do
        d = apply_all(order, 101 + i)
        assert view(d) == view(expected), "seed #{seed}, order #{i}"
        assert LocalDoc.encode_state_vector(d) == LocalDoc.encode_state_vector(expected)
        # the same structs, merged the same way
        assert LocalDoc.encode_state_as_update(d) == LocalDoc.encode_state_as_update(expected)
      end
    end
  end

  describe "an update in which every client builds on the next one" do
    # client 1 writes "x" into the root "a", client i puts an "x" behind that of client i - 1
    defp chain(n), do: <<uint(n)::binary, links(n)::binary, 1, first()::binary, 0>>
    defp first, do: <<1, 0, 4, 1, 1, "a", 1, "x">>

    defp links(n) do
      for i <- n..2//-1, into: <<>> do
        <<1, uint(i)::binary, 0, 0x84, uint(i - 1)::binary, 0, 1, "x">>
      end
    end

    defp uint(n), do: n |> Yex.Pure.Lib0.var_uint() |> IO.iodata_to_binary()

    # a document that takes updates in without the loader in Rust, which is for empty ones
    defp not_empty(), do: LocalDoc.Map.set(LocalDoc.new(), LocalDoc.map("other"), "x", 1)

    defp reductions(fun) do
      {:reductions, before} = Process.info(self(), :reductions)
      fun.()
      {:reductions, now} = Process.info(self(), :reductions)
      now - before
    end

    test "is taken in whole, also when the first struct comes last" do
      a = LocalDoc.text("a")
      doc = Text.insert(LocalDoc.new(), LocalDoc.text("t"), 0, "t")
      {:ok, whole} = LocalDoc.apply_update(doc, chain(300))
      assert Text.to_string(whole, a) == String.duplicate("x", 300)

      {:ok, waits} = LocalDoc.apply_update(doc, <<uint(299)::binary, links(300)::binary, 0>>)
      assert Text.to_string(waits, a) == ""
      {:ok, late} = LocalDoc.apply_update(waits, <<1, 1, first()::binary, 0>>)
      assert Text.to_string(late, a) == String.duplicate("x", 300)
      assert LocalDoc.encode_state_as_update(late) == LocalDoc.encode_state_as_update(whole)
    end

    test "costs in proportion to its size" do
      [small, large] =
        for n <- [500, 4000] do
          update = chain(n)
          reductions(fn -> {:ok, _} = LocalDoc.apply_update(not_empty(), update) end)
        end

      # 8 times the clients: 8 to 10 times the work, and 64 times it if it were quadratic
      assert large < 20 * small
    end
  end

  describe "an update in which many entries of one map key name no other" do
    # `count` entries with the values 1, 2, ... of `client`
    defp entries(client, count) do
      structs = for i <- 1..count, do: [0x28, 1, 1, "m", 1, "k", 1, 125, rem(i, 60)]
      IO.iodata_to_binary([uint(count), uint(client), 0, structs])
    end

    test "is read as Yjs reads it" do
      m = LocalDoc.map("m")
      {:ok, doc} = LocalDoc.apply_update(LocalDoc.new(), <<1, entries(1, 50)::binary, 0>>)
      assert LocalDoc.to_json(doc, m) == %{"k" => 1}

      # the entries of the higher client come behind all of the lower one
      {:ok, doc} = LocalDoc.apply_update(doc, <<1, entries(2, 40)::binary, 0>>)
      assert LocalDoc.to_json(doc, m) == %{"k" => 1}

      both = <<2, entries(2, 40)::binary, entries(1, 50)::binary, 0>>
      {:ok, at_once} = LocalDoc.apply_update(LocalDoc.new(), both)
      assert LocalDoc.encode_state_as_update(at_once) == LocalDoc.encode_state_as_update(doc)
    end

    test "costs in proportion to its size" do
      [small, large] =
        for n <- [500, 4000] do
          update = <<1, entries(1, n)::binary, 0>>
          reductions(fn -> {:ok, _} = LocalDoc.apply_update(not_empty(), update) end)
        end

      assert large < 20 * small
    end
  end

  describe "an update whose structs go past many others to their place" do
    # `n` structs of client 1 in the list "a", and as many of client 9, whose first one
    # waits for the last of client 1
    defp behind(n) do
      struct = [0x08, 1, 1, "a", 1, 125]
      ones = for i <- 1..n, do: [struct, rem(i, 60)]
      nines = for i <- 1..n, do: [struct, rem(i, 50)]
      nines = [uint(n + 1), uint(9), 0, 0x88, 1, uint(n - 1), 1, 125, 63 | nines]
      IO.iodata_to_binary([2, nines, uint(n), 1, 0, ones, 0])
    end

    # a list of 4n values, and `n` values of client 2 behind places in it, by turns from
    # the front and from the back (`offsets`)
    defp into_list(n, offsets) do
      list = [0x08, 1, 1, "a", uint(4 * n), List.duplicate([125, 1], 4 * n)]
      into = for i <- offsets.(n), do: [0x88, 1, uint(i), 1, 125, 2]
      IO.iodata_to_binary([2, uint(n), 2, 0, into, 1, 1, 0, list, 0])
    end

    defp from_the_back(n), do: for(i <- n..1//-1, do: 3 * i)
    defp from_both(n), do: for(i <- 1..n, do: if(rem(i, 2) == 0, do: i, else: 4 * n - i))

    test "is read as Yjs reads it" do
      {:ok, doc} = LocalDoc.apply_update(LocalDoc.new(), behind(40))

      # the last ones first, and what client 9 put behind the last one of client 1 there
      assert LocalDoc.to_json(doc, LocalDoc.array("a")) ==
               [40, 63] ++ Enum.to_list(39..1//-1) ++ Enum.to_list(40..1//-1)
    end

    test "costs in proportion to its size" do
      for shape <- [
            &behind/1,
            &into_list(&1, fn n -> from_the_back(n) end),
            &into_list(&1, fn n -> from_both(n) end)
          ] do
        [small, large] =
          for n <- [1000, 8000] do
            update = shape.(n)
            reductions(fn -> {:ok, _} = LocalDoc.apply_update(not_empty(), update) end)
          end

        assert large < 20 * small
      end
    end

    # structs of one to three values in the list "a", `{clock, bytes}`, each at a random
    # place among those of the clients so far (`clocks`: how many values each has)
    defp anywhere(client, count, clocks) do
      {structs, clock} =
        Enum.map_reduce(1..count, 0, fn i, clock ->
          clocks = if clock > 0, do: Elixir.Map.put(clocks, client, clock), else: clocks
          len = :rand.uniform(3)
          # the first one waits for all of the other client
          origin = if i == 1 and clocks != %{}, do: last(clocks), else: unit(clocks, 80)
          right = unit(clocks, 30)
          {{clock, struct(origin, right, len)}, clock + len}
        end)

      {structs, Elixir.Map.put(clocks, client, clock)}
    end

    defp last(clocks), do: clocks |> Enum.at(0) |> then(fn {client, len} -> {client, len - 1} end)

    defp unit(clocks, percent) do
      if clocks != %{} and :rand.uniform(100) <= percent do
        {client, len} = Enum.random(clocks)
        # often one of the first ones, which makes for many at one place
        {client, Enum.random([:rand.uniform(len), min(len, :rand.uniform(4))]) - 1}
      end
    end

    defp struct(origin, right, len) do
      info = 0x08 + if(origin, do: 0x80, else: 0) + if(right, do: 0x40, else: 0)

      ids =
        for {client, clock} <- Enum.filter([origin, right], & &1), do: [uint(client), uint(clock)]

      parent = if ids == [], do: [1, 1, "a"], else: []
      [info, ids, parent, len, for(_ <- 1..len, do: [125, :rand.uniform(60)])]
    end

    defp update(clients) do
      parts =
        for {client, [{clock, _} | _] = structs} <- clients,
            do: [
              uint(length(structs)),
              uint(client),
              uint(clock),
              Enum.map(structs, &elem(&1, 1))
            ]

      IO.iodata_to_binary([length(clients), parts, 0])
    end

    test "gives the same document as its structs one by one" do
      for seed <- 1..6 do
        :rand.seed(:exsss, {seed, 7, 1})
        {ones, clocks} = anywhere(1, 400, %{})
        {nines, _} = anywhere(9, 400, clocks)

        for doc <- [LocalDoc.new(), not_empty()] do
          {:ok, at_once} = LocalDoc.apply_update(doc, update([{9, nines}, {1, ones}]))

          one_by_one =
            for(
              {client, structs} <- [{1, ones}, {9, nines}],
              struct <- structs,
              do: {client, struct}
            )
            |> Enum.reduce(doc, fn {client, struct}, doc ->
              {:ok, doc} = LocalDoc.apply_update(doc, update([{client, [struct]}]))
              doc
            end)

          assert LocalDoc.pending_update(at_once) == nil
          a = LocalDoc.array("a")
          assert Array.to_list(at_once, a) == Array.to_list(one_by_one, a)

          assert LocalDoc.encode_state_as_update!(at_once) ==
                   LocalDoc.encode_state_as_update!(one_by_one)
        end
      end
    end
  end
end
