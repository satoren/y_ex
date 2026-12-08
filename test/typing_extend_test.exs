defmodule Yex.Pure.TypingExtendTest do
  # Typing onto one's own last struct extends it in place; the store must end up
  # exactly as when a new struct is integrated and merged at commit.
  use ExUnit.Case, async: true
  alias Yex.Pure.{Store, Text, Txn, Update}

  @bid {:root, "t"}

  defp new_store(client, kind, extend) do
    s = Yex.LocalDoc.new(client_id: client).store
    s = %{s | offset_kind: kind, extra: if(extend, do: %{}, else: %{no_extend: true})}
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

  defp op(s, {:type, str}) do
    # keep typing at the end of the last insert most of the time
    i = min(Map.get(s.extra, :cursor, 0), Text.length(s, @bid))
    s = Text.insert(s, @bid, i, str)
    %{s | extra: Map.put(s.extra, :cursor, i + Text.str_len(s, Yex.Pure.Content.internal(str)))}
  end

  defp op(s, {:jump, f}),
    do: %{s | extra: Map.put(s.extra, :cursor, round(f * Text.length(s, @bid)))}

  defp op(s, {:delete, f, n}) do
    len = Text.length(s, @bid)
    i = round(f * len)
    if i < len, do: Text.delete(s, @bid, i, min(n, len - i)), else: s
  end

  defp op(s, {:bold, f, n}) do
    len = Text.length(s, @bid)
    i = round(f * len)
    if i < len, do: Text.format(s, @bid, i, min(n, len - i), %{"b" => true}), else: s
  end

  defp random_op do
    case :rand.uniform(10) do
      n when n <= 6 -> {:type, Enum.random(["a", "bc", "é", "😀", "x y"])}
      7 -> {:jump, :rand.uniform()}
      8 -> {:delete, :rand.uniform(), :rand.uniform(3)}
      9 -> {:bold, :rand.uniform(), :rand.uniform(4)}
      10 -> {:type, "z"}
    end
  end

  defp same!(a, b, msg) do
    if a.items != b.items do
      diff =
        for {k, v} <- a.items,
            b.items[k] != v,
            do:
              {k, Map.take(v, [:content, :len, :ulen]),
               Map.take(b.items[k] || %{}, [:content, :len, :ulen])}

      IO.inspect({msg, diff, Map.keys(b.items) -- Map.keys(a.items)}, limit: :infinity)
    end

    assert a.items == b.items, msg
    assert a.sv == b.sv, msg
    assert Map.keys(a.index) == Map.keys(b.index), msg

    for {c, idx} <- a.index,
        do:
          assert(Yex.Pure.ClockIndex.to_list(idx) == Yex.Pure.ClockIndex.to_list(b.index[c]), msg)

    assert Map.delete(a.branches[@bid], :marks) == Map.delete(b.branches[@bid], :marks), msg
  end

  for kind <- [:bytes, :utf16] do
    test "typing with and without the extend path gives the same store (#{kind})" do
      for seed <- 1..30 do
        :rand.seed(:exsss, {seed, 1, 2})
        a = new_store(1, unquote(kind), true)
        b = new_store(1, unquote(kind), false)
        other = new_store(2, unquote(kind), false)

        Enum.reduce(1..150, {a, b, other}, fn step, {a, b, other} ->
          {a, b, other} =
            case :rand.uniform(15) do
              15 ->
                other = txn(other, &op(&1, {:type, "R"}))
                u = Update.encode_state_as_update(other, %{})
                {remote(a, u), remote(b, u), other}

              n ->
                ops = for _ <- 1..if(n == 14, do: 6, else: 1), do: random_op()
                f = fn s -> Enum.reduce(ops, s, &op(&2, &1)) end

                # byte indexes inside a character can make a delete fail in both: skip those
                case (try do
                        txn(b, f)
                      rescue
                        ArgumentError -> nil
                      end) do
                  nil -> {a, b, other}
                  b2 -> {txn(a, f), b2, other}
                end
            end

          same!(a, b, "seed #{seed} step #{step}")
          {a, b, other}
        end)
      end
    end
  end
end
