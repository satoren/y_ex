defmodule Yex.Pure.Prelim do
  @moduledoc false
  # Shared types copied as the prelims that make them again.
  alias Yex.LocalDoc
  alias Yex.LocalDoc.{Array, Text, UnknownType, WeakLink, XmlElement, XmlFragment, XmlText}

  @doc "The prelim of a shared type. Any other value goes in as it came out."
  def of(doc, %Array{} = a), do: Yex.ArrayPrelim.from(all(doc, Array.to_list(doc, a)))

  def of(doc, %LocalDoc.Map{} = m),
    do: Yex.MapPrelim.from(entries(doc, LocalDoc.Map.to_map(doc, m)))

  def of(doc, %Text{} = t), do: Yex.TextPrelim.from(delta(doc, Text.to_delta(doc, t)))

  def of(doc, %XmlText{} = t) do
    prelim = Yex.XmlTextPrelim.from(delta(doc, XmlText.to_delta(doc, t)))
    %{prelim | attributes: entries(doc, XmlText.attributes(doc, t))}
  end

  def of(doc, %XmlElement{} = e) do
    Yex.XmlElementPrelim.new(
      XmlElement.tag(doc, e),
      all(doc, XmlElement.children(doc, e)),
      entries(doc, XmlElement.attributes(doc, e))
    )
  end

  def of(doc, %XmlFragment{} = f),
    do: Yex.XmlFragmentPrelim.new(all(doc, XmlFragment.children(doc, f)))

  def of(doc, %WeakLink{} = link), do: Yex.Pure.Ops.weak_as_prelim(doc, link)

  def of(_doc, %UnknownType{} = type),
    do: raise(ArgumentError, "no prelim can make this kind of shared type: #{inspect(type)}")

  def of(_doc, value), do: value

  defp all(doc, values), do: Enum.map(values, &of(doc, &1))
  defp entries(doc, map), do: Map.new(map, fn {k, v} -> {k, of(doc, v)} end)
  defp delta(doc, ops), do: Enum.map(ops, &%{&1 | insert: of(doc, &1.insert)})
end
