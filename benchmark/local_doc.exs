# Yex.LocalDoc (pure backend, no processes): the scenarios of pure_vs_nif.exs that
# it covers, under the same names so the numbers line up.
#   mix run benchmark/local_doc.exs   (Benchee, same output and settings as pure_vs_nif.exs)
defmodule LocalDocBench do
  alias Yex.LocalDoc, as: L

  def run do
    text = L.text("t")
    array = L.array("a")
    map = L.map("m")

    none = fn -> nil end
    new = fn -> L.new() end

    :rand.seed(:exsss, {1, 2, 3})
    ops = for i <- 1..5_000, do: {:rand.uniform(), :rand.uniform(1_000_000), i}

    random_edits = fn d ->
      {d, _} =
        Enum.reduce(ops, {d, 0}, fn {p, r, _}, {d, len} ->
          if p < 0.7 or len < 10,
            do: {L.Text.insert(d, text, rem(r, len + 1), "abc"), len + 3},
            else: {L.Text.delete(d, text, rem(r, len - 5), 3), len - 3}
        end)

      d
    end

    # The large doc is built once; every sample loads it from this update.
    {:ok, big_update} =
      new.()
      |> random_edits.()
      |> L.Array.insert_list(array, 0, Enum.to_list(1..2_000))
      |> L.transaction(fn d ->
        Enum.reduce(1..1_000, d, fn i, d -> L.Map.set(d, map, "k#{i}", i) end)
      end)
      |> L.encode_state_as_update()

    big_doc = fn ->
      {:ok, d} = L.apply_update(new.(), big_update)
      d
    end

    measure("text: 1,000 appends (1 call each)", 7, new, fn d ->
      Enum.reduce(1..1_000, d, fn i, d -> L.Text.insert(d, text, i - 1, "x") end)
    end)

    measure("text: 1,000 appends in 1 transaction", 7, new, fn d ->
      L.transaction(d, fn d ->
        Enum.reduce(1..1_000, d, fn i, d -> L.Text.insert(d, text, i - 1, "x") end)
      end)
    end)

    measure("text: 5,000 random insert/delete", 3, new, random_edits)

    measure("array: insert_list 10,000", 7, new, fn d ->
      L.Array.insert_list(d, array, 0, Enum.to_list(1..10_000))
    end)

    measure("array: 1,000 push", 7, new, fn d ->
      Enum.reduce(1..1_000, d, &L.Array.push(&2, array, &1))
    end)

    measure("map: 1,000 set", 7, new, fn d ->
      Enum.reduce(1..1_000, d, &L.Map.set(&2, map, "k#{&1}", &1))
    end)

    measure("encode_state_as_update (large doc)", 7, big_doc, fn d ->
      L.encode_state_as_update(d)
    end)

    measure(
      "apply_update v1 (large doc, into empty)",
      7,
      fn ->
        {:ok, u} = L.encode_state_as_update(big_doc.())
        u
      end,
      fn u -> L.apply_update(L.new(), u) end
    )

    measure("encode_state_as_update_v2 (large doc)", 7, big_doc, fn d ->
      L.encode_state_as_update(d, nil, :v2)
    end)

    measure(
      "apply_update v2 (large doc, into empty)",
      7,
      fn ->
        {:ok, u} = L.encode_state_as_update(big_doc.(), nil, :v2)
        u
      end,
      fn u -> L.apply_update(L.new(), u, :v2) end
    )

    measure("read: Text.to_string x100 (large doc)", 7, big_doc, fn d ->
      for _ <- 1..100, do: L.Text.to_string(d, text)
    end)

    measure("read: Map.to_map + Array.to_list x100", 7, big_doc, fn d ->
      for _ <- 1..100, do: {L.Map.to_map(d, map), L.Array.to_list(d, array)}
    end)

    measure(
      "sync: 2 docs x 500 edits each, exchange every 10",
      3,
      fn -> {L.new(client_id: 1), L.new(client_id: 2)} end,
      fn {d1, d2} ->
        Enum.reduce(1..500, {d1, d2}, fn i, {d1, d2} ->
          d1 = L.Text.insert(d1, text, 0, "a")
          d2 = L.Text.insert(d2, text, 0, "b")

          if rem(i, 10) == 0 do
            {:ok, sv2} = L.encode_state_vector(d2)
            {:ok, u1} = L.encode_state_as_update(d1, sv2)
            {:ok, d2} = L.apply_update(d2, u1)
            {:ok, sv1} = L.encode_state_vector(d1)
            {:ok, u2} = L.encode_state_as_update(d2, sv1)
            {:ok, d1} = L.apply_update(d1, u2)
            {d1, d2}
          else
            {d1, d2}
          end
        end)
      end
    )

    measure("Doc.new x1,000", 7, none, fn _ -> for _ <- 1..1_000, do: L.new() end)

    synced_pair = fn ->
      d1 = big_doc.()
      {:ok, full} = L.encode_state_as_update(d1)
      {:ok, d2} = L.apply_update(L.new(), full)
      {d1, d2}
    end

    measure("sync: encode_state_vector (large doc) x100", 7, big_doc, fn d ->
      for _ <- 1..100, do: L.encode_state_vector(d)
    end)

    measure("sync: diff update after 1 edit (large doc) x100", 7, synced_pair, fn {d1, d2} ->
      Enum.reduce(1..100, {d1, d2}, fn i, {d1, d2} ->
        d1 = L.Text.insert(d1, text, i, "z")
        {:ok, sv2} = L.encode_state_vector(d2)
        {:ok, u} = L.encode_state_as_update(d1, sv2)
        {:ok, d2} = L.apply_update(d2, u)
        {d1, d2}
      end)
    end)

    measure(
      "sync: apply 100 small remote updates (large doc)",
      7,
      fn ->
        {d1, d2} = synced_pair.()

        {_, us} =
          Enum.reduce(1..100, {d1, []}, fn i, {d1, us} ->
            {:ok, sv} = L.encode_state_vector(d1)
            d1 = L.Text.insert(d1, text, i * 7, "q")
            {:ok, u} = L.encode_state_as_update(d1, sv)
            {d1, [u | us]}
          end)

        {d2, Enum.reverse(us)}
      end,
      fn {d2, us} -> Enum.reduce(us, d2, fn u, d -> elem(L.apply_update(d, u), 1) end) end
    )

    run_jobs()
  end

  # Each call adds a Benchee job and run_jobs/0 runs them all. The setup runs before
  # every sample, outside the measured time, followed by a garbage collection so that
  # its garbage is not collected during the sample. Processes that the setup or the
  # sample started (documents) are killed after it, as samples run one after another
  # in the same process.
  defp measure(name, _runs, setup, fun) do
    job =
      {fn input -> fun.(input) end,
       before_each: fn _ ->
         Process.put(:bench_procs, MapSet.new(Process.list()))
         input = setup.()
         :erlang.garbage_collect()
         input
       end,
       after_each: fn _ ->
         before = Process.get(:bench_procs)

         for pid <- Process.list(),
             pid != self(),
             not MapSet.member?(before, pid),
             do: Process.exit(pid, :kill)
       end}

    Process.put(:bench_jobs, [{name, job} | Process.get(:bench_jobs, [])])
  end

  # Prints "name<TAB>median_us<TAB>std_dev_percent<TAB>samples" lines, in order.
  defp run_jobs do
    jobs = Process.get(:bench_jobs, []) |> Enum.reverse()
    warmup = String.to_integer(System.get_env("BENCH_WARMUP", "1"))
    time = String.to_integer(System.get_env("BENCH_TIME", "5"))

    suite =
      Benchee.run(Elixir.Map.new(jobs),
        warmup: warmup,
        time: time,
        formatters: [],
        print: [fast_warning: false, configuration: false, benchmarking: false]
      )

    by_name = Elixir.Map.new(suite.scenarios, &{&1.name, &1.run_time_data.statistics})

    for {name, _} <- jobs do
      st = by_name[name]

      IO.puts(
        "#{name}\t#{round(st.median / 1000)}\t#{Float.round(st.std_dev_ratio * 100, 1)}\t#{st.sample_size}"
      )
    end
  end
end

LocalDocBench.run()
