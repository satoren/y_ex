defmodule Yex.RevertTest do
  # LocalDoc.revert(current, old, new) undoes the change from old to new in a later state:
  # what an undo manager that captured exactly that change gives.
  use ExUnit.Case, async: true
  alias Yex.{LocalDoc, LocalDocUndo}

  @t LocalDoc.text("t")
  @a LocalDoc.array("a")
  @m LocalDoc.map("m")

  defp op(doc, {:text, f, op}) do
    len = LocalDoc.Text.length(doc, @t)
    i = round(f * len)

    case op do
      {:insert, str} -> LocalDoc.Text.insert(doc, @t, i, str)
      {:insert, str, attrs} -> LocalDoc.Text.insert(doc, @t, i, str, attrs)
      {:delete, n} when i < len -> LocalDoc.Text.delete(doc, @t, i, min(n, len - i))
      {:format, n, a} when i < len -> LocalDoc.Text.format(doc, @t, i, min(n, len - i), a)
      _ -> doc
    end
  end

  defp op(doc, {:array, f, op}) do
    len = LocalDoc.Array.length(doc, @a)
    i = round(f * len)

    case op do
      {:insert, vals} when is_list(vals) ->
        LocalDoc.Array.insert_list(doc, @a, i, vals)

      {:insert, value} ->
        LocalDoc.Array.insert(doc, @a, i, value)

      {:delete, n} when i < len ->
        LocalDoc.Array.delete(doc, @a, i, min(n, len - i))

      {:nested, v} when i < len ->
        case LocalDoc.Array.fetch(doc, @a, i) do
          {:ok, %LocalDoc.Map{} = m} -> LocalDoc.Map.set(doc, m, "k", v)
          {:ok, %LocalDoc.Array{} = l} -> LocalDoc.Array.insert(doc, l, 0, v)
          _ -> doc
        end

      _ ->
        doc
    end
  end

  defp op(doc, {:map, key, :delete}), do: LocalDoc.Map.delete(doc, @m, key)
  defp op(doc, {:map, key, value}), do: LocalDoc.Map.set(doc, @m, key, value)

  defp random_op do
    f = :rand.uniform()
    n = :rand.uniform(6)

    case :rand.uniform(15) do
      k when k <= 7 -> {:text, f, random_text_op(k, n)}
      8 -> {:array, f, {:insert, Enum.take(["s", "x", true], n)}}
      9 -> {:array, f, {:insert, nested()}}
      10 -> {:array, f, {:delete, n}}
      11 -> {:array, f, {:nested, "v#{n}"}}
      12 -> {:map, random_key(), :delete}
      13 -> {:map, random_key(), nested()}
      _ -> {:map, random_key(), "v#{n}"}
    end
  end

  defp random_key, do: Enum.random(["x", "y", "z"])

  defp random_text_op(k, _n) when k <= 3,
    do: {:insert, Enum.random(["ab", "x", "é", "😀z", "hello "])}

  defp random_text_op(4, _n), do: {:insert, "B", random_attrs()}
  defp random_text_op(7, n), do: {:format, n, random_attrs()}
  defp random_text_op(_k, n), do: {:delete, n}

  defp random_attrs,
    do: Enum.random([%{"b" => true}, %{"b" => nil}, %{"i" => 1}, %{"b" => true, "i" => 2}])

  defp nested,
    do: Enum.random([%Yex.MapPrelim{map: %{"k" => "0"}}, %Yex.ArrayPrelim{list: ["1"]}])

  defp edit(doc, ops, origin) do
    LocalDoc.transaction(doc, origin, fn doc -> Enum.reduce(ops, doc, &op(&2, &1)) end)
  rescue
    # an offset that fell inside a character
    ArgumentError -> nil
  end

  defp edits(doc, origin, n) do
    Enum.reduce(1..n//1, doc, fn _, doc ->
      edit(doc, for(_ <- 1..:rand.uniform(3), do: random_op()), origin) || doc
    end)
  end

  defp sync(to, from) do
    {:ok, u} = LocalDoc.encode_state_as_update(from, LocalDoc.encode_state_vector(to))
    {:ok, to} = LocalDoc.apply_update(to, u)
    to
  end

  defp state(doc) do
    {LocalDoc.Text.to_delta(doc, @t), LocalDoc.to_json(doc, @a), LocalDoc.to_json(doc, @m)}
  end

  for kind <- [:bytes, :utf16], gc <- [true, false] do
    test "revert is what an undo manager gives (#{kind}, gc #{gc})" do
      for seed <- 1..String.to_integer(System.get_env("SEEDS", "30")) do
        :rand.seed(:exsss, {seed, 3, 5})

        [d1, d2] =
          for c <- [1, 2] do
            d = LocalDoc.new(client_id: c, offset_kind: unquote(kind))
            if unquote(gc), do: d, else: %{d | store: %{d.store | skip_gc: true}}
          end

        # some history both sides have
        d1 = edits(d1, :other, 4)
        d2 = d2 |> sync(d1) |> edits(:other, 3)
        d1 = sync(d1, d2)

        opts = %Yex.UndoManager.Options{tracked_origins: [:me], capture_timeout: 1_000_000}
        {d1, um} = LocalDocUndo.new(d1, @t, opts)
        d1 = d1 |> LocalDocUndo.expand_scope(um, @a) |> LocalDocUndo.expand_scope(um, @m)

        old = d1
        new = edits(d1, :me, :rand.uniform(3))

        # what others did meanwhile, and maybe more of our own untracked edits after
        current =
          new |> sync(edits(d2, :other, :rand.uniform(3))) |> edits(:other, :rand.uniform(2) - 1)

        {undone, u?} = LocalDocUndo.undo(current, um)
        {reverted, r?} = LocalDoc.revert(current, old, new, :me)
        info = "seed #{seed}"
        assert state(reverted) == state(undone), info
        if u?, do: assert(r?, info)

        # reverting the revert is a redo
        {redone, _} = LocalDocUndo.redo(undone, um)
        {again, _} = LocalDoc.revert(reverted, current, reverted, :me)
        assert state(again) == state(redone), "redo " <> info

        # both reach the other side the same way
        assert state(sync(d2, reverted)) == state(sync(d2, undone)), info
      end
    end
  end
end
