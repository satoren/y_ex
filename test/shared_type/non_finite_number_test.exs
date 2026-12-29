defmodule Yex.NonFiniteNumberTest do
  @moduledoc """
  Infinity, -Infinity and NaN are valid Yjs numbers with no Erlang float. They are the atoms
  `:inf`, `:"-inf"` and `:NaN`, to read and to write. The updates are written by yjs 13.6.33
  (client 7).
  """
  use ExUnit.Case, async: true

  alias Yex.{Array, Awareness, Doc, LocalDoc, Map, SharedType, Text, XmlText}

  # getMap('m').set('x', value)
  @map_values %{
    :inf => "010107002801016d0178017c7f80000000",
    :"-inf" => "010107002801016d0178017cff80000000",
    :NaN => "010107002801016d0178017b7ff800000000000000"
  }
  # getMap('m').set('o', { a: [1, Infinity, -Infinity, NaN] })
  @map_nested "010107002801016d016f017601016175047d017c7f8000007cff8000007b7ff800000000000000"
  # getArray('a').push([1, Infinity, { n: [NaN] }])
  @array "0101070008010161037d017c7f8000007601016e75017b7ff800000000000000"
  # v2 stores formats and embeds as values; v1 stores them as JSON, which has no such number.
  # getText('t').insert(0, 'ab', { size: NaN })
  @text_format_v2 "0002000202470102000400050600840086100b7473697a65616273697a6501040204010100000103007b7ff80000000000007e00"
  # getText('t').insertEmbed(0, { w: Infinity })
  @text_embed_v2 "00000107000001050301740101010000010100760101777c7f80000000"

  describe "reads" do
    for {value, hex} <- @map_values do
      test "a map value reads as #{inspect(value)}" do
        map = Doc.get_map(doc_from(unquote(hex)), "m")

        assert {:ok, unquote(value)} == Map.fetch(map, "x")
        assert %{"x" => unquote(value)} == Map.to_json(map)
        assert %{"x" => unquote(value)} == Map.to_map(map)
      end
    end

    test "values nested in a plain object and array read as atoms, the rest as they are" do
      map = Doc.get_map(doc_from(@map_nested), "m")
      expected = %{"a" => [1.0, :inf, :"-inf", :NaN]}

      assert {:ok, expected} == Map.fetch(map, "o")
      assert %{"o" => expected} == Map.to_json(map)
      assert %{"o" => expected} == Map.to_map(map)
    end

    test "array items read as atoms" do
      array = Doc.get_array(doc_from(@array), "a")
      expected = [1.0, :inf, %{"n" => [:NaN]}]

      assert expected == Array.to_list(array)
      assert expected == Array.to_json(array)
      assert {:ok, :inf} == Array.fetch(array, 1)
    end

    test "a text format and a text embed from a v2 update read as atoms" do
      doc = Doc.new()
      :ok = Yex.apply_update_v2(doc, bin(@text_format_v2))

      assert [%{insert: "ab", attributes: %{"size" => :NaN}}] ==
               Text.to_delta(Doc.get_text(doc, "t"))

      doc = Doc.new()
      :ok = Yex.apply_update_v2(doc, bin(@text_embed_v2))
      assert [%{insert: %{"w" => :inf}}] == Text.to_delta(Doc.get_text(doc, "t"))
    end

    test "a read does not rewrite the stored value" do
      for hex <- [@map_nested, @array | Elixir.Map.values(@map_values)] do
        doc = doc_from(hex)
        assert bin(hex) == Yex.encode_state_as_update!(doc)
        Map.to_json(Doc.get_map(doc, "m"))
        Array.to_json(Doc.get_array(doc, "a"))
        assert bin(hex) == Yex.encode_state_as_update!(doc)
      end
    end
  end

  # An event is built while the transaction commits and sent as a message. A value the VM
  # cannot represent aborted it there (`size_object: bad tag`), so each of these tests took
  # the whole test run down.
  describe "observe_deep" do
    test "a map set delivers new_value" do
      assert [%Yex.MapEvent{keys: %{"y" => %{action: :add, new_value: :inf}}}] ==
               events("010107002801016d0178017d0100", "010107012801016d0179017c7f80000000")
               |> only_keys()
    end

    test "a delete of a stored value delivers old_value" do
      assert [%Yex.MapEvent{keys: %{"y" => %{action: :delete, old_value: :inf}}}] ==
               events("010107002801016d0179017c7f80000000", "000107010001") |> only_keys()
    end

    test "an overwrite of a stored value delivers old_value" do
      change = %{action: :update, old_value: :NaN, new_value: 1.0}

      assert [%Yex.MapEvent{keys: %{"y" => change}}] ==
               events(
                 "010107002801016d0179017b7ff800000000000000",
                 "01010701a80700017d010107010001"
               )
               |> only_keys()
    end

    test "an array insert delivers the value" do
      assert [%Yex.ArrayEvent{path: ["a"], change: [%{insert: [:inf]}]}] =
               events("010107002701016d01610000", "0101070108000700017c7f80000000")
    end

    test "an XML attribute delivers the value it reads as" do
      base = doc_from("010107002701016d01740600")
      frame = "01010701280007000161017c7f80000000"

      assert [%Yex.XmlTextEvent{keys: %{"a" => %{action: :add, new_value: :inf}}}] =
               events(base, frame)

      text = Map.fetch!(Doc.get_map(base, "m"), "t")
      assert %{"a" => :inf} == XmlText.get_attributes(text)
    end
  end

  test "observe delivers a text format from a v2 update" do
    doc = Doc.new()
    ref = SharedType.observe(Doc.get_text(doc, "t"))
    :ok = Yex.apply_update_v2(doc, bin(@text_format_v2))

    assert_receive {:observe_event, ^ref, %Yex.TextEvent{delta: delta}, _origin, _metadata}
    assert [%{insert: "ab", attributes: %{"size" => :NaN}}] == delta
  end

  describe "writes" do
    for {value, hex} <- @map_values do
      test "#{inspect(value)} is stored as Yjs stores it" do
        doc = Doc.with_options(%Doc.Options{client_id: 7})
        Map.set(Doc.get_map(doc, "m"), "x", unquote(value))
        assert bin(unquote(hex)) == Yex.encode_state_as_update!(doc)
      end
    end

    test "a value read from one doc is copied into another without a change" do
      # getMap('m').set('o', { a: [Infinity, -Infinity, NaN] })
      update = bin("010107002801016d016f017601016175037c7f8000007cff8000007b7ff800000000000000")
      doc = Doc.new()
      :ok = Yex.apply_update(doc, update)
      copy = Doc.with_options(%Doc.Options{client_id: 7})
      Map.set(Doc.get_map(copy, "m"), "o", Map.fetch!(Doc.get_map(doc, "m"), "o"))
      assert update == Yex.encode_state_as_update!(copy)
    end

    test "an array takes them alone, in a list and in a prelim" do
      array = Doc.get_array(Doc.new(), "a")
      Array.push(array, :NaN)
      Array.insert_list(array, 1, [:inf, [:"-inf"]])
      Array.push(array, Yex.ArrayPrelim.from([:NaN]))
      assert [:NaN, :inf, [:"-inf"], [:NaN]] == Array.to_json(array)
    end

    test "a text format and an embed take them" do
      text = Doc.get_text(Doc.new(), "t")
      Text.insert(text, 0, "ab", %{"size" => :NaN})
      Text.insert_embed(text, 2, %{"w" => :inf})

      assert [%{insert: "ab", attributes: %{"size" => :NaN}}, %{insert: %{"w" => :inf}}] ==
               Text.to_delta(text)
    end

    test "an update keeps them in an embed or a format in v2, and has null there in v1" do
      doc = Doc.new()
      Text.insert_embed(Doc.get_text(doc, "t"), 0, %{"w" => :inf}, %{"size" => :NaN})

      {:ok, v2} = Yex.encode_state_as_update_v2(doc)
      copy = Doc.new()
      :ok = Yex.apply_update_v2(copy, v2)

      assert [%{insert: %{"w" => :inf}, attributes: %{"size" => :NaN}}] ==
               Text.to_delta(Doc.get_text(copy, "t"))

      # (a format that is null is no format)
      copy = doc_from(Base.encode16(Yex.encode_state_as_update!(doc), case: :lower))
      assert [%{insert: %{"w" => nil}}] == Text.to_delta(Doc.get_text(copy, "t"))
    end

    test "an awareness state holds JSON, where they are nil" do
      {:ok, awareness} = Awareness.new(Doc.new())
      Awareness.set_local_state(awareness, %{"n" => [:NaN, :inf, :"-inf"]})
      assert %{"n" => [nil, nil, nil]} == Awareness.get_local_state(awareness)
    end

    # (so it was before these were accepted)
    test "any other atom is refused" do
      map = Doc.get_map(Doc.new(), "m")

      for atom <- [:nan, :infinity, :neg_infinity] do
        assert_raise ErlangError, ~r/invalid_variant/, fn -> Map.set(map, "x", atom) end
      end
    end
  end

  test "Yex.LocalDoc reads and writes the same values" do
    for {value, hex} <- @map_values do
      {:ok, local} = LocalDoc.apply_update(LocalDoc.new(), bin(hex))
      assert {:ok, value} == LocalDoc.Map.fetch(local, LocalDoc.map("m"), "x")

      written = LocalDoc.new(client_id: 7) |> LocalDoc.Map.set(LocalDoc.map("m"), "x", value)
      assert bin(hex) == LocalDoc.encode_state_as_update!(written)
    end
  end

  # The events of `frame` applied over `base`, observed from the root map.
  defp events(base, frame) when is_binary(base), do: events(doc_from(base), frame)

  defp events(%Doc{} = doc, frame) do
    ref = SharedType.observe_deep(Doc.get_map(doc, "m"))
    :ok = Doc.transaction(doc, fn -> Yex.apply_update(doc, bin(frame)) end)
    assert_receive {:observe_deep_event, ^ref, events, _origin, _metadata}
    events
  end

  defp only_keys(events), do: Enum.map(events, &%Yex.MapEvent{keys: &1.keys})

  defp doc_from(hex) do
    doc = Doc.new()
    :ok = Yex.apply_update(doc, bin(hex))
    doc
  end

  defp bin(hex), do: Base.decode16!(hex, case: :lower)
end
