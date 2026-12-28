defmodule Yex.ClockIndexTest do
  # Yex.Pure.ClockIndex against a sorted list of the same clocks.
  use ExUnit.Case, async: true
  alias Yex.Pure.ClockIndex

  defp index(clocks), do: Enum.reduce(clocks, ClockIndex.new(), &ClockIndex.insert(&2, &1))

  # the starts fold_desc/4 visits
  defp visited(index, upper),
    do: index |> ClockIndex.fold_desc(upper, [], &{:cont, [&1 | &2]}) |> Enum.reverse()

  defp assert_same(index, clocks, queries) do
    sorted = Enum.sort(clocks)
    descending = Enum.reverse(sorted)
    assert ClockIndex.to_list(index) == sorted
    assert ClockIndex.min(index) == List.first(sorted)
    assert visited(index, nil) == descending

    for k <- queries do
      upto = Enum.drop_while(descending, &(&1 > k))
      assert {k, ClockIndex.floor(index, k)} == {k, List.first(upto)}
      assert {k, visited(index, k)} == {k, upto}
    end
  end

  test "random inserts and deletes, dense and sparse" do
    # (a bucket holds 64 clocks)
    for seed <- 1..30, range <- [50, 300, 20_000] do
      :rand.seed(:exsss, {seed, range, 3})

      Enum.reduce(1..150, {ClockIndex.new(), []}, fn step, {index, clocks} ->
        k = :rand.uniform(range) - 1

        {index, clocks} =
          cond do
            k in clocks ->
              {ClockIndex.delete(index, k), List.delete(clocks, k)}

            # more deletes in the second half, so that buckets become empty
            clocks != [] and :rand.uniform(150) < step ->
              gone = Enum.random(clocks)
              {ClockIndex.delete(index, gone), List.delete(clocks, gone)}

            true ->
              {ClockIndex.insert(index, k), [k | clocks]}
          end

        if rem(step, 10) == 0 do
          queries = for _ <- 1..10, do: :rand.uniform(range + 100) - 1
          assert_same(index, clocks, [0, k | queries])
        end

        {index, clocks}
      end)
    end
  end

  test "an empty index" do
    assert_same(ClockIndex.new(), [], [0, 63, 64, 1000])
  end

  test "around the edges of buckets, in any order of insertion" do
    clocks = [0, 63, 64, 127, 128, 640]

    for order <- [clocks, Enum.reverse(clocks), [64, 640, 0, 128, 127, 63]],
        do: assert_same(index(order), clocks, 0..700)
  end

  test "a start below the others of its bucket or between them" do
    assert_same(index([10, 30, 20, 5]), [5, 10, 20, 30], 0..70)
  end

  test "inserting a start twice keeps one" do
    for k <- [5, 10, 30], do: assert(ClockIndex.to_list(index([5, 10, 30, k])) == [5, 10, 30])
  end

  test "deleting what is not there changes nothing" do
    index = index([5, 200])
    for k <- [6, 100, 1000], do: assert(ClockIndex.delete(index, k) == index)
  end

  test "deleting every start leaves an empty index" do
    clocks = [0, 1, 64, 500]
    assert Enum.reduce(clocks, index(clocks), &ClockIndex.delete(&2, &1)) == ClockIndex.new()
  end

  test "fold_desc/4 stops where the function halts" do
    index = index([1, 2, 70, 71, 200])
    take = fn n -> &if(length(&2) == n - 1, do: {:halt, [&1 | &2]}, else: {:cont, [&1 | &2]}) end
    # inside a bucket, at the end of one and past the last start
    assert ClockIndex.fold_desc(index, nil, [], take.(2)) == [71, 200]
    assert ClockIndex.fold_desc(index, 199, [], take.(2)) == [70, 71]
    assert ClockIndex.fold_desc(index, 70, [], take.(9)) == [1, 2, 70]
  end
end
