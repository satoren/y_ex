defmodule Yex.ApplyOrderTest do
  use ExUnit.Case, async: true
  alias Yex.LocalDoc
  alias Yex.LocalDoc.{Array, Map, Text}

  # every transaction's update, from several clients editing concurrently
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
          LocalDoc.transaction_with_update(d, fn d ->
            n = Text.length(d, t)
            l = Array.length(d, a)

            case :rand.uniform(5) do
              1 -> Text.insert(d, t, :rand.uniform(n + 1) - 1, "ab")
              2 when n > 0 -> Text.delete(d, t, :rand.uniform(n) - 1, 1)
              3 -> Array.insert(d, a, :rand.uniform(l + 1) - 1, :rand.uniform(9))
              4 when l > 0 -> Array.delete(d, a, :rand.uniform(l) - 1, 1)
              _ -> Map.set(d, m, "k#{:rand.uniform(5)}", :rand.uniform(9))
            end
          end)

        # now and then a client catches up with everything so far
        d =
          if :rand.uniform(4) == 1,
            do:
              Enum.reduce(Enum.reverse(ups), d, fn u, d ->
                elem(LocalDoc.apply_update(d, u), 1)
              end),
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
end
