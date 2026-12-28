defmodule Yex.ChangesTest do
  # LocalDoc.changes/3, changes_deep/3 and diff/2 compare two states of a document. For a
  # step made of one transaction they must give the events that observing reported for
  # it, and the update must bring a copy of the old state to the new one.
  use ExUnit.Case, async: true
  alias Yex.LocalDoc
  alias Yex.LocalDocEvents, as: Events

  @t LocalDoc.text("t")
  @a LocalDoc.array("a")
  @m LocalDoc.map("m")

  defp new(client, kind) do
    doc = LocalDoc.new(client_id: client, offset_kind: kind)
    {doc, _} = Events.observe(doc, @t, :t)
    {doc, _} = Events.observe(doc, @a, :a)
    {doc, _} = Events.observe(doc, @m, :m)
    {doc, _} = Events.observe_deep(doc, @a, :a_deep)
    {doc, _} = Events.observe_deep(doc, @m, :m_deep)
    {doc, _} = Events.observe_deep(doc, @t, :t_deep)
    doc
  end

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

  defp edit(doc, ops) do
    LocalDoc.transaction(doc, fn doc -> Enum.reduce(ops, doc, &op(&2, &1)) end)
  rescue
    # an offset that fell inside a character
    ArgumentError -> nil
  end

  @types [t: @t, a: @a, m: @m]

  defp check(old, new, events, info) do
    for {tag, type} <- @types do
      expected = for {^tag, e, _} <- events, do: e
      assert List.wrap(LocalDoc.changes(old, new, type)) == expected, "#{tag} #{info}"

      deep = :"#{tag}_deep"
      expected = for {^deep, e, _} <- events, do: e
      got = LocalDoc.changes_deep(old, new, type)
      assert if(got, do: [got], else: []) == expected, "#{deep} #{info}"
    end

    assert Yex.Pure.Changes.deleted_since(old.store, new.store) ==
             Yex.Pure.Changes.deleted_since_full(old.store, new.store),
           info

    check_diff(old, new, info)
  end

  # the update brings a copy of old to new
  defp check_diff(old, new, info) do
    case LocalDoc.diff(old, new) do
      nil ->
        assert LocalDoc.encode_state_vector(old) ==
                 LocalDoc.encode_state_vector(new)

      update ->
        {:ok, full} = LocalDoc.encode_state_as_update(old)
        {:ok, copy} = LocalDoc.apply_update(LocalDoc.new(), full)
        {:ok, copy} = LocalDoc.apply_update(copy, update)
        # (a utf16 offset inside an emoji breaks it into two U+FFFD in the document that
        # split it, but not in one that gets the update: leave those texts out)
        for {_, type} <- @types,
            json = LocalDoc.to_json(new, type),
            not (is_binary(json) and String.contains?(json, "\uFFFD")),
            do: assert(LocalDoc.to_json(copy, type) == json, info)

        assert LocalDoc.encode_state_vector(copy) == LocalDoc.encode_state_vector(new)
    end
  end

  defp take(doc) do
    {doc, events} = Events.take_events(doc)
    {doc, events}
  end

  for kind <- [:bytes, :utf16], gc <- [true, false] do
    test "changes match the events of each step (#{kind}, gc #{gc})" do
      for seed <- 1..String.to_integer(System.get_env("SEEDS", "12")) do
        :rand.seed(:exsss, {seed, 7, 11})

        docs =
          for c <- [1, 2, 3_000_000_001] do
            d = new(c, unquote(kind))
            if unquote(gc), do: d, else: %{d | store: %{d.store | skip_gc: true}}
          end

        Enum.reduce(1..40, docs, fn step, docs ->
          k = :rand.uniform(3) - 1
          old = Enum.at(docs, k)

          new =
            if :rand.uniform(4) == 1 do
              # what another document did since: a remote update of one or more transactions
              other = Enum.at(docs, rem(k + 1, 3))
              sv = LocalDoc.encode_state_vector(old)
              {:ok, u} = LocalDoc.encode_state_as_update(other, sv)
              {:ok, d} = LocalDoc.apply_update(old, u)

              # the formats that a remote change made redundant are removed after the
              # observers ran, in a transaction of its own: leave that one out here
              quiet = put_in(old.store.extra[:no_format_cleanup], true)
              {:ok, seen} = LocalDoc.apply_update(quiet, u)
              {d, seen}
            else
              edit(old, for(_ <- 1..:rand.uniform(4), do: random_op()))
            end

          case new do
            nil ->
              docs

            {new, seen} ->
              {seen, events} = take(seen)
              {new, _} = take(new)

              check(
                old,
                %{seen | store: %{seen.store | extra: old.store.extra}},
                events,
                "seed #{seed} step #{step}"
              )

              check_diff(old, new, "seed #{seed} step #{step}")
              List.replace_at(docs, k, new)

            new ->
              {new, events} = take(new)
              check(old, new, events, "seed #{seed} step #{step}")
              List.replace_at(docs, k, new)
          end
        end)
      end
    end
  end
end
