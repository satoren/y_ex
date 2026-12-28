defmodule Yex.ArgumentTest do
  # What the functions do with arguments that make no sense: raise, and change nothing.
  use ExUnit.Case, async: true
  alias Yex.{LocalApi, LocalAwareness, LocalDoc}
  alias Yex.LocalApi.{Array, Doc, Map, Text, XmlFragment}

  setup do
    doc = Doc.new()
    text = Doc.get_text(doc, "text")
    Text.insert(text, 0, "abcd")
    %{doc: doc, text: text, array: Doc.get_array(doc, "array"), map: Doc.get_map(doc, "map")}
  end

  # A call is refused with `exception`, or because the function of LocalDoc that was called
  # has no clause for the argument. The document is as it was after each.
  defp assert_raises(doc, exception, message, funs) do
    before = LocalApi.encode_state_as_update!(doc)

    for {fun, i} <- Enum.with_index(funs) do
      {error, [{module, _, _, _} | _]} = refused(fun)

      if is_struct(error, FunctionClauseError) do
        assert ["Yex", "LocalDoc" | _] = Module.split(module), "call #{i}: #{inspect(error)}"
      else
        assert %{__struct__: ^exception} = error, "call #{i}: #{inspect(error)}"
        assert Exception.message(error) =~ message, "call #{i}: #{inspect(error)}"
      end

      assert LocalApi.encode_state_as_update!(doc) == before, "call #{i} changed the document"
    end
  end

  defp refused(fun) do
    fun.()
    flunk("the call was accepted")
  rescue
    error in [ExUnit.AssertionError] -> reraise error, __STACKTRACE__
    error -> {error, __STACKTRACE__}
  end

  test "positions and lengths", %{doc: doc, text: text} do
    fragment = Doc.get_xml_fragment(doc, "xml")

    assert_raises(doc, ArgumentError, "argument error", [
      fn -> Text.insert(text, nil, "x") end,
      fn -> Text.insert(text, 1.0, "x") end,
      fn -> Text.insert(text, 2 ** 70, "x") end,
      fn -> Text.insert_embed(text, "1", 1) end,
      fn -> Text.delete(text, 0, nil) end,
      fn -> Text.delete(text, 0, -1) end,
      fn -> Text.delete(text, nil, 1) end,
      fn -> Text.format(text, 0, -1, %{"b" => true}) end,
      fn -> Text.format(text, 0, 2 ** 33, %{"b" => true}) end,
      fn -> Text.format(text, 0.0, 1, %{"b" => true}) end,
      fn -> XmlFragment.fetch(fragment, nil) end
    ])

    # an index past the end is the end
    Text.insert(text, 2 ** 33, "!")
    assert Text.to_string(text) == "abcd!"
  end

  test "text and its attributes", %{doc: doc, text: text} do
    assert_raises(doc, ArgumentError, "argument error", [
      fn -> Text.insert(text, 0, :atom) end,
      fn -> Text.insert(text, 0, ~c"abc") end,
      fn -> Text.insert(text, 0, "x", nil) end,
      fn -> Text.insert(text, 0, "x", b: true) end,
      fn -> Text.insert(text, 0, "x", %{"b" => self()}) end,
      fn -> Text.insert(text, 0, "x", %{1 => true}) end,
      fn -> Text.format(text, 0, 1, []) end
    ])
  end

  test "deltas", %{doc: doc, text: text, map: map} do
    bad = [
      :none,
      %{insert: "x"},
      [nil],
      [%{}],
      [%{move: 1}],
      [%{retain: -1}],
      [%{retain: 1.0}],
      [%{retain: nil}],
      [%{retain: 2 ** 40}],
      [%{delete: -1}],
      [%{delete: "1"}],
      [%{insert: "x", attributes: 1}],
      [%{insert: "x", attributes: %{"b" => self()}}],
      # nothing of a delta is applied when a later operation is bad
      [%{insert: "x"}, %{move: 1}]
    ]

    calls = for delta <- bad, do: fn -> Text.apply_delta(text, delta) end
    assert_raises(doc, ArgumentError, "argument error", calls)

    calls = for delta <- bad, do: fn -> Map.set(map, "t", %Yex.TextPrelim{delta: delta}) end
    assert_raises(doc, ErlangError, "invalid_variant", calls)
  end

  test "values", %{doc: doc, text: text, array: array, map: map} do
    bad = [
      self(),
      :atom,
      {1, 2},
      2 ** 64,
      ~D[2026-01-01],
      %{a: 1},
      %{1 => 2},
      [1 | 2],
      [%{"a" => [self()]}],
      %Yex.WeakPrelim{reference: 1},
      %Yex.ArrayPrelim{list: :none},
      %Yex.MapPrelim{map: [1]}
    ]

    calls =
      for value <- bad,
          fun <- [
            fn -> Array.push(array, value) end,
            fn -> Map.set(map, "k", value) end,
            fn -> Text.insert_embed(text, 0, value) end,
            fn -> Text.apply_delta(text, [%{insert: value}]) end,
            fn -> Array.push(array, Yex.ArrayPrelim.from([value])) end
          ],
          do: fun

    assert_raises(doc, ErlangError, "invalid_variant", calls)

    assert_raises(doc, ArgumentError, "argument error", [
      fn -> Array.insert_list(array, 0, [1, self()]) end,
      fn -> Array.insert_list(array, 0, :none) end
    ])
  end

  test "encoded messages that are no binaries", %{doc: doc} do
    awareness = LocalAwareness.new(1)

    assert_raises(doc, ArgumentError, "argument error", [
      fn -> LocalApi.apply_update(doc, nil) end,
      fn -> LocalApi.apply_update(doc, 1, :v2) end,
      fn -> LocalApi.encode_state_as_update(doc, :none) end,
      fn -> LocalAwareness.apply_update(awareness, nil) end,
      fn -> LocalAwareness.set_local_state(awareness, %{"a" => self()}) end
    ])
  end

  test "options" do
    for option <- [
          guid: 1,
          collection_id: 1,
          offset_kind: :utf8,
          skip_gc: 1,
          auto_load: "yes",
          should_load: :no
        ] do
      name = inspect(elem(option, 0))
      assert_raise ArgumentError, ~r/#{name}/, fn -> LocalDoc.new([option]) end
    end
  end

  test "a document cannot go in, only a Subdoc", %{doc: doc, map: map} do
    for other <- [Yex.Doc.new(), Yex.LocalDoc.new()],
        value <- [other, Yex.MapPrelim.from(%{"doc" => other})] do
      assert_raises(doc, ArgumentError, "Yex.LocalDoc.Subdoc", [
        fn -> Map.set(map, "k", value) end
      ])
    end
  end

  test "an empty JSON path finds nothing", %{doc: doc} do
    assert Doc.json_path(doc, "") == {:ok, []}
  end

  test "errors about malformed bytes do not tell of the code that read them" do
    for update <- [<<1, 1, 1, 0, 15, 1, 1, ?a, 0>>, <<1, 1, 1, 0, 7, 1, 1, ?a, 99, 0>>, "abc"] do
      assert {:error, {:encoding_exception, message}} = LocalApi.apply_update(Doc.new(), update)
      refute message =~ ~r/clause|\{|match/
    end
  end
end
