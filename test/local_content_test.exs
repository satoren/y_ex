defmodule Yex.LocalContentTest do
  # Every kind of content an update can hold, also those only old or other peers write:
  # read as yrs reads it, and written back the same.
  use ExUnit.Case, async: true
  alias Yex.{Doc, LocalDoc}
  alias Yex.LocalDoc.Update

  @a LocalDoc.array("a")

  # client 1 puts one struct of content `ref` in the root array "a"
  defp update(ref, content),
    do: IO.iodata_to_binary([<<1, 1, 1, 0, ref, 1, 1, ?a>>, content, 0])

  defp yrs_list(update) do
    doc = Doc.new()
    :ok = Yex.apply_update(doc, update)
    Yex.Array.to_list(Doc.get_array(doc, "a"))
  end

  any = &[8, <<1>>, &1]

  contents = [
    {"binary", [3, <<3, 1, 2, 200>>]},
    {"a string", [4, <<3>>, "abc"]},
    {"undefined", any.(<<127>>)},
    {"null", any.(<<126>>)},
    {"an integer", any.(<<125, 0b0100_0101>>)},
    {"a 32 bit float", any.(<<124, 1.5::float-32>>)},
    {"a 64 bit float", any.(<<123, 0.1::float-64>>)},
    {"a 64 bit integer", any.(<<122, 9_007_199_254_740_993::signed-64>>)},
    {"a negative 64 bit integer", any.(<<122, -9_007_199_254_740_993::signed-64>>)},
    {"booleans", [8, <<2, 120, 121>>]},
    {"bytes", any.(<<116, 2, 0, 255>>)},
    {"an object", any.(<<118, 1, 1, ?k, 117, 1, 126>>)}
  ]

  for {name, [ref | content]} <- contents do
    @update {ref, IO.iodata_to_binary(content)}
    test "#{name} is read as on yrs and written back" do
      {ref, content} = @update
      update = update(ref, content)
      assert {:ok, doc} = LocalDoc.apply_update(LocalDoc.new(client_id: 2), update)
      list = LocalDoc.Array.to_list(doc, @a)
      assert list != []
      assert list == yrs_list(update)

      # an index reads the same
      index = LocalDoc.Array.index(doc, @a)

      assert for(i <- 0..(length(list) - 1), do: LocalDoc.Array.get(index, i)) == list

      assert LocalDoc.encode_state_as_update!(doc) == update
      assert {:ok, v2} = Update.to_v2(update)
      assert Update.to_v1(v2) == {:ok, update}
      assert {:ok, from_v2} = LocalDoc.apply_update(LocalDoc.new(client_id: 2), v2, :v2)
      assert LocalDoc.Array.to_list(from_v2, @a) == list
    end
  end

  test "JSON is read as on Yjs and written back" do
    # (yrs 0.28.2 reads one string too many here and refuses the update)
    content = [<<4, 1, ?1, 6>>, ~s("text"), <<9>>, "undefined", <<11>>, ~s({"k":[1,2]})]
    update = update(2, content)
    values = [1, "text", :undefined, %{"k" => [1, 2]}]
    assert {:ok, doc} = LocalDoc.apply_update(LocalDoc.new(client_id: 2), update)
    assert LocalDoc.Array.to_list(doc, @a) == values
    assert LocalDoc.encode_state_as_update!(doc) == update

    assert {:ok, v2} = Update.to_v2(update)
    assert Update.to_v1(v2) == {:ok, update}
    assert {:ok, from_v2} = LocalDoc.apply_update(LocalDoc.new(client_id: 2), v2, :v2)
    assert LocalDoc.Array.to_list(from_v2, @a) == values

    # an edit in the middle splits it
    doc = LocalDoc.Array.delete(doc, @a, 1, 2)
    assert LocalDoc.Array.to_list(doc, @a) == [1, %{"k" => [1, 2]}]
  end

  test "values written locally reach yrs unchanged" do
    values = [
      nil,
      true,
      false,
      0,
      -1,
      9_007_199_254_740_991,
      -9_007_199_254_740_991,
      1.5,
      0.1,
      "é",
      Yex.Buffer.from(<<0, 255>>),
      [1, [2, nil]],
      %{"k" => %{"n" => [true]}}
    ]

    doc = LocalDoc.new() |> LocalDoc.Array.insert_list(@a, 0, values)
    assert LocalDoc.Array.to_list(doc, @a) == values
    assert yrs_list(LocalDoc.encode_state_as_update!(doc)) == values
  end

  # values that JSON has not (NaN as it is read, whatever atom stands for it)
  defp beyond_json do
    {nan, <<>>} = Yex.Pure.Lib0.read_any(<<123, 0x7FF8000000000000::64>>)
    %{"bytes" => Yex.Buffer.from(<<0, 255>>), "none" => :undefined, "nan" => nan}
  end

  test "v2 keeps the embeds and formats that v1 cannot hold while something waits" do
    # (v1 writes both as JSON)
    t = LocalDoc.text("t")
    values = beyond_json()

    write = fn doc, index ->
      doc
      |> LocalDoc.Text.insert_embed(t, index, values)
      |> LocalDoc.Text.insert(t, index + 1, "ab", %{"mark" => values})
    end

    old = write.(LocalDoc.new(client_id: 1), 0)
    new = write.(old, 3)
    known = write.(LocalDoc.new(client_id: 2), 0)
    sv = LocalDoc.encode_state_vector(old, :v2)
    {:ok, first} = LocalDoc.encode_state_as_update(old, nil, :v2)
    {:ok, late} = LocalDoc.encode_state_as_update(new, sv, :v2)

    {:ok, waiting} = LocalDoc.apply_update(known, late, :v2)
    assert LocalDoc.pending_update(waiting)

    # all of it, and what is newer than a state vector in the middle of the text "ab"
    {:ok, %{2 => clock}} =
      LocalDoc.Update.decode_state_vector(LocalDoc.encode_state_vector(known))

    for behind <- [0, 1, 2, clock] do
      from = Yex.Pure.UpdateV2.encode_sv_framed(%{2 => clock - behind})
      {:ok, state} = LocalDoc.encode_state_as_update(waiting, from, :v2)
      {structs, _ds, _rest} = Yex.Pure.UpdateV2.decode(state)
      {:ok, plain} = LocalDoc.encode_state_as_update(known, from, :v2)
      {plain, _ds, _rest} = Yex.Pure.UpdateV2.decode(plain)
      assert Map.get(structs, 2) == Map.get(plain, 2)
    end

    {:ok, relayed} = LocalDoc.encode_state_as_update(waiting, nil, :v2)
    {:ok, copy} = LocalDoc.apply_update(LocalDoc.new(), relayed, :v2)
    {:ok, copy} = LocalDoc.apply_update(copy, first, :v2)
    {:ok, waiting} = LocalDoc.apply_update(waiting, first, :v2)
    assert LocalDoc.pending_update(copy) == nil

    delta = LocalDoc.Text.to_delta(waiting, t)
    assert Enum.count(delta, &(&1.insert == values)) == 3
    assert Enum.count(delta, &(&1[:attributes] == %{"mark" => values})) == 3
    assert LocalDoc.Text.to_delta(copy, t) == delta
  end

  test "a document at a snapshot, in v2, keeps the embeds and formats that v1 cannot hold" do
    t = LocalDoc.text("t")
    values = beyond_json()

    old =
      LocalDoc.new(client_id: 1, skip_gc: true)
      |> LocalDoc.Text.insert_embed(t, 0, values)
      |> LocalDoc.Text.insert(t, 1, "ab", %{"mark" => values})

    new = LocalDoc.Text.insert(old, t, 3, "later")
    {:ok, update} = LocalDoc.encode_state_from_snapshot(new, LocalDoc.snapshot(old), :v2)
    {:ok, copy} = LocalDoc.apply_update(LocalDoc.new(), update, :v2)
    assert LocalDoc.Text.to_delta(copy, t) == LocalDoc.Text.to_delta(old, t)
  end
end
