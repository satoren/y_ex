defmodule Yex.Pure.Xml do
  @moduledoc false
  # XmlFragment / XmlElement / XmlText on top of the list, map and text operations.
  import Yex.Pure.Item
  alias Yex.Pure.{Store, Types, Text, Content}

  def xml_input(%Yex.XmlTextPrelim{} = p), do: {:prelim, :xml_text, p}

  def xml_input(%Yex.XmlElementPrelim{tag: tag} = p),
    do: {:prelim, {:xml_element, Types.prelim_name!(tag)}, p}

  def xml_input(%Yex.XmlFragmentPrelim{} = p), do: {:prelim, :xml_fragment, p}
  def xml_input(_), do: :erlang.error(:invalid_variant)

  def fill_text(s, bid, %Yex.XmlTextPrelim{delta: delta, attributes: attrs}) do
    s =
      fill_attributes(s, bid, attrs || %{})

    Text.fill(s, bid, delta || [])
  end

  def fill_element(s, bid, %Yex.XmlElementPrelim{attributes: attrs, children: children}) do
    s =
      fill_attributes(s, bid, attrs || %{})

    push_children(s, bid, children || [])
  end

  def fill_fragment(s, bid, %Yex.XmlFragmentPrelim{children: children}) do
    push_children(s, bid, children || [])
  end

  defp fill_attributes(s, bid, attrs) when is_map(attrs) do
    Enum.reduce(attrs, s, fn {k, v}, s ->
      Types.map_set(s, bid, Types.prelim_name!(k), Types.to_input(v))
    end)
  end

  defp fill_attributes(_s, _bid, _attrs), do: :erlang.error(:invalid_variant)

  defp push_children(_s, _bid, children) when not is_list(children),
    do: :erlang.error(:invalid_variant)

  defp push_children(s, bid, children) do
    Enum.reduce(children, s, fn c, s ->
      Types.list_insert(s, bid, Types.list_length(s, bid), [child_input(c)])
    end)
  end

  # a copied tree can hold any shared type (see children/3)
  defp child_input(c) do
    case Types.to_input(c) do
      {:prelim, _, _} = input -> input
      _ -> xml_input(c)
    end
  end

  # ---- reading

  # A Yjs peer can put any shared type among the children, e.g. a Y.Map.
  def children(s, bid) do
    child_items(s, bid) |> Enum.map(&Types.out_value(s, &1))
  end

  def child_items(s, bid) do
    Types.list_items(s, bid) |> Enum.filter(&Types.nested?/1)
  end

  @doc "Pre-order walk over every descendant node."
  def tree_walk(s, bid) do
    child_items(s, bid)
    |> Enum.flat_map(fn it ->
      cbid = {:item, itm(it, :id)}
      b = Store.branch(s, cbid)

      if b && b.kind in [:xml_element, :xml_fragment] do
        [it | tree_walk(s, cbid)]
      else
        [it]
      end
    end)
  end

  @doc "Descendant elements with the given tag, ignoring case."
  def elements_by_tag(s, bid, tag) do
    tag = String.upcase(tag)

    s
    |> tree_walk(bid)
    |> Enum.filter(fn it ->
      case itm(it, :content) do
        {:type, :xml_element, t} when is_binary(t) -> String.upcase(t) == tag
        _ -> false
      end
    end)
  end

  def to_string(s, bid) do
    b = Store.branch(s, bid)

    case b.kind do
      :xml_text ->
        text_string(s, bid)

      :xml_element ->
        attrs =
          Types.map_entries(s, bid)
          |> Enum.sort_by(&elem(&1, 0))
          |> Enum.map(fn {k, it} -> [" ", k, "=\"", value_string(s, it), "\""] end)

        IO.iodata_to_binary([
          "<",
          b.tag || "",
          attrs,
          ">",
          inner_string(s, bid),
          "</",
          b.tag || "",
          ">"
        ])

      _ ->
        IO.iodata_to_binary(inner_string(s, bid))
    end
  end

  defp inner_string(s, bid) do
    Types.list_items(s, bid)
    |> Enum.map(fn it ->
      case itm(it, :content) do
        {:type, _, _} -> to_string(s, {:item, itm(it, :id)})
        c -> c |> Content.values() |> Enum.map(&any_string/1)
      end
    end)
  end

  defp value_string(s, it) do
    case itm(it, :content) do
      {:type, _, _} -> to_string_any_type(s, {:item, itm(it, :id)})
      c -> c |> Content.values() |> List.last() |> any_string()
    end
  end

  defp to_string_any_type(s, bid) do
    case Store.branch(s, bid).kind do
      k when k in [:xml_text, :xml_element, :xml_fragment] -> to_string(s, bid)
      :text -> Text.to_string(s, bid)
      _ -> any_string(Types.to_json(s, bid))
    end
  end

  def any_string(nil), do: "null"
  def any_string(:undefined), do: "undefined"
  def any_string(:nan), do: "NaN"
  def any_string(:infinity), do: "Infinity"
  def any_string(:neg_infinity), do: "-Infinity"
  def any_string(true), do: "true"
  def any_string(false), do: "false"
  def any_string(n) when is_integer(n), do: Integer.to_string(n)

  # Rust writes the shortest digits that read back as the same float, never an exponent.
  def any_string(f) when is_float(f) do
    {sign, digits} =
      case :erlang.float_to_binary(f, [:short]) do
        "-" <> digits -> {"-", digits}
        digits -> {"", digits}
      end

    {mantissa, exponent} =
      case String.split(digits, "e") do
        [mantissa, exponent] -> {mantissa, String.to_integer(exponent)}
        [mantissa] -> {mantissa, 0}
      end

    [whole, fraction] = String.split(mantissa, ".")
    sign <> move_point(whole, String.trim_trailing(fraction, "0"), exponent)
  end

  def any_string(s) when is_binary(s), do: s
  def any_string(%Yex.Buffer{data: d}), do: any_string({:buffer, d})
  def any_string({:buffer, d}), do: "0x" <> Base.encode16(d, case: :lower)
  def any_string(l) when is_list(l), do: "[" <> Enum.map_join(l, ", ", &any_string/1) <> "]"

  def any_string(m) when is_map(m),
    do: "{" <> Enum.map_join(m, ", ", fn {k, v} -> "#{k}: #{any_string(v)}" end) <> "}"

  defp move_point(whole, fraction, n) when n < 0 do
    whole = String.pad_leading(whole, 1 - n, "0")
    {whole, moved} = String.split_at(whole, n)
    move_point(whole, String.trim_trailing(moved <> fraction, "0"), 0)
  end

  defp move_point(whole, "", n), do: whole <> String.duplicate("0", n)
  defp move_point(whole, fraction, 0), do: whole <> "." <> fraction

  defp move_point(whole, fraction, n) do
    {moved, fraction} = fraction |> String.pad_trailing(n, "0") |> String.split_at(n)
    move_point(whole <> moved, fraction, 0)
  end

  # yrs XmlTextRef::get_string_fragment
  defp text_string(s, bid) do
    Text.to_delta_raw(s, bid)
    |> Enum.map(fn {insert, attrs} ->
      attrs = attrs |> Enum.sort_by(&elem(&1, 0))

      open = Enum.map(attrs, fn {node, at} -> ["<", node, format_attrs(at), ">"] end)

      body =
        case insert do
          {:str, str} -> str
          {:any, v} -> v |> plain_bytes() |> any_string()
          _ -> ""
        end

      close = attrs |> Enum.reverse() |> Enum.map(fn {k, _} -> ["</", k, ">"] end)
      [open, body, close]
    end)
    |> IO.iodata_to_binary()
  end

  defp format_attrs(m) when is_map(m),
    do: for({k, v} <- m, do: [" ", k, "=\"", v |> plain_bytes() |> any_string(), "\""])

  defp format_attrs(_value), do: []

  # In a text, yrs writes the bytes of an embed or a format as a list of numbers.
  defp plain_bytes(%Yex.Buffer{data: d}), do: :binary.bin_to_list(d)
  defp plain_bytes({:buffer, d}), do: :binary.bin_to_list(d)
  defp plain_bytes(l) when is_list(l), do: Enum.map(l, &plain_bytes/1)
  defp plain_bytes(m) when is_map(m), do: Map.new(m, fn {k, v} -> {k, plain_bytes(v)} end)
  defp plain_bytes(v), do: v

  def parent(s, bid) do
    case bid do
      {:root, _} ->
        nil

      {:item, id} ->
        it = Store.item(s, id)

        case itm(it, :parent) && Store.branch(s, itm(it, :parent)) do
          %{kind: k} when k in [:xml_element, :xml_fragment, :xml_text] ->
            Types.out_type(s, itm(it, :parent))

          _ ->
            nil
        end
    end
  end

  def sibling(s, {:item, id}, dir) do
    it = Store.item(s, id)
    next_sibling(s, side(it, dir), dir)
  end

  def sibling(_s, _, _), do: nil

  defp next_sibling(_s, nil, _dir), do: nil

  defp next_sibling(s, id, dir) do
    case Store.item(s, id) do
      itm(deleted: false, content: {:type, _, _}) = it -> Types.out_value(s, it)
      it -> next_sibling(s, side(it, dir), dir)
    end
  end
end
