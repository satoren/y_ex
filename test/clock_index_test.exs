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
    # (a bucket holds 32 clocks, and one of the next levels 32 times as many)
    for seed <- 1..30, range <- [50, 300, 20_000, 2 ** 53] do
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
    clocks = [0, 31, 32, 63, 64, 640, 1023, 1024, 32_767, 32_768]
    queries = Enum.concat([0..1100, 32_700..32_800, [2 ** 53]])

    for order <- [
          clocks,
          Enum.reverse(clocks),
          [64, 32_768, 640, 0, 1023, 32_767, 31, 1024, 63, 32]
        ],
        do: assert_same(index(order), clocks, queries)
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

  test "many starts at once are the same as one by one" do
    :rand.seed(:exsss, {1, 2, 3})

    for range <- [100, 3_000, 2 ** 40], _ <- 1..20 do
      clocks = Enum.uniq(for _ <- 1..200, do: :rand.uniform(range) - 1) |> Enum.sort(:desc)
      assert ClockIndex.append(ClockIndex.new(), clocks) == index(clocks)
      gone = Enum.filter(clocks, fn _ -> :rand.uniform(3) > 1 end)
      left = ClockIndex.delete_all(index(clocks), gone)
      assert ClockIndex.to_list(left) == Enum.sort(clocks -- gone)
      assert ClockIndex.delete_all(left, clocks -- gone) == ClockIndex.new()
    end
  end

  test "a start that is next to others takes no memory of its own" do
    dense = 0..3_199 |> Enum.reverse() |> then(&ClockIndex.append(ClockIndex.new(), &1))
    assert :erts_debug.size(dense) < 600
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
