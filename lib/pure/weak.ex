defmodule Yex.Pure.Weak do
  @moduledoc false
  # Port of yrs weak links (WeakRef / LinkSource). A weak link is a shared type
  # whose type ref carries a link source: two sticky indexes bounding the quoted
  # range. The source is kept in its encoded form (the bytes that follow type
  # ref 7 in an update), which is also what `%Yex.WeakPrelim{reference}` holds.
  #
  # Not ported: the `linked` item flag, `linked_by` bookkeeping and the item
  # splits yrs makes when materializing a quote. Those only matter for weak
  # link events and for GC of quoted items; reads here slice by clock instead.

  import Yex.Pure.Item
  alias Yex.Pure.{Lib0, Sticky, Store, Types, Content}

  import Bitwise

  @quote 0b0000_0001
  @start_assoc 0b0000_0010
  @end_assoc 0b0000_0100
  @start_unbounded 0b0000_1000
  @end_unbounded 0b0001_0000
  @parent_root 0b0010_0000

  # ------------------------------------------------------------------ prelims

  def prelim_content(_s, %Yex.WeakPrelim{reference: raw}) when is_binary(raw),
    do: {{:type, :weak_link, raw}, nil}

  def prelim_content(_s, _), do: raise(ArgumentError, "invalid WeakPrelim")

  def fill(s, _bid, _p), do: s

  @doc "yrs Quotable::quote for index..index+len (end exclusive). {:ok, prelim} | :error"
  def quote(s, bid, index, len) do
    with start when start != nil <- Sticky.id_at(s, bid, index),
         stop when stop != nil <- Sticky.id_at(s, bid, index + len) do
      {:ok, prelim({{:relative, start}, :before}, {{:relative, stop}, :before})}
    else
      _ -> :error
    end
  end

  @doc "yrs Map::link: nil when the key does not exist."
  def link(s, bid, key) do
    case Store.branch(s, bid) do
      %{map: %{^key => id}} -> prelim({{:relative, id}, :before}, {{:relative, id}, :after})
      _ -> nil
    end
  end

  defp prelim(start, stop), do: %Yex.WeakPrelim{reference: encode({start, stop})}

  def as_prelim(s, bid), do: %Yex.WeakPrelim{reference: Store.branch(s, bid).tag}

  # ------------------------------------------------------------------ encoding

  def encode({{s_scope, s_assoc} = start, {e_scope, e_assoc} = stop}) do
    single = single?(start, stop)

    info =
      if(single, do: 0, else: @quote)
      |> flag(root?(s_scope) or root?(e_scope), @parent_root)
      |> flag(not relative?(s_scope), @start_unbounded)
      |> flag(not relative?(e_scope), @end_unbounded)
      |> flag(s_assoc == :after, @start_assoc)
      |> flag(e_assoc == :after, @end_assoc)

    end_bytes =
      case e_scope do
        {:relative, _} when single -> []
        scope -> scope_bytes(scope)
      end

    IO.iodata_to_binary([info, scope_bytes(s_scope), end_bytes])
  end

  defp flag(info, true, f), do: info ||| f
  defp flag(info, false, _f), do: info

  defp single?({{:relative, a}, _}, {{:relative, b}, _}), do: a == b
  defp single?(_, _), do: false

  defp root?({:root, _}), do: true
  defp root?(_), do: false
  defp relative?({:relative, _}), do: true
  defp relative?(_), do: false

  defp scope_bytes({:root, name}), do: Lib0.var_string(name)
  defp scope_bytes({_, {c, k}}), do: [Lib0.var_uint(c), Lib0.var_uint(k)]

  @doc "Decodes a link source. Returns {{start, end}, rest}."
  def decode(<<flags, rest::binary>>) do
    single = (flags &&& @quote) == 0
    root = (flags &&& @parent_root) != 0
    s_assoc = if (flags &&& @start_assoc) != 0, do: :after, else: :before
    e_assoc = if (flags &&& @end_assoc) != 0, do: :after, else: :before

    {s_scope, rest} =
      if (flags &&& @start_unbounded) != 0,
        do: read_unbounded(rest, root),
        else: read_id(rest, :relative)

    {e_scope, rest} =
      cond do
        (flags &&& @end_unbounded) != 0 -> read_unbounded(rest, root)
        single -> {s_scope, rest}
        true -> read_id(rest, :relative)
      end

    {{{s_scope, s_assoc}, {e_scope, e_assoc}}, rest}
  end

  def decode(<<>>), do: throw({:end_of_buffer, 1})

  defp read_unbounded(bin, true) do
    {name, rest} = Lib0.read_var_string(bin)
    {{:root, name}, rest}
  end

  defp read_unbounded(bin, false), do: read_id(bin, :nested)

  defp read_id(bin, kind) do
    {c, r} = Lib0.read_var_uint(bin)
    {k, r} = Lib0.read_var_uint(r)
    {{kind, {c, k}}, r}
  end

  @doc """
  yrs panics while materializing a weak link whose quoted range ends before it
  starts (y-crdt/y-crdt#733) and y_ex reports that as an encoding error. Such an
  update is rejected here, before anything is applied.
  """
  def check_update!({clients, _ds, _rest} = decoded) do
    for {_client, structs} <- clients, %{content: {:type, :weak_link, raw}} <- structs do
      case decode(raw) do
        {{{{:relative, {c, sk}}, _}, {{:relative, {c, ek}}, _}}, _} when ek < sk ->
          throw("weak link quote ends before it starts")

        _ ->
          :ok
      end
    end

    decoded
  end

  # ------------------------------------------------------------------ reads

  defp source(s, bid) do
    {src, _} = decode(Store.branch(s, bid).tag)
    src
  end

  @doc "Concatenated visible text of the quoted range (yrs LinkSource::to_string)."
  def to_string(s, bid) do
    s
    |> units(source(s, bid))
    |> Enum.flat_map(fn
      {it, from, n} ->
        case itm(it, :content) do
          {:string, u} -> [Content.slice16(u, from, n)]
          _ -> []
        end
    end)
    |> IO.iodata_to_binary()
    |> Content.to_utf8()
  end

  @doc "Visible values of the quoted range (yrs LinkSource::unquote)."
  def unquote(s, doc, bid) do
    s
    |> units(source(s, bid))
    |> Enum.flat_map(fn {it, from, n} ->
      if Store.countable?(it) do
        case itm(it, :content) do
          {:type, _, _} -> [Types.out_value(s, doc, it)]
          {:doc, _, _} -> [Types.out_value(s, doc, it)]
          c -> c |> Content.values() |> Enum.slice(from, n) |> Enum.map(&Types.out_any/1)
        end
      else
        []
      end
    end)
  end

  @doc "Current value of a linked map entry (yrs WeakRef::try_deref_value)."
  def deref(s, doc, bid) do
    {{scope, assoc}, _} = source(s, bid)

    with {:relative, id} <- scope,
         it when it != nil <- start_item(s, id, assoc),
         last = last_right(s, it),
         false <- itm(last, :deleted) do
      case itm(last, :content) do
        {:type, _, _} -> Types.out_value(s, doc, last)
        {:doc, _, _} -> Types.out_value(s, doc, last)
        c -> c |> Content.values() |> List.last() |> Types.out_any()
      end
    else
      _ -> nil
    end
  end

  defp last_right(s, it) do
    case itm(it, :right) do
      nil -> it
      r -> last_right(s, Store.item(s, r))
    end
  end

  # yrs StickyIndex::get_item for a relative scope
  defp start_item(s, id, assoc) do
    case Store.get_item(s, id) do
      nil ->
        nil

      it ->
        if assoc == :after and Store.last_id(it) == id do
          itm(it, :right) && Store.item(s, itm(it, :right))
        else
          it
        end
    end
  end

  # Visible slices {item, from_unit, count} of the range, walking right from the
  # item holding the start id. Bounds are clock positions, so a quote stays put
  # when items are split or inserted into.
  defp units(s, {{s_scope, s_assoc}, {e_scope, e_assoc}}) do
    first =
      case s_scope do
        {:relative, id} -> {Store.get_item(s, id), id, s_assoc}
        _ -> {branch_first(s, s_scope), nil, nil}
      end

    stop =
      case e_scope do
        {:relative, id} -> {id, e_assoc}
        _ -> nil
      end

    case first do
      {nil, _, _} -> []
      {it, start_id, start_assoc} -> walk(s, it, start_id, start_assoc, stop, [])
    end
  end

  defp branch_first(s, {:root, name}), do: first_of(s, Store.branch(s, {:root, name}))
  defp branch_first(s, {:nested, id}), do: first_of(s, Store.branch(s, {:item, id}))

  defp first_of(s, %{start: id}) when id != nil, do: Store.item(s, id)
  defp first_of(_s, _), do: nil

  defp walk(s, it, start_id, start_assoc, stop, acc) do
    {c, k} = itm(it, :id)

    from =
      case start_id do
        {^c, sk} when sk >= k and sk < k + itm(it, :len) ->
          sk - k + if(start_assoc == :after, do: 1, else: 0)

        _ ->
          0
      end

    {to, done} =
      case stop do
        {{^c, ek}, assoc} when ek >= k and ek < k + itm(it, :len) ->
          {if(assoc == :after, do: ek - k + 1, else: ek - k), true}

        _ ->
          {itm(it, :len), false}
      end

    acc = if to > from and not itm(it, :deleted), do: [{it, from, to - from} | acc], else: acc

    cond do
      done -> Enum.reverse(acc)
      itm(it, :right) == nil -> Enum.reverse(acc)
      true -> walk(s, Store.item(s, itm(it, :right)), start_id, start_assoc, stop, acc)
    end
  end
end
