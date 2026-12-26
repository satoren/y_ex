defmodule Yex.Pure.Sticky do
  @moduledoc false
  # Port of yrs StickyIndex (Yjs RelativePosition). A sticky index is
  # {scope, assoc} with scope {:relative, id} | {:nested, id} | {:root, name}.

  import Yex.Pure.Item
  alias Yex.Pure.{Content, Lib0, Store, Text, UpdateV2}

  # ------------------------------------------------------------------ creation

  def at(s, bid, index, assoc) do
    if assoc == :before and index == 0 do
      {from_branch(bid), assoc}
    else
      index = if assoc == :before, do: index - 1, else: index
      len = Text.length(s, bid)
      b = Store.branch(s, bid)

      cond do
        index > len ->
          nil

        b == nil or b.start == nil ->
          {from_branch(bid), assoc}

        true ->
          case forward(s, b.start, index) do
            :error ->
              nil

            {:end, last} ->
              if assoc == :before,
                do: {{:relative, Store.last_id(Store.item(s, last))}, assoc},
                else: {from_branch(bid), assoc}

            {:at, id, rel} ->
              it = Store.item(s, id)
              {c, k} = id

              off =
                case itm(it, :content) do
                  {:string, u} when s.offset_kind != :utf16 ->
                    # :before stepped one byte back, which may land inside a multi-byte
                    # character: snap to its start, like yrs
                    Content.utf16_offset_for_bytes(u, char_start(u, rel))

                  _ ->
                    rel
                end

              {{:relative, {c, k + off}}, assoc}
          end
      end
    end
  end

  @doc "The start of the UTF-8 character holding byte `rel` of `u`."
  def char_start(u, rel) when rel > 0 and rel < byte_size(u) do
    case :binary.at(u, rel) do
      b when Bitwise.band(b, 0xC0) == 0x80 -> char_start(u, rel - 1)
      _ -> rel
    end
  end

  def char_start(_u, rel), do: rel

  @doc "Id of the countable unit at `index` (yrs quote boundary), or nil when out of range."
  def id_at(s, bid, index) do
    b = Store.branch(s, bid)

    with true <- b != nil and b.start != nil and index >= 0,
         {:at, id, rel} <- forward(s, b.start, index) do
      it = Store.item(s, id)
      {c, k} = id

      off =
        case itm(it, :content) do
          {:string, u} when s.offset_kind != :utf16 -> Content.utf16_offset_for_bytes(u, rel)
          _ -> rel
        end

      {c, k + off}
    else
      _ -> nil
    end
  end

  defp from_branch({:root, name}), do: {:root, name}
  defp from_branch({:item, id}), do: {:nested, id}

  defp forward(s, id, rem) do
    it = Store.item(s, id)
    visible = not itm(it, :deleted) and Store.countable?(it)

    cond do
      visible and rem > 0 ->
        l = Text.index_len(s, it)
        if l > rem, do: {:at, id, rem}, else: advance(s, it, rem - l)

      visible ->
        {:at, id, 0}

      true ->
        advance(s, it, rem)
    end
  end

  defp advance(s, it, rem) do
    case itm(it, :right) do
      nil -> if rem > 0, do: :error, else: {:end, itm(it, :id)}
      r -> forward(s, r, rem)
    end
  end

  # ------------------------------------------------------------------ resolution

  @doc "Returns {:ok, %{index, assoc}} or :error."
  def get_offset(s, {scope, assoc}) do
    case scope do
      {:relative, {c, k} = id} ->
        if Store.get_state(s, c) <= k do
          :error
        else
          case follow_redone(s, id) do
            nil ->
              # yrs's undo manager keeps what it tracks in the document: a position in a
              # deleted type then still resolves, to its start
              case kept(s, id) do
                itm(parent: {:item, _}) -> {:ok, %{index: 0, assoc: assoc}}
                _ -> :error
              end

            {it, start} ->
              case itm(it, :parent) do
                {_, _} = pbid ->
                  if Store.branch(s, pbid) == nil do
                    :error
                  else
                    parent_deleted =
                      case pbid do
                        {:item, pid} -> itm(Store.item(s, pid), :deleted)
                        _ -> false
                      end

                    index =
                      if parent_deleted do
                        0
                      else
                        base =
                          if itm(it, :deleted) or not Store.countable?(it) do
                            0
                          else
                            st = if assoc == :after, do: start, else: start + 1

                            case itm(it, :content) do
                              {:string, u} -> units_to_index(s, u, st)
                              _ -> st
                            end
                          end

                        base + left_len(s, itm(it, :left), 0)
                      end

                    {:ok, %{index: index, assoc: assoc}}
                  end

                _ ->
                  :error
              end
          end
        end

      {:nested, {c, k} = id} ->
        if Store.get_state(s, c) <= k do
          :error
        else
          case follow_redone(s, id) do
            {itm(content: {:type, _, _}, id: tid), _} ->
              bid = {:item, tid}
              index = if assoc == :after, do: Text.length(s, bid), else: 0
              {:ok, %{index: index, assoc: assoc}}

            _ ->
              # (as above) a deleted type that an undo manager keeps: it is empty
              case kept(s, id) do
                itm(content: {:type, _, _}) -> {:ok, %{index: 0, assoc: assoc}}
                _ -> :error
              end
          end
        end

      {:root, name} ->
        bid = {:root, name}

        case Store.branch(s, bid) do
          nil ->
            :error

          _ ->
            {:ok, %{index: if(assoc == :after, do: Text.length(s, bid), else: 0), assoc: assoc}}
        end
    end
  end

  defp units_to_index(%{offset_kind: :utf16}, _u, n), do: n

  defp units_to_index(_s, u, n) do
    Content.bytes_for_units(u, n)
  end

  defp left_len(_s, nil, acc), do: acc

  defp left_len(s, id, acc) do
    it = Store.item(s, id)

    acc =
      if not itm(it, :deleted) and Store.countable?(it),
        do: acc + Text.index_len(s, it),
        else: acc

    left_len(s, itm(it, :left), acc)
  end

  # the struct holding `id` as an undo manager saved it (Yex.Pure.Undo), or nil
  defp kept(s, {c, k}) do
    s
    |> Yex.Pure.Undo.managers()
    |> Map.values()
    |> Enum.flat_map(fn um -> um.undo ++ um.redo end)
    |> Enum.find_value(fn item ->
      Enum.find_value(item.saved.items, fn
        {{^c, sk}, it} -> if sk <= k and k < sk + itm(it, :len), do: it
        _ -> nil
      end)
    end)
  end

  # {item, offset within the item} following redone links, or nil for gc'd structs
  defp follow_redone(s, {_c, k} = id) do
    case Store.find_start(s, id) do
      nil ->
        nil

      {_, sk} = start ->
        it = Store.item(s, start)

        cond do
          itm(it, :content) == {:gc} ->
            nil

          Store.redone(s, it) != nil ->
            follow_redone(s, (fn {rc, rk} -> {rc, rk + (k - sk)} end).(Store.redone(s, it)))

          true ->
            {it, k - sk}
        end
    end
  end

  # ------------------------------------------------------------------ codecs

  def encode_v1({scope, assoc}) do
    IO.iodata_to_binary([scope_bytes(scope), assoc_bytes(assoc)])
  end

  def encode_v2({{:root, name}, assoc}), do: UpdateV2.frame([1, assoc_bytes(assoc)], [name])
  def encode_v2({scope, assoc}), do: UpdateV2.frame([scope_bytes(scope), assoc_bytes(assoc)])

  defp scope_bytes({:relative, {c, k}}), do: [0, Lib0.var_uint(c), Lib0.var_uint(k)]
  defp scope_bytes({:nested, {c, k}}), do: [2, Lib0.var_uint(c), Lib0.var_uint(k)]
  defp scope_bytes({:root, name}), do: [1, Lib0.var_string(name)]

  defp assoc_bytes(:before), do: <<0x41>>
  defp assoc_bytes(:after), do: <<0>>

  @doc "The index a `%Yex.StickyIndex{}` holds."
  def from_struct!(%Yex.StickyIndex{reference: ref}) when is_binary(ref) do
    decode_v1(ref)
  catch
    _, _ -> raise ArgumentError, "argument error"
  end

  def from_struct!(_), do: :erlang.error({:invalid_struct, Yex.StickyIndex})

  def decode_v1(bin) do
    {tag, r} = Lib0.read_var_uint(bin)

    {scope, r} =
      case tag do
        0 -> read_id(r, :relative)
        2 -> read_id(r, :nested)
        1 -> (fn {n, r} -> {{:root, n}, r} end).(Lib0.read_var_string(r))
        _ -> throw(:unexpected_value)
      end

    {scope, read_assoc(r)}
  end

  def decode_v2(bin) do
    {r, d} = UpdateV2.unframe(bin)
    {tag, r} = Lib0.read_var_uint(r)

    {scope, r} =
      case tag do
        0 -> read_id(r, :relative)
        2 -> read_id(r, :nested)
        1 -> (fn {n, _d} -> {{:root, n}, r} end).(UpdateV2.next_string(d))
        _ -> throw(:unexpected_value)
      end

    {scope, read_assoc(r)}
  end

  defp read_id(r, kind) do
    {c, r} = Lib0.read_var_uint(r)
    {k, r} = Lib0.read_var_uint(r)
    {{kind, {c, k}}, r}
  end

  defp read_assoc(r) do
    {v, _} = Lib0.read_var_int(r)
    if v >= 0, do: :after, else: :before
  end

  # ------------------------------------------------------------------ JSON

  def to_json({scope, assoc}) do
    a = if assoc == :before, do: -1, else: 0

    case scope do
      {:relative, {c, k}} -> ~s({"item":{"client":#{c},"clock":#{k}},"assoc":#{a}})
      {:nested, {c, k}} -> ~s({"type":{"client":#{c},"clock":#{k}},"assoc":#{a}})
      {:root, name} -> ~s({"tname":#{Yex.Pure.Json.encode!(name)},"assoc":#{a}})
    end
  end

  def from_json(json) do
    case Yex.Pure.Json.decode(json) do
      {:ok, m} when is_map(m) ->
        if Enum.any?(Map.keys(m), &(not Enum.member?(["item", "type", "tname", "assoc"], &1))),
          do: throw(:bad)

        scope =
          cond do
            Map.get(m, "item") != nil -> {:relative, json_id(m["item"])}
            Map.get(m, "tname") != nil -> {:root, json_str(m["tname"])}
            Map.get(m, "type") != nil -> {:nested, json_id(m["type"])}
            true -> throw(:bad)
          end

        assoc =
          case Map.get(m, "assoc") do
            nil -> :after
            0 -> :after
            -1 -> :before
            _ -> throw(:bad)
          end

        {:ok, {scope, assoc}}

      _ ->
        :error
    end
  catch
    _, _ -> :error
  end

  defp json_id(%{"client" => c, "clock" => k} = m)
       when is_integer(c) and c >= 0 and is_integer(k) and k >= 0 and map_size(m) == 2,
       do: {c, k}

  defp json_id(_), do: throw(:bad)

  defp json_str(s) when is_binary(s), do: s
  defp json_str(_), do: throw(:bad)
end
