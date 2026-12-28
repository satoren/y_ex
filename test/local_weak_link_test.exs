defmodule Yex.LocalWeakLinkTest do
  # What the weak links of Yex.LocalDoc show, compared to yrs.
  use ExUnit.Case, async: true
  alias Yex.{Doc, LocalDoc, WeakPrelim}
  alias Yex.LocalDoc.WeakLink

  @a LocalDoc.array("a")
  @m LocalDoc.map("m")
  @links LocalDoc.array("links")

  defp link(doc, prelim), do: LocalDoc.Array.insert_and_get(doc, @links, 0, prelim)

  # the first link, read by yrs
  defp yrs(doc, fun) do
    yrs = Doc.new()
    :ok = Yex.apply_update(yrs, LocalDoc.encode_state_as_update!(doc))
    apply(Yex.WeakLink, fun, [Yex.Array.fetch!(Doc.get_array(yrs, "links"), 0)])
  end

  test "to_list/2 reads the quoted values, following later changes" do
    doc = LocalDoc.new() |> LocalDoc.Array.insert_list(@a, 0, ["a", "b", "c", "d", "e"])
    {doc, link} = link(doc, LocalDoc.Array.quote_range(doc, @a, 1, 3))
    assert WeakLink.to_list(doc, link) == ["b", "c", "d"]
    assert yrs(doc, :to_list) == ["b", "c", "d"]

    doc = doc |> LocalDoc.Array.delete(@a, 2, 1) |> LocalDoc.Array.insert(@a, 2, "new")
    assert WeakLink.to_list(doc, link) == ["b", "new", "d"]
    assert yrs(doc, :to_list) == ["b", "new", "d"]

    # what lies outside is not shown
    doc = doc |> LocalDoc.Array.insert(@a, 0, "0") |> LocalDoc.Array.push(@a, "f")
    assert WeakLink.to_list(doc, link) == ["b", "new", "d"]
    assert yrs(doc, :to_list) == ["b", "new", "d"]
  end

  test "to_list/2 returns the shared types in the range" do
    doc = LocalDoc.new() |> LocalDoc.Array.insert_list(@a, 0, [1, 2])
    map = Yex.MapPrelim.from(%{"k" => "v"})
    {doc, map} = LocalDoc.Array.insert_and_get(doc, @a, 1, map)
    {doc, link} = link(doc, LocalDoc.Array.quote_range(doc, @a, 0, 2))
    assert WeakLink.to_list(doc, link) == [1, map]
  end

  test "deref/2 follows a map entry" do
    doc = LocalDoc.new() |> LocalDoc.Map.set(@m, "k", "old")
    {doc, link} = link(doc, LocalDoc.Map.link(doc, @m, "k"))
    assert WeakLink.deref(doc, link) == "old"

    doc = LocalDoc.Map.set(doc, @m, "k", "new")
    assert WeakLink.deref(doc, link) == "new"
    assert yrs(doc, :deref) == "new"

    doc = LocalDoc.Map.set(doc, @m, "k", Yex.MapPrelim.from(%{"in" => 1}))
    assert %LocalDoc.Map{} = nested = WeakLink.deref(doc, link)
    assert nested == LocalDoc.Map.get(doc, @m, "k")

    doc = LocalDoc.Map.delete(doc, @m, "k")
    assert WeakLink.deref(doc, link) == nil
    assert yrs(doc, :deref) == nil
  end

  test "a link can quote a whole root" do
    # quote, both ends unbounded, in a root: its name twice
    whole = %WeakPrelim{reference: <<0b0011_1001, 1, "a", 1, "a">>}
    doc = LocalDoc.new() |> LocalDoc.Array.insert_list(@a, 0, ["a", "b"])
    {doc, link} = link(doc, whole)
    assert WeakLink.to_list(doc, link) == ["a", "b"]
    assert yrs(doc, :to_list) == ["a", "b"]

    doc = LocalDoc.Array.push(doc, @a, "c")
    assert WeakLink.to_list(doc, link) == ["a", "b", "c"]
  end

  test "an update with a quote that ends before it starts is refused" do
    # from {1, 1} to {1, 0}
    doc = LocalDoc.new(client_id: 1) |> LocalDoc.Array.insert_list(@a, 0, ["a", "b"])
    {doc, _} = link(doc, %WeakPrelim{reference: <<1, 1, 1, 1, 0>>})
    update = LocalDoc.encode_state_as_update!(doc)

    assert {:error, {:encoding_exception, message}} =
             LocalDoc.apply_update(LocalDoc.new(), update)

    assert message =~ "ends before it starts"
  end
end
