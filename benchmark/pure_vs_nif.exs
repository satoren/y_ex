# Pure Elixir backend vs Rust NIF: run the same script on each checkout with `mix run benchmark/pure_vs_nif.exs`.
# Same script for both backends. Prints "name<TAB>median_us" lines.
defmodule PureVsNifBench do
  alias Yex.{Doc, Text, Array, Map}

  def run do
    none = fn -> nil end

    new_text = fn ->
      d = Doc.new()
      {d, Doc.get_text(d, "t")}
    end

    :rand.seed(:exsss, {1, 2, 3})
    ops = for i <- 1..5_000, do: {:rand.uniform(), :rand.uniform(1_000_000), i}

    random_edits = fn {d, t} ->
      Enum.reduce(ops, 0, fn {p, r, _}, len ->
        if p < 0.7 or len < 10 do
          Text.insert(t, rem(r, len + 1), "abc")
          len + 3
        else
          Text.delete(t, rem(r, len - 5), 3)
          len - 3
        end
      end)

      d
    end

    # The large doc is built once; every sample loads it from this update.
    {:ok, big_update} =
      (fn ->
         {d, t} = new_text.()
         random_edits.({d, t})
         a = Doc.get_array(d, "a")
         Array.insert_list(a, 0, Enum.to_list(1..2_000))
         m = Doc.get_map(d, "m")
         Doc.transaction(d, fn -> for i <- 1..1_000, do: Map.set(m, "k#{i}", i) end)
         Yex.encode_state_as_update(d)
       end).()

    big_doc = fn ->
      d = Doc.new()
      :ok = Yex.apply_update(d, big_update)
      d
    end

    measure("text: 1,000 appends (1 call each)", 7, new_text, fn {_d, t} ->
      for i <- 1..1_000, do: Text.insert(t, i - 1, "x")
    end)

    measure("text: 1,000 appends in 1 transaction", 7, new_text, fn {d, t} ->
      Doc.transaction(d, fn -> for i <- 1..1_000, do: Text.insert(t, i - 1, "x") end)
    end)

    measure("text: 5,000 random insert/delete", 3, new_text, random_edits)

    measure("array: insert_list 10,000", 7, fn -> Doc.get_array(Doc.new(), "a") end, fn a ->
      Array.insert_list(a, 0, Enum.to_list(1..10_000))
    end)

    measure("array: 1,000 push", 7, fn -> Doc.get_array(Doc.new(), "a") end, fn a ->
      for i <- 1..1_000, do: Array.push(a, i)
    end)

    measure("map: 1,000 set", 7, fn -> Doc.get_map(Doc.new(), "m") end, fn m ->
      for i <- 1..1_000, do: Map.set(m, "k#{i}", i)
    end)

    measure("encode_state_as_update (large doc)", 7, big_doc, fn d ->
      Yex.encode_state_as_update(d)
    end)

    measure("encode_state_as_update_v2 (large doc)", 7, big_doc, fn d ->
      Yex.encode_state_as_update_v2(d)
    end)

    measure(
      "apply_update v1 (large doc, into empty)",
      7,
      fn ->
        {:ok, u} = Yex.encode_state_as_update(big_doc.())
        {Doc.new(), u}
      end,
      fn {d, u} -> Yex.apply_update(d, u) end
    )

    measure(
      "apply_update v2 (large doc, into empty)",
      7,
      fn ->
        {:ok, u} = Yex.encode_state_as_update_v2(big_doc.())
        {Doc.new(), u}
      end,
      fn {d, u} -> Yex.apply_update_v2(d, u) end
    )

    measure("read: Text.to_string x100 (large doc)", 7, big_doc, fn d ->
      t = Doc.get_text(d, "t")
      for _ <- 1..100, do: Text.to_string(t)
    end)

    measure("read: Map.to_map + Array.to_list x100", 7, big_doc, fn d ->
      m = Doc.get_map(d, "m")
      a = Doc.get_array(d, "a")
      for _ <- 1..100, do: {Map.to_map(m), Array.to_list(a)}
    end)

    measure(
      "sync: 2 docs x 500 edits each, exchange every 10",
      3,
      fn ->
        [{d1, t1}, {d2, t2}] =
          for id <- [1, 2] do
            d = Doc.with_options(%Doc.Options{client_id: id})
            {d, Doc.get_text(d, "t")}
          end

        {d1, t1, d2, t2}
      end,
      fn {d1, t1, d2, t2} ->
        for i <- 1..500 do
          Text.insert(t1, 0, "a")
          Text.insert(t2, 0, "b")

          if rem(i, 10) == 0 do
            {:ok, sv2} = Yex.encode_state_vector(d2)
            {:ok, u1} = Yex.encode_state_as_update(d1, sv2)
            Yex.apply_update(d2, u1)
            {:ok, sv1} = Yex.encode_state_vector(d1)
            {:ok, u2} = Yex.encode_state_as_update(d2, sv1)
            Yex.apply_update(d1, u2)
          end
        end
      end
    )

    measure("Doc.new x1,000", 7, none, fn _ -> for _ <- 1..1_000, do: Doc.new() end)

    # --- sync-oriented scenarios on a large document ---
    synced_pair = fn ->
      d1 = big_doc.()
      {:ok, full} = Yex.encode_state_as_update(d1)
      d2 = Doc.new()
      :ok = Yex.apply_update(d2, full)
      {d1, d2}
    end

    measure("sync: encode_state_vector (large doc) x100", 7, big_doc, fn d ->
      for _ <- 1..100, do: Yex.encode_state_vector(d)
    end)

    measure("sync: diff update after 1 edit (large doc) x100", 7, synced_pair, fn {d1, d2} ->
      t1 = Doc.get_text(d1, "t")

      for i <- 1..100 do
        Text.insert(t1, i, "z")
        {:ok, sv2} = Yex.encode_state_vector(d2)
        {:ok, u} = Yex.encode_state_as_update(d1, sv2)
        :ok = Yex.apply_update(d2, u)
      end
    end)

    measure(
      "sync: apply 100 small remote updates (large doc)",
      7,
      fn ->
        {d1, d2} = synced_pair.()
        t1 = Doc.get_text(d1, "t")

        us =
          for i <- 1..100 do
            {:ok, sv} = Yex.encode_state_vector(d1)
            Text.insert(t1, i * 7, "q")
            {:ok, u} = Yex.encode_state_as_update(d1, sv)
            u
          end

        {d2, us}
      end,
      fn {d2, us} -> for u <- us, do: :ok = Yex.apply_update(d2, u) end
    )
  end

  # Every sample runs in a process of its own, collected after the setup. In one shared
  # process the garbage collector would also be timed copying whatever earlier samples and
  # the setup left on the heap, which hits `LocalDoc` hardest as its document lives there.
  defp measure(name, runs, setup, fun) do
    sample(setup, fun)
    times = for _ <- 1..runs, do: sample(setup, fun)
    IO.puts("#{name}\t#{times |> Enum.sort() |> Enum.at(div(runs, 2))}")
  end

  defp sample(setup, fun) do
    fn ->
      st = setup.()
      :erlang.garbage_collect()
      {t, _} = :timer.tc(fun, [st])
      t
    end
    |> Task.async()
    |> Task.await(:infinity)
  end
end

PureVsNifBench.run()
