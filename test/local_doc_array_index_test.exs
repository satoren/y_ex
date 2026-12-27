defmodule Yex.LocalDocArrayIndexTest do
  use ExUnit.Case, async: true
  alias Yex.LocalDoc
  alias Yex.LocalDoc.Array
  doctest Yex.LocalDoc.Array.Index

  test "reads what fetch/3 reads, after random edits and remote updates" do
    list = LocalDoc.array("list")

    for seed <- 1..20 do
      :rand.seed(:exsss, {seed, 7, 11})

      doc =
        Enum.reduce(1..300, LocalDoc.new(client_id: 1), fn _, doc ->
          n = Array.length(doc, list)

          case :rand.uniform(6) do
            x when x <= 3 or n == 0 ->
              Array.insert(doc, list, :rand.uniform(n + 1) - 1, :rand.uniform(100))

            4 ->
              Array.insert_list(doc, list, :rand.uniform(n + 1) - 1, ["s", 1.5, %{"k" => [1]}])

            5 ->
              Array.insert(doc, list, :rand.uniform(n + 1) - 1, Yex.MapPrelim.from(%{"a" => 1}))

            _ ->
              i = :rand.uniform(n) - 1
              Array.delete(doc, list, i, min(:rand.uniform(4), n - i))
          end
        end)

      {:ok, update} = LocalDoc.encode_state_as_update(doc)
      {:ok, remote} = LocalDoc.apply_update(LocalDoc.new(client_id: 2), update)

      for d <- [doc, remote] do
        index = Array.index(d, list)
        n = Array.length(d, list)
        assert Array.Index.length(index) == n

        for i <- -n..(n + 1) do
          assert Array.fetch(index, i) == Array.fetch(d, list, i)
        end

        assert Array.get(index, n, :none) == :none
        assert Array.get(index, -n - 1) == nil
      end
    end
  end

  test "an empty or missing array" do
    index = Array.index(LocalDoc.new(), LocalDoc.array("none"))
    assert Array.Index.length(index) == 0
    assert Array.fetch(index, 0) == :error
    assert Array.fetch(index, -1) == :error
  end
end
