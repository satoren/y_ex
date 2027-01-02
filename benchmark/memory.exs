# What a Yex.LocalDoc takes in memory once it is loaded or edited: the heap of a process that
# holds nothing else, and the binaries that it keeps alive outside of the heap.
#   mix run benchmark/memory.exs
defmodule MemoryBench do
  alias Yex.LocalDoc, as: L

  def run do
    :rand.seed(:exsss, {1, 2, 3})
    text = L.text("t")

    edits = edits(L.new(client_id: 2_000_000_001), text, 20_000)
    {:ok, edited} = L.encode_state_as_update(edits)
    {:ok, edited_v2} = L.encode_state_as_update(edits, nil, :v2)
    {:ok, paragraphs} = L.encode_state_as_update(paragraphs())
    {:ok, maps} = L.encode_state_as_update(maps())
    {:ok, long} = L.encode_state_as_update(L.Text.insert(L.new(), text, 0, prose(200_000)))
    keystrokes = keystrokes(text, 5_000)

    measure("text, random edits (v1)", fn -> load([edited], :v1) end)
    measure("text, random edits (v2)", fn -> load([edited_v2], :v2) end)
    measure("paragraphs of an editor", fn -> load([paragraphs], :v1) end)
    measure("array of maps", fn -> load([maps], :v1) end)
    measure("one long text", fn -> load([long], :v1) end)
    measure("keystrokes of two clients", fn -> load(keystrokes, :v1) end)
    measure("long text, cut down to 1%", fn -> cut_down(text, prose(200_000)) end)
    measure("text, random edits (local)", fn -> edits(L.new(), text, 5_000) end)
  end

  defp load(updates, version) do
    Enum.reduce(updates, L.new(), fn update, doc ->
      # (each from a message of its own, as a socket delivers them)
      {:ok, doc} = L.apply_update(doc, :binary.copy(update), version)
      doc
    end)
  end

  defp cut_down(text, prose) do
    L.new()
    |> L.Text.insert(text, 0, prose)
    |> L.Text.delete(text, 1_000, 99_000)
    |> L.Text.delete(text, 2_000, 99_000)
  end

  defp prose(n), do: for(_ <- 1..n, into: "", do: <<Enum.random(~c"abcdefghij klmno")>>)

  defp edits(doc, text, n) do
    L.transaction(doc, fn doc ->
      {doc, _} =
        Enum.reduce(1..n, {doc, 0}, fn _, {doc, len} ->
          if :rand.uniform() < 0.7 or len < 10,
            do: {L.Text.insert(doc, text, :rand.uniform(len + 1) - 1, "abc"), len + 3},
            else: {L.Text.delete(doc, text, :rand.uniform(len - 5), 3), len - 3}
        end)

      doc
    end)
  end

  defp paragraphs do
    root = L.xml_fragment("x")

    L.transaction(L.new(), fn doc ->
      Enum.reduce(1..2_000, doc, fn i, doc ->
        body = Yex.XmlTextPrelim.from(prose(80))
        L.XmlFragment.insert(doc, root, i - 1, Yex.XmlElementPrelim.new("paragraph", [body]))
      end)
    end)
  end

  defp maps do
    array = L.array("a")

    L.transaction(L.new(), fn doc ->
      Enum.reduce(1..2_000, doc, fn i, doc ->
        L.Array.push(
          doc,
          array,
          Yex.MapPrelim.from(%{"id" => i, "title" => prose(20), "done" => false})
        )
      end)
    end)
  end

  # the updates of two people who type at the same time, each in a place of their own
  defp keystrokes(text, n) do
    doc = L.Text.insert(L.new(client_id: 2_000_000_001), text, 0, "--")
    {:ok, first} = L.encode_state_as_update(doc)
    {:ok, other} = L.apply_update(L.new(client_id: 2_000_000_002), first)

    {_, _, updates} =
      Enum.reduce(1..n, {doc, other, [first]}, fn i, {a, b, updates} ->
        {a, ua} = type(a, text, i - 1)
        {b, ub} = type(b, text, i + 1)
        {a, b, [ub, ua | updates]}
      end)

    Enum.reverse(updates)
  end

  defp type(doc, text, at) do
    sv = L.encode_state_vector(doc)
    doc = L.Text.insert(doc, text, at, "x")
    {:ok, update} = L.encode_state_as_update(doc, sv)
    {doc, update}
  end

  defp measure(name, fun) do
    {time, doc} = :timer.tc(fun)
    # (with what is shared counted once, as it is in the heap of the process that made it)
    heap = :erts_debug.size(doc) * :erlang.system_info(:wordsize)

    # a process that gets the document alone, and so has no binaries but the ones it keeps
    sizes =
      Task.await(
        Task.async(fn ->
          receive do: ({:doc, doc} -> kept_by(doc))
        end)
        |> tap(&send(&1.pid, {:doc, doc})),
        :infinity
      )

    binaries = Enum.sum(sizes)

    IO.puts(
      String.pad_trailing(name, 30) <>
        "heap #{kb(heap)}  binaries #{kb(binaries)} (#{length(sizes)})  " <>
        "total #{kb(heap + binaries)}  #{div(time, 1000)} ms"
    )
  end

  defp kept_by(doc) do
    :erlang.garbage_collect()
    {:binary, list} = Process.info(self(), :binary)
    # (used after the collection, so that it is still there)
    true = is_struct(doc)
    list |> Enum.uniq_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1))
  end

  defp kb(bytes), do: String.pad_leading("#{div(bytes, 1024)} KB", 9)
end

MemoryBench.run()
