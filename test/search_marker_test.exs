defmodule Yex.Pure.SearchMarkerTest do
  # Text walks that start from a search marker must land exactly where a walk from
  # the branch start does: the same doc built with and without markers stays identical.
  use ExUnit.Case, async: true
  alias Yex.Pure.{Store, Text, Txn, Update}

  @bid {:root, "t"}

  defp new_store(client, kind) do
    s = Yex.LocalDoc.new(client_id: client).store
    s = %{s | offset_kind: kind}
    {s, _} = Store.get_or_create_root(s, "t", :text)
    s
  end

  defp txn(s, fun), do: s |> Txn.begin(nil, make_ref()) |> fun.() |> Txn.commit()

  defp remote(s, update) do
    {structs, ds, _} = Update.decode(update)

    s
    |> Txn.begin(nil, make_ref())
    |> Map.update!(:txn, &%{&1 | local: false})
    |> Update.apply(structs, ds)
    |> Txn.commit()
  end

  defp op(s, {:insert, f, str, attrs}) do
    len = Text.length(s, @bid)
    Text.insert(s, @bid, round(f * len), str, attrs)
  end

  defp op(s, {:embed, f}) do
    Text.insert_embed(s, @bid, round(f * Text.length(s, @bid)), {:any, %{"img" => 1}})
  end

  defp op(s, {:delete, f, n}) do
    len = Text.length(s, @bid)
    i = round(f * len)
    if i < len, do: Text.delete(s, @bid, i, min(n, len - i)), else: s
  end

  defp op(s, {:format, f, n, attrs}) do
    len = Text.length(s, @bid)
    i = round(f * len)
    if i < len, do: Text.format(s, @bid, i, min(n, len - i), attrs), else: s
  end

  defp random_op do
    f = :rand.uniform()

    case :rand.uniform(10) do
      n when n <= 4 ->
        {:insert, f, Enum.random(["ab", "x", "é", "😀z", "hello "]), nil}

      5 ->
        {:insert, f, "B", Enum.random([%{"bold" => true}, %{"i" => 1}, %{}])}

      6 ->
        {:embed, f}

      n when n <= 8 ->
        {:delete, f, :rand.uniform(4)}

      _ ->
        {:format, f, :rand.uniform(5),
         Enum.random([%{"bold" => true}, %{"bold" => nil}, %{"i" => 2}])}
    end
  end

  # Byte indexes inside a multi-byte character can be out of range for a delete
  # even without markers; such steps are skipped for both docs.
  defp both(a, b, other, ops) do
    b2 =
      try do
        txn(b, fn s -> Enum.reduce(ops, s, &op(%{&2 | marks: %{}}, &1)) end)
      rescue
        ArgumentError -> nil
      end

    if b2,
      do: {txn(a, fn s -> Enum.reduce(ops, s, &op(&2, &1)) end), b2, other},
      else: {a, b, other}
  end

  for kind <- [:bytes, :utf16] do
    test "random edits with and without markers agree (#{kind})" do
      for seed <- 1..40 do
        :rand.seed(:exsss, {seed, 7, 11})
        a = new_store(1, unquote(kind))
        b = new_store(1, unquote(kind))
        other = new_store(2, unquote(kind))

        {a, b, other} =
          Enum.reduce(1..200, {a, b, other}, fn step, {a, b, other} ->
            case :rand.uniform(12) do
              12 ->
                # a concurrent remote edit
                o = random_op()

                other =
                  try do
                    txn(%{other | marks: %{}}, &op(&1, o))
                  rescue
                    ArgumentError -> other
                  end

                u = Update.encode_state_as_update(other, %{})
                {remote(a, u), remote(b, u), other}

              11 ->
                # several edits in one transaction
                ops = for _ <- 1..5, do: random_op()
                both(a, b, other, ops)

              _ ->
                both(a, b, other, [random_op()])
            end
            |> then(fn {a, b, other} ->
              assert Text.to_delta_raw(a, @bid) == Text.to_delta_raw(b, @bid),
                     "seed #{seed} step #{step}"

              # `a` keeps a cached string across steps; it must follow every change
              {str, a} = Text.to_string_cached(a, @bid)
              assert str == Text.to_string(b, @bid), "string cache: seed #{seed} step #{step}"
              {a, b, other}
            end)
          end)

        assert Update.encode_state_as_update(a, %{}) == Update.encode_state_as_update(b, %{})
        _ = other
      end
    end
  end

  @abid {:root, "a"}

  defp new_array(client) do
    s = Yex.LocalDoc.new(client_id: client).store
    {s, _} = Store.get_or_create_root(s, "a", :array)
    s
  end

  defp aop(s, {:insert, f, vals}) do
    len = Yex.Pure.Types.list_length(s, @abid)
    Yex.Pure.Types.list_insert(s, @abid, round(f * len), Enum.map(vals, &{:any, &1}))
  end

  defp aop(s, {:delete, f, n}) do
    len = Yex.Pure.Types.list_length(s, @abid)
    i = round(f * len)
    if i < len, do: Yex.Pure.Types.list_delete(s, @abid, i, min(n, len - i)), else: s
  end

  defp random_aop do
    f = :rand.uniform()

    if :rand.uniform(10) <= 6,
      do: {:insert, f, Enum.take([1, "x", true, 2.5], :rand.uniform(4))},
      else: {:delete, f, :rand.uniform(4)}
  end

  test "random array edits with and without markers agree" do
    for seed <- 1..40 do
      :rand.seed(:exsss, {seed, 3, 5})
      a = new_array(1)
      b = new_array(1)
      other = new_array(2)

      {a, b, _} =
        Enum.reduce(1..200, {a, b, other}, fn step, {a, b, other} ->
          {a, b, other} =
            case :rand.uniform(12) do
              12 ->
                other = txn(%{other | marks: %{}}, &aop(&1, random_aop()))
                u = Update.encode_state_as_update(other, %{})
                {remote(a, u), remote(b, u), other}

              n ->
                ops = for _ <- 1..if(n == 11, do: 5, else: 1), do: random_aop()
                a = txn(a, fn s -> Enum.reduce(ops, s, &aop(&2, &1)) end)
                b = txn(b, fn s -> Enum.reduce(ops, s, &aop(%{&2 | marks: %{}}, &1)) end)
                {a, b, other}
            end

          len = Yex.Pure.Types.list_length(a, @abid)

          for i <- [0, div(len, 3), len - 1], i >= 0 and i < len do
            {ia, oa} = Yex.Pure.Types.list_get(a, @abid, i)
            {ib, ob} = Yex.Pure.Types.list_get(%{b | marks: %{}}, @abid, i)
            assert {elem(ia, 1), oa} == {elem(ib, 1), ob}, "seed #{seed} step #{step}"
          end

          {a, b, other}
        end)

      assert Update.encode_state_as_update(a, %{}) == Update.encode_state_as_update(b, %{})
    end
  end
end
