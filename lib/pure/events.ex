defmodule Yex.Pure.Events do
  @moduledoc false
  # Builds shared type events at commit (port of Yjs YEvent / YTextEvent) and delivers
  # them to observe / observe_deep subscribers.
  import Yex.Pure.Item
  alias Yex.Pure.{Store, Types, Text, Content, Ref}

  def emit(%{subs: subs} = s) when map_size(subs) == 0, do: s

  def emit(%{txn: t} = s) do
    observers = Enum.filter(s.subs, fn {_, sub} -> sub.kind in [:observe, :observe_deep] end)

    if observers == [] or map_size(t.changed) == 0 do
      s
    else
      do_emit(s, t, Enum.sort_by(observers, &elem(&1, 0)))
    end
  end

  defp do_emit(s, t, observers) do
    changed =
      t.changed
      |> Enum.filter(fn {bid, _} -> alive?(s, bid) end)

    shallow = Enum.filter(observers, fn {_, sub} -> sub.kind == :observe end)
    deep = Enum.filter(observers, fn {_, sub} -> sub.kind == :observe_deep end)

    # shallow observers
    Enum.each(changed, fn {bid, keys} ->
      Enum.each(shallow, fn {_, sub} ->
        if sub.target == bid do
          ev = build_event(s, t, sub.doc, bid, keys, bid)
          send(sub.pid, {:observe_event, sub.ref, ev, t.origin, sub.metadata})
        end
      end)
    end)

    # deep observers: every changed type notifies all its ancestors (including itself)
    if deep != [] do
      by_target =
        Enum.reduce(changed, %{}, fn {bid, keys}, acc ->
          ancestors(s, bid)
          |> Enum.reduce(acc, fn anc, acc ->
            Map.update(acc, anc, [{bid, keys}], &[{bid, keys} | &1])
          end)
        end)

      Enum.each(deep, fn {_, sub} ->
        case Map.get(by_target, sub.target) do
          nil ->
            :ok

          entries ->
            if alive?(s, sub.target) do
              events =
                entries
                |> Enum.map(fn {bid, keys} ->
                  build_event(s, t, sub.doc, bid, keys, sub.target)
                end)
                |> Enum.sort_by(fn ev -> length(ev.path) end)

              send(sub.pid, {:observe_deep_event, sub.ref, events, t.origin, sub.metadata})
            end
        end
      end)
    end

    s
  end

  def alive?(_s, {:root, _}), do: true

  def alive?(s, {:item, id} = bid) do
    Store.branch(s, bid) != nil and match?(itm(deleted: false), Store.get_item(s, id))
  end

  defp ancestors(s, bid) do
    case bid do
      {:root, _} ->
        [bid]

      {:item, id} ->
        case Store.get_item(s, id) do
          itm(parent: p) when p != nil -> [bid | ancestors(s, p)]
          _ -> [bid]
        end
    end
  end

  # path from `from` (ancestor) to `bid`
  def path(s, from, bid), do: path(s, from, bid, [])

  defp path(_s, from, from, acc), do: acc
  defp path(_s, _from, {:root, _}, acc), do: acc

  defp path(s, from, {:item, id}, acc) do
    it = Store.item(s, id)

    seg =
      if itm(it, :parent_sub) != nil do
        itm(it, :parent_sub)
      else
        index_of(s, itm(it, :parent), id)
      end

    path(s, from, itm(it, :parent), [seg | acc])
  end

  defp index_of(s, parent, id) do
    b = Store.branch(s, parent)
    count_until(s, b.start, id, 0)
  end

  defp count_until(_s, nil, _id, acc), do: acc
  defp count_until(_s, id, id, acc), do: acc

  defp count_until(s, cur, id, acc) do
    it = Store.item(s, cur)
    acc = if not itm(it, :deleted) and Store.countable?(it), do: acc + itm(it, :len), else: acc
    count_until(s, itm(it, :right), id, acc)
  end

  # ------------------------------------------------------------------ event construction

  defp build_event(s, t, doc, bid, keys, current_target) do
    b = Store.branch(s, bid)
    target = Types.out_type(s, doc, bid)
    p = path(s, current_target, bid)
    key_set = keys |> MapSet.delete(nil)

    case b.kind do
      :text ->
        %Yex.TextEvent{path: p, target: target, delta: text_delta(s, t, doc, bid)}

      :array ->
        %Yex.ArrayEvent{path: p, target: target, change: list_delta(s, t, doc, bid)}

      :map ->
        %Yex.MapEvent{path: p, target: target, keys: map_keys(s, t, doc, bid, key_set)}

      :xml_text ->
        %Yex.XmlTextEvent{
          path: p,
          target: target,
          delta: text_delta(s, t, doc, bid),
          keys: map_keys(s, t, doc, bid, key_set)
        }

      k when k in [:xml_element, :xml_fragment] ->
        %Yex.XmlEvent{
          path: p,
          target: target,
          delta: list_delta(s, t, doc, bid),
          keys: map_keys(s, t, doc, bid, key_set)
        }

      _ ->
        %Yex.ArrayEvent{path: p, target: target, change: list_delta(s, t, doc, bid)}
    end
  end

  defp adds?(t, itm(id: {c, k})), do: k >= Map.get(t.before_state, c, 0)
  defp deletes?(t, itm(id: id)), do: Store.ds_contains?(t.ds, id)

  # Yjs YEvent.changes.delta
  def list_delta(s, t, doc, bid) do
    b = Store.branch(s, bid)

    {ops, last} = list_walk(s, t, doc, b.start, [], nil)

    ops =
      case last do
        nil -> ops
        %{retain: _} -> ops
        op -> [op | ops]
      end

    ops |> Enum.reverse() |> Enum.map(&finish_op/1)
  end

  defp finish_op(%{insert: l} = op), do: %{op | insert: Enum.reverse(l)}
  defp finish_op(op), do: op

  defp list_walk(_s, _t, _doc, nil, ops, last), do: {ops, last}

  defp list_walk(s, t, doc, id, ops, last) do
    it = Store.item(s, id)

    {ops, last} =
      cond do
        itm(it, :deleted) ->
          if deletes?(t, it) and not adds?(t, it) do
            case last do
              %{delete: n} -> {ops, %{delete: n + itm(it, :len)}}
              _ -> {push(ops, last), %{delete: itm(it, :len)}}
            end
          else
            {ops, last}
          end

        not Store.countable?(it) ->
          {ops, last}

        adds?(t, it) ->
          values = item_values(s, doc, it)

          case last do
            %{insert: l} -> {ops, %{insert: Enum.reverse(values) ++ l}}
            _ -> {push(ops, last), %{insert: Enum.reverse(values)}}
          end

        true ->
          case last do
            %{retain: n} -> {ops, %{retain: n + itm(it, :len)}}
            _ -> {push(ops, last), %{retain: itm(it, :len)}}
          end
      end

    list_walk(s, t, doc, itm(it, :right), ops, last)
  end

  defp push(ops, nil), do: ops
  defp push(ops, op), do: [op | ops]

  defp item_values(s, doc, it) do
    case itm(it, :content) do
      {:type, _, _} -> [Types.out_value(s, doc, it)]
      {:doc, _, _} -> [Types.out_value(s, doc, it)]
      c -> c |> Content.values() |> Enum.map(&Types.out_any/1)
    end
  end

  # Yjs YEvent.keys
  def map_keys(s, t, doc, bid, keys) do
    b = Store.branch(s, bid)

    Enum.reduce(keys, %{}, fn key, acc ->
      case Map.get(b.map, key) do
        nil ->
          acc

        id ->
          it = Store.item(s, id)

          change =
            if adds?(t, it) do
              prev = first_non_added_left(s, t, itm(it, :left))

              if deletes?(t, it) do
                if prev != nil and deletes?(t, prev),
                  do: %{action: :delete, old_value: last_value(s, doc, prev)},
                  else: nil
              else
                if prev != nil and deletes?(t, prev),
                  do: %{
                    action: :update,
                    old_value: last_value(s, doc, prev),
                    new_value: last_value(s, doc, it)
                  },
                  else: %{action: :add, new_value: last_value(s, doc, it)}
              end
            else
              if deletes?(t, it),
                do: %{action: :delete, old_value: last_value(s, doc, it)},
                else: nil
            end

          if change, do: Map.put(acc, key, change), else: acc
      end
    end)
  end

  defp first_non_added_left(_s, _t, nil), do: nil

  defp first_non_added_left(s, t, id) do
    it = Store.item(s, id)
    if adds?(t, it), do: first_non_added_left(s, t, itm(it, :left)), else: it
  end

  defp last_value(s, doc, it) do
    case itm(it, :content) do
      {:deleted} -> nil
      {:gc} -> nil
      _ -> Types.item_value(s, doc, it)
    end
  end

  # Yjs YTextEvent.delta
  def text_delta(s, t, doc, bid) do
    b = Store.branch(s, bid)

    st = %{
      action: nil,
      insert: [],
      insert_embed: nil,
      retain: 0,
      delete: 0,
      attrs: %{},
      cur: %{},
      old: %{},
      delta: []
    }

    st = text_walk(s, t, doc, b.start, st)
    st = add_op(s, st)

    st.delta
    |> Enum.drop_while(fn op ->
      Map.has_key?(op, :retain) and not Map.has_key?(op, :attributes)
    end)
    |> Enum.reverse()
  end

  defp text_walk(_s, _t, _doc, nil, st), do: st

  defp text_walk(s, t, doc, id, st) do
    it = Store.item(s, id)

    st =
      case itm(it, :content) do
        c when elem(c, 0) in [:type, :embed] ->
          cond do
            adds?(t, it) ->
              if not deletes?(t, it) do
                st = add_op(s, st)
                st = %{st | action: :insert, insert_embed: {:v, item_values(s, doc, it) |> hd()}}
                add_op(s, st)
              else
                st
              end

            deletes?(t, it) ->
              st = if st.action != :delete, do: %{add_op(s, st) | action: :delete}, else: st
              %{st | delete: st.delete + 1}

            not itm(it, :deleted) ->
              st = if st.action != :retain, do: %{add_op(s, st) | action: :retain}, else: st
              %{st | retain: st.retain + 1}

            true ->
              st
          end

        {:string, u} ->
          cond do
            adds?(t, it) ->
              if not deletes?(t, it) do
                st = if st.action != :insert, do: %{add_op(s, st) | action: :insert}, else: st
                %{st | insert: [u | st.insert]}
              else
                st
              end

            deletes?(t, it) ->
              st = if st.action != :delete, do: %{add_op(s, st) | action: :delete}, else: st
              %{st | delete: st.delete + Text.index_len(s, it)}

            not itm(it, :deleted) ->
              st = if st.action != :retain, do: %{add_op(s, st) | action: :retain}, else: st
              %{st | retain: st.retain + Text.index_len(s, it)}

            true ->
              st
          end

        {:format, key, value} ->
          st =
            cond do
              adds?(t, it) ->
                if not deletes?(t, it) do
                  cur = Map.get(st.cur, key)

                  if cur != value do
                    st = if st.action == :retain, do: add_op(s, st), else: st

                    if value == Map.get(st.old, key),
                      do: %{st | attrs: Map.delete(st.attrs, key)},
                      else: %{st | attrs: Map.put(st.attrs, key, value)}
                  else
                    st
                  end
                else
                  st
                end

              deletes?(t, it) ->
                st = %{st | old: Map.put(st.old, key, value)}
                cur = Map.get(st.cur, key)

                if cur != value do
                  st = if st.action == :retain, do: add_op(s, st), else: st
                  %{st | attrs: Map.put(st.attrs, key, cur)}
                else
                  st
                end

              not itm(it, :deleted) ->
                st = %{st | old: Map.put(st.old, key, value)}

                case Map.fetch(st.attrs, key) do
                  {:ok, attr} when attr != value ->
                    st = if st.action == :retain, do: add_op(s, st), else: st

                    if value == nil,
                      do: %{st | attrs: Map.delete(st.attrs, key)},
                      else: %{st | attrs: Map.put(st.attrs, key, value)}

                  _ ->
                    st
                end

              true ->
                st
            end

          if not itm(it, :deleted) do
            st = if st.action == :insert, do: add_op(s, st), else: st
            cur = if value == nil, do: Map.delete(st.cur, key), else: Map.put(st.cur, key, value)
            %{st | cur: cur}
          else
            st
          end

        _ ->
          st
      end

    text_walk(s, t, doc, itm(it, :right), st)
  end

  defp add_op(_s, %{action: nil} = st), do: st

  defp add_op(_s, st) do
    op =
      case st.action do
        :delete ->
          if st.delete > 0, do: %{delete: st.delete}

        :insert ->
          ins =
            case st.insert_embed do
              {:v, v} -> v
              nil -> st.insert |> Enum.reverse() |> IO.iodata_to_binary() |> Content.to_utf8()
            end

          if st.insert_embed != nil or ins != "" do
            attrs =
              st.cur
              |> Enum.reject(fn {_, v} -> v == nil end)
              |> Map.new(fn {k, v} -> {k, Types.out_any(v)} end)

            if attrs == %{}, do: %{insert: ins}, else: %{insert: ins, attributes: attrs}
          end

        :retain ->
          if st.retain > 0 do
            if st.attrs == %{},
              do: %{retain: st.retain},
              else: %{
                retain: st.retain,
                attributes: Map.new(st.attrs, fn {k, v} -> {k, Types.out_any(v)} end)
              }
          end
      end

    st =
      case st.action do
        :delete -> %{st | delete: 0}
        :insert -> %{st | insert: [], insert_embed: nil}
        :retain -> %{st | retain: 0}
      end

    st = if op, do: %{st | delta: [op | st.delta]}, else: st
    %{st | action: nil}
  end

  _ = Ref
end
