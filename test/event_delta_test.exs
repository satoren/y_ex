defmodule Yex.Pure.EventDeltaTest do
  # Events look only at the range a transaction changed, which they find through search
  # markers. They must be what a walk over the whole list gives (`full_events`), and every
  # marker left behind must be where it says, with the formats it says.
  use ExUnit.Case, async: true
  import Yex.Pure.Item
  alias Yex.LocalDoc
  alias Yex.LocalDocEvents, as: Events
  alias Yex.Pure.{Store, Text, Update}

  defp new(client, kind, full?) do
    doc = LocalDoc.new(client_id: client)
    s = %{doc.store | offset_kind: kind}
    doc = %{doc | store: %{s | extra: Map.put(s.extra, :full_events, full?)}}
    {doc, _} = Events.observe(doc, LocalDoc.text("t"), :t)
    {doc, _} = Events.observe(doc, LocalDoc.array("a"), :a)
    {doc, _} = Events.observe_deep(doc, LocalDoc.array("a"), :deep)
    doc
  end

  defp op(doc, {:text, f, op}) do
    t = LocalDoc.text("t")
    len = LocalDoc.Text.length(doc, t)
    i = round(f * len)

    case op do
      {:insert, str} -> LocalDoc.Text.insert(doc, t, i, str)
      {:insert, str, attrs} -> LocalDoc.Text.insert(doc, t, i, str, attrs)
      {:delete, n} when i < len -> LocalDoc.Text.delete(doc, t, i, min(n, len - i))
      {:format, n, a} when i < len -> LocalDoc.Text.format(doc, t, i, min(n, len - i), a)
      {:delta, ops} -> LocalDoc.Text.apply_delta(doc, t, [%{retain: i} | ops])
      _ -> doc
    end
  end

  defp op(doc, {:array, f, op}) do
    a = LocalDoc.array("a")
    len = LocalDoc.Array.length(doc, a)
    i = round(f * len)

    case op do
      {:insert, vals} when is_list(vals) ->
        LocalDoc.Array.insert_list(doc, a, i, vals)

      {:insert, value} ->
        LocalDoc.Array.insert(doc, a, i, value)

      {:delete, n} when i < len ->
        LocalDoc.Array.delete(doc, a, i, min(n, len - i))

      {:nested, v} when i < len ->
        case LocalDoc.Array.fetch(doc, a, i) do
          {:ok, %LocalDoc.Map{} = m} -> LocalDoc.Map.set(doc, m, "k", v)
          {:ok, %LocalDoc.Array{} = l} -> LocalDoc.Array.insert(doc, l, 0, v)
          _ -> doc
        end

      _ ->
        doc
    end
  end

  defp nested, do: Enum.random([%Yex.MapPrelim{map: %{"k" => 0}}, %Yex.ArrayPrelim{list: [1]}])

  defp random_op do
    f = :rand.uniform()
    n = :rand.uniform(6)

    case :rand.uniform(14) do
      k when k <= 9 -> {:text, f, random_text_op(k, n)}
      10 -> {:array, f, {:insert, Enum.take([1, "x", true], n)}}
      11 -> {:array, f, {:insert, nested()}}
      12 -> {:array, f, {:delete, n}}
      _ -> {:array, f, {:nested, n}}
    end
  end

  defp random_text_op(k, _n) when k <= 3,
    do: {:insert, Enum.random(["ab", "x", "é", "😀z", "hello "])}

  defp random_text_op(4, _n), do: {:insert, "B", random_attrs()}
  defp random_text_op(k, n) when k <= 6, do: {:delete, n}
  defp random_text_op(k, n) when k <= 8, do: {:format, n, random_attrs()}

  defp random_text_op(_k, _n),
    do: {:delta, [%{insert: "D", attributes: random_attrs()}, %{retain: 2}, %{insert: "e"}]}

  defp random_attrs,
    do: Enum.random([%{"b" => true}, %{"b" => nil}, %{"i" => 1}, %{"b" => true, "i" => 2}])

  # nil when an offset fell inside a character so that the edit ran out of the text
  defp edit(doc, ops) do
    LocalDoc.transaction(doc, fn doc -> Enum.reduce(ops, doc, &op(&2, &1)) end)
  rescue
    ArgumentError -> nil
  end

  defp events(doc) do
    {doc, events} = Events.take_events(doc)
    {events, doc}
  end

  defp place(place, :text), do: place
  defp place({at, _live}, :array), do: {at, nil}

  defp check_markers(%{store: s}, info) do
    for {bid, kind} <- [{{:root, "t"}, :text}, {{:root, "a"}, :array}],
        marks = Store.marks_list(s, bid),
        marks != [] do
      places = places(s, Store.branch(s, bid).start, kind, 0, %{}, %{})

      for {index, id, attrs} <- marks, is_map_key(s.items, id) do
        assert {index, attrs} == place(places[id], kind),
               info <> ": marker at #{inspect(id)}"
      end
    end
  end

  defp places(_s, nil, _kind, _index, _attrs, acc), do: acc

  defp places(s, id, kind, index, attrs, acc) do
    it = Store.item(s, id)
    acc = Map.put(acc, id, {index, attrs})

    {index, attrs} =
      cond do
        itm(it, :deleted) ->
          {index, attrs}

        match?({:format, _, _}, itm(it, :content)) ->
          {:format, k, v} = itm(it, :content)
          {index, if(v == nil, do: Map.delete(attrs, k), else: Map.put(attrs, k, v))}

        kind == :text ->
          {index + Text.index_len(s, it), attrs}

        true ->
          {index + itm(it, :len), attrs}
      end

    places(s, itm(it, :right), kind, index, attrs, acc)
  end

  for kind <- [:bytes, :utf16] do
    test "the changed range gives the events of a full walk (#{kind})" do
      for seed <- 1..60 do
        :rand.seed(:exsss, {seed, 21, 4})
        a = new(1, unquote(kind), false)
        b = new(1, unquote(kind), true)
        other = LocalDoc.new(client_id: 2)
        other = %{other | store: %{other.store | offset_kind: unquote(kind)}}

        Enum.reduce(1..120, {a, b, other}, fn step, {a, b, other} ->
          ops = for _ <- 1..Enum.random([1, 1, 1, 4]), do: random_op()
          info = "seed #{seed} step #{step} #{inspect(ops)}"

          {a, b, other} =
            case :rand.uniform(10) do
              n when n <= 3 ->
                other = edit(other, ops) || other
                update = Update.encode_state_as_update(other.store, a.store.sv)
                {:ok, a} = LocalDoc.apply_update(a, update)
                {:ok, b} = LocalDoc.apply_update(b, update)
                {a, b, other}

              4 ->
                update = Update.encode_state_as_update(a.store, other.store.sv)
                {:ok, other} = LocalDoc.apply_update(other, update)
                {a, b, other}

              _ ->
                case {edit(a, ops), edit(b, ops)} do
                  {%{} = a, %{} = b} -> {a, b, other}
                  {nil, nil} -> {a, b, other}
                end
            end

          check_markers(a, info)
          check_markers(other, info)
          {ea, a} = events(a)
          {eb, b} = events(b)
          assert ea == eb, info
          {a, b, other}
        end)
      end
    end
  end
end
