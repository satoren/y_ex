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
          reductions(fn -> {:ok, _} = LocalDoc.apply_update(LocalDoc.new(), update) end)
        end

      # 8 times the clients: 8 to 10 times the work, and 64 times it if it were quadratic
      assert large < 20 * small
    end
  end
end
