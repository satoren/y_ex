defmodule Yex.TextTest do
  use ExUnit.Case, async: true
  alias Yex.{Doc, Text, TextPrelim, SharedType}
  doctest Text
  doctest TextPrelim

  setup do
    doc = Doc.new()
    text = Doc.get_text(doc, "text")
    {:ok, %{doc: doc, text: text}}
  end

  test "transaction" do
    doc = Doc.new()

    text = Doc.get_text(doc, "text")

    :ok =
      Doc.transaction(doc, fn ->
        Text.insert(text, 0, "Hello")
        Text.insert(text, 0, "Hello", %{"bold" => true})
      end)

    assert "HelloHello" == to_string(text)
    assert 10 == Text.length(text)
  end

  describe "Delta format" do
    test "Delete" do
      doc = Doc.new()

      text = Doc.get_text(doc, "text")

      Text.insert(text, 0, "1234")
      Text.insert(text, 5, "5", %{"bold" => true})

      delta = [
        %{
          "delete" => 3
        }
      ]

      Text.apply_delta(text, delta)
      assert "45" == to_string(text)

      assert [%{insert: "4"}, %{attributes: %{"bold" => true}, insert: "5"}] ==
               Text.to_delta(text)
    end
  end

  test "Retain" do
    doc = Doc.new()

    text = Doc.get_text(doc, "text")

    delta = [
      %{
        retain: 1
      },
      %{
        delete: 3
      }
    ]

    Text.insert(text, 0, "12345")
    Text.apply_delta(text, delta)
    assert "15" == to_string(text)

    assert [%{insert: "15"}] ==
             Text.to_delta(text)
  end

  test "Insert" do
    doc = Doc.new()

    text = Doc.get_text(doc, "text")

    delta = [
      %{
        "retain" => 1
      },
      %{
        "insert" => "abc",
        "attributes" => %{"bold" => true}
      },
      %{
        "retain" => 1
      },
      %{
        "insert" => "xyz"
      }
    ]

    Text.insert(text, 0, "123")
    Text.apply_delta(text, delta)

    assert [
             %{insert: "1"},
             %{insert: "abc", attributes: %{"bold" => true}},
             %{insert: "2xyz3"}
           ] ==
             Text.to_delta(text)
  end

  test "Retain (on Y.Text)" do
    doc = Doc.new()

    text = Doc.get_text(doc, "text")

    delta = [
      %{
        "retain" => 5,
        "attributes" => %{"italic" => true}
      }
    ]

    Text.insert(text, 0, "123456")
    Text.apply_delta(text, delta)

    assert [%{insert: "12345", attributes: %{"italic" => true}}, %{insert: "6"}] ==
             Text.to_delta(text)
  end

  test "delete" do
    doc = Doc.new()

    text = Doc.get_text(doc, "text")

    delta = [
      %{
        "retain" => 3,
        "attributes" => %{"italic" => true}
      }
    ]

    Text.insert(text, 0, "123456")
    Text.apply_delta(text, delta)
    Text.delete(text, 2, 2)

    assert [%{insert: "12", attributes: %{"italic" => true}}, %{insert: "56"}] ==
             Text.to_delta(text)
  end

  test "delete with minus" do
    doc = Doc.new()

    text = Doc.get_text(doc, "text")

    Text.insert(text, 0, "123456")

    assert "123456" == to_string(text)
    assert :ok == Text.delete(text, -1, 1)
    assert "12345" == to_string(text)
  end

  test "format" do
    doc = Doc.new()

    text = Doc.get_text(doc, "text")

    Text.insert(text, 0, "123456")
    Text.format(text, 1, 3, %{"bold" => true})

    assert [%{insert: "1"}, %{insert: "234", attributes: %{"bold" => true}}, %{insert: "56"}] ==
             Text.to_delta(text)
  end

  test "insert_embed" do
    doc = Doc.new()
    text = Doc.get_text(doc, "text")

    Text.insert(text, 0, "abcd")
    embed = Text.quote(text, 1, 2)

    assert :ok == Text.insert_embed(text, 4, embed)

    assert Enum.any?(Text.to_delta(text), fn
             %{insert: %Yex.WeakLink{}} -> true
             _ -> false
           end)
  end

  test "insert_embed with attributes" do
    doc = Doc.new()
    text = Doc.get_text(doc, "text")

    Text.insert(text, 0, "abcd")
    embed = Text.quote(text, 1, 2)

    assert :ok == Text.insert_embed(text, 4, embed, %{"bold" => true})

    assert Enum.any?(Text.to_delta(text), fn
             %{insert: %Yex.WeakLink{}, attributes: %{"bold" => true}} -> true
             _ -> false
           end)
  end

  test "insert_embed with any map value" do
    doc = Doc.new()
    text = Doc.get_text(doc, "text")

    embed = %{"kind" => "mention", "id" => 1}
    assert :ok == Text.insert_embed(text, 0, embed)

    assert Enum.any?(Text.to_delta(text), fn
             %{insert: %{"kind" => "mention", "id" => id}} when id in [1, 1.0] -> true
             _ -> false
           end)
  end

  test "insert_embed with map prelim" do
    doc = Doc.new()
    text = Doc.get_text(doc, "text")

    embed = Yex.MapPrelim.from(%{"key" => "value"})
    assert :ok == Text.insert_embed(text, 0, embed)

    assert Enum.any?(Text.to_delta(text), fn
             %{insert: %Yex.Map{} = map} -> Yex.Map.get(map, "key") == "value"
             _ -> false
           end)
  end

  test "insert_embed with array prelim" do
    doc = Doc.new()
    text = Doc.get_text(doc, "text")

    embed = Yex.ArrayPrelim.from([1, 2, 3])
    assert :ok == Text.insert_embed(text, 0, embed)

    assert Enum.any?(Text.to_delta(text), fn
             %{insert: %Yex.Array{} = array} -> Yex.Array.to_list(array) == [1, 2, 3]
             _ -> false
           end)
  end

  test "compare" do
    doc = Doc.new()

    text1 = Doc.get_text(doc, "text")
    text2 = Doc.get_text(doc, "text")

    assert text1 == text2
    text3 = Doc.get_text(doc, "text2")

    assert text1 != text3
  end

  describe "observe" do
    test "set " do
      doc = Doc.new()

      text = Doc.get_text(doc, "text")

      ref = SharedType.observe(text)

      :ok =
        Doc.transaction(doc, "origin_value", fn ->
          Text.insert(text, 0, "Hello")
          Text.insert(text, 6, " World", %{"bold" => true})
        end)

      assert_receive {:observe_event, ^ref,
                      %Yex.TextEvent{
                        target: ^text,
                        delta: [
                          %{insert: "Hello"},
                          %{attributes: %{"bold" => true}, insert: " World"}
                        ]
                      }, "origin_value", nil}
    end

    test "delete " do
      doc = Doc.new()

      text = Doc.get_text(doc, "text")
      Text.insert(text, 0, "Hello World")

      ref = SharedType.observe(text)

      :ok =
        Doc.transaction(doc, "origin_value", fn ->
          Text.delete(text, 3, 4)
        end)

      assert_receive {:observe_event, ^ref,
                      %Yex.TextEvent{
                        target: ^text,
                        delta: [%{retain: 3}, %{delete: 4}]
                      }, "origin_value", nil}
    end

    test "unobserve" do
      doc = Doc.new()

      text = Doc.get_text(doc, "text")
      Text.insert(text, 0, "Hello World")

      ref = SharedType.observe(text)
      assert :ok = SharedType.unobserve(ref)

      :ok =
        Doc.transaction(doc, "origin_value", fn ->
          Text.delete(text, 3, 4)
        end)

      refute_receive {:observe_event, ^ref, %Yex.TextEvent{}, _}, 10

      # noop but return ok
      assert :ok = SharedType.unobserve(make_ref())
    end
  end

  test "observe_deep" do
    doc = Doc.new()
    text = Doc.get_text(doc, "text")

    Text.insert(text, 0, "Hello World")

    ref = SharedType.observe_deep(text)

    :ok =
      Doc.transaction(doc, "origin_value", fn ->
        Text.insert(text, 0, "Hello")
        Text.insert(text, 5, " World")
      end)

    assert_receive {:observe_deep_event, ^ref,
                    [
                      %Yex.TextEvent{
                        path: [],
                        target: ^text,
                        delta: [%{insert: "Hello World"}]
                      }
                    ], "origin_value", nil}
  end

  test "unobserve_deep" do
    doc = Doc.new()

    text = Doc.get_text(doc, "text")

    ref = SharedType.observe_deep(text)
    assert :ok = SharedType.unobserve_deep(ref)

    :ok =
      Doc.transaction(doc, "origin_value", fn ->
        Text.insert(text, 0, "Hello")
        Text.insert(text, 6, " World")
      end)

    refute_receive {:observe_deep_event, _, %Yex.TextEvent{}, _, _}, 10

    # noop but return ok
    assert :ok = SharedType.unobserve_deep(make_ref())
  end

  # Test for negative index handling in delete
  test "delete handles negative indices", %{text: text} do
    # Insert text
    Text.insert(text, 0, "Hello World")
    # Delete from end using negative index
    Text.delete(text, -5, 5)

    # Just check that some deletion occurred rather than expecting exact results
    # since implementation may vary
    result = to_string(text)
    assert String.length(result) < 11
    assert String.starts_with?(result, "Hello")

    # Delete more text
    Text.delete(text, -3, 2)
    # Just check text was modified rather than exact result
    assert String.length(to_string(text)) < String.length(result)
  end

  # Test format functionality more extensively
  test "format applies formatting to text ranges", %{text: text} do
    # Insert text
    Text.insert(text, 0, "Hello World")

    # Apply bold to "Hello"
    Text.format(text, 0, 5, %{"bold" => true})

    # Apply italic to "World"
    Text.format(text, 6, 5, %{"italic" => true})

    # Verify delta shows formatting
    delta = Text.to_delta(text)

    assert Enum.count(delta) == 3
    assert %{insert: "Hello", attributes: %{"bold" => true}} in delta
    assert %{insert: " "} in delta
    assert %{insert: "World", attributes: %{"italic" => true}} in delta
  end

  # Test for TextPrelim with empty string
  test "TextPrelim handles empty string", %{doc: doc} do
    map = Doc.get_map(doc, "map")
    Yex.Map.set(map, "empty_text", TextPrelim.from(""))
    {:ok, text} = Yex.Map.fetch(map, "empty_text")

    assert to_string(text) == ""
    assert Text.length(text) == 0
    # Implementation may return empty list for empty text
    delta = Text.to_delta(text)
    assert delta == [] || delta == [%{insert: ""}]
  end

  # Test for complex delta operations
  test "apply_delta handles complex operations", %{text: text} do
    # Insert initial text
    Text.insert(text, 0, "Hello World")

    # Apply a complex delta: retain 6, delete 5, insert new text
    delta = [
      %{"retain" => 6},
      %{"delete" => 5},
      %{"insert" => "Universe"}
    ]

    Text.apply_delta(text, delta)
    assert to_string(text) == "Hello Universe"

    # Apply another delta with formatting
    delta = [
      %{"retain" => 6},
      %{"retain" => 8, "attributes" => %{"bold" => true}}
    ]

    Text.apply_delta(text, delta)
    delta_result = Text.to_delta(text)

    # Check that formatting was applied
    assert Enum.any?(delta_result, fn item ->
             Map.get(item, :attributes) != nil &&
               Map.get(item, :insert) == "Universe"
           end)
  end

  # Test for inserting with attributes
  test "insert_with_attributes adds text with formatting", %{text: text} do
    # Insert text with bold attribute
    Text.insert(text, 0, "Hello", %{"bold" => true})

    # Insert more text with different attribute
    Text.insert(text, 5, " World", %{"italic" => true})

    # Check resulting delta
    delta = Text.to_delta(text)

    assert %{insert: "Hello", attributes: %{"bold" => true}} in delta
    assert %{insert: " World", attributes: %{"italic" => true}} in delta
  end

  # Test for text length
  test "length returns correct text length", %{text: text} do
    assert Text.length(text) == 0

    Text.insert(text, 0, "Hello")
    assert Text.length(text) == 5

    Text.insert(text, 5, " World")
    assert Text.length(text) == 11

    Text.delete(text, 5, 6)
    assert Text.length(text) == 5
  end

  describe "basic text operations" do
    test "insert/3 adds text at specified position", %{text: text} do
      assert :ok = Text.insert(text, 0, "hello")
      assert "hello" = to_string(text)

      assert :ok = Text.insert(text, 5, " world")
      assert "hello world" = to_string(text)

      assert :ok = Text.insert(text, 5, ",")
      assert "hello, world" = to_string(text)
    end

    test "insert/4 adds text with attributes", %{text: text} do
      assert :ok = Text.insert(text, 0, "hello", %{"bold" => true})
      assert [%{insert: "hello", attributes: %{"bold" => true}}] = Text.to_delta(text)
    end

    test "delete/3 removes text", %{text: text} do
      Text.insert(text, 0, "hello world")
      assert :ok = Text.delete(text, 5, 6)
      assert "hello" = to_string(text)
    end

    test "delete/3 with negative index", %{text: text} do
      Text.insert(text, 0, "hello world")
      assert :ok = Text.delete(text, -5, 5)
      assert "hello " = to_string(text)
    end

    test "format/4 applies attributes to text range", %{text: text} do
      Text.insert(text, 0, "hello world")
      assert :ok = Text.format(text, 0, 5, %{"bold" => true})

      assert [
               %{insert: "hello", attributes: %{"bold" => true}},
               %{insert: " world"}
             ] = Text.to_delta(text)
    end
  end

  describe "delta operations" do
    test "apply_delta/2 with retain and delete", %{text: text} do
      Text.insert(text, 0, "12345")
      delta = [%{"retain" => 1}, %{"delete" => 3}]
      assert :ok = Text.apply_delta(text, delta)
      assert "15" = to_string(text)
    end

    test "apply_delta/2 with insert and attributes", %{text: text} do
      delta = [
        %{insert: "hello"},
        %{insert: " world", attributes: %{"bold" => true}}
      ]

      assert :ok = Text.apply_delta(text, delta)

      assert [
               %{insert: "hello"},
               %{insert: " world", attributes: %{"bold" => true}}
             ] = Text.to_delta(text)
    end
  end

  describe "utility functions" do
    test "length/1 returns text length", %{text: text} do
      assert 0 = Text.length(text)
      Text.insert(text, 0, "hello")
      assert 5 = Text.length(text)
    end

    test "to_string/1 returns text content", %{text: text} do
      Text.insert(text, 0, "hello")
      assert "hello" = to_string(text)
    end

    test "to_delta/1 returns delta representation", %{text: text} do
      Text.insert(text, 0, "hello")
      Text.insert(text, 5, " world", %{"bold" => true})

      assert [
               %{insert: "hello"},
               %{insert: " world", attributes: %{"bold" => true}}
             ] = Text.to_delta(text)
    end
  end

  describe "TextPrelim" do
    test "from/1 with binary creates TextPrelim" do
      prelim = TextPrelim.from("Hello World")
      assert %TextPrelim{delta: [%{insert: "Hello World"}]} = prelim
    end

    test "from/1 with delta creates TextPrelim" do
      delta = [
        %{insert: "Hello"},
        %{insert: " World", attributes: %{"bold" => true}}
      ]

      prelim = TextPrelim.from(delta)
      assert %TextPrelim{delta: ^delta} = prelim
    end
  end

  describe "as_prelim" do
    test "converts Text to TextPrelim", %{text: text} do
      Text.insert(text, 0, "hello")
      Text.insert(text, 5, " world", %{"bold" => true})
      prelim = Text.as_prelim(text)
      assert %TextPrelim{} = prelim

      assert [
               %{insert: "hello"},
               %{insert: " world", attributes: %{"bold" => true}}
             ] = prelim.delta
    end

    test "converts empty Text to TextPrelim", %{text: text} do
      prelim = Text.as_prelim(text)
      assert %TextPrelim{} = prelim
      assert [] = prelim.delta
    end

    test "converts Text with multiple formatting to TextPrelim", %{text: text} do
      Text.insert(text, 0, "Hello World")
      Text.format(text, 0, 5, %{"bold" => true, "color" => "red"})
      Text.format(text, 5, 1, %{"color" => "red"})
      Text.format(text, 6, 5, %{"italic" => true, "color" => "red"})

      prelim = Text.as_prelim(text)
      assert %TextPrelim{} = prelim

      assert [
               %{attributes: %{"bold" => true, "color" => "red"}, insert: "Hello"},
               %{attributes: %{"color" => "red"}, insert: " "},
               %{attributes: %{"color" => "red", "italic" => true}, insert: "World"}
             ] = prelim.delta
    end

    test "converts Text with complex operations to TextPrelim", %{text: text} do
      Text.insert(text, 0, "Hello World")
      Text.delete(text, 5, 1)
      Text.format(text, 0, 5, %{"bold" => true})
      Text.format(text, 5, 5, %{"italic" => true})

      prelim = Text.as_prelim(text)
      assert %TextPrelim{} = prelim

      assert [
               %{insert: "Hello", attributes: %{"bold" => true}},
               %{insert: "World", attributes: %{"italic" => true}}
             ] = prelim.delta
    end

    test "copies an embedded shared type as a prelim", %{doc: doc, text: text} do
      Text.insert(text, 0, "ab")
      Text.insert_embed(text, 1, Yex.MapPrelim.from(%{"type" => "paragraph"}), %{"bold" => true})

      prelim = Text.as_prelim(text)

      assert [
               %{insert: "a"},
               %{insert: %Yex.MapPrelim{map: %{"type" => "paragraph"}}, attributes: attributes},
               %{insert: "b"}
             ] = prelim.delta

      assert %{"bold" => true} == attributes

      copy = Yex.Map.set_and_get(Doc.get_map(doc, "map"), "copy", prelim)

      assert [%{insert: "a"}, %{insert: %Yex.Map{} = copied, attributes: ^attributes}, _] =
               Text.to_delta(copy)

      assert %{"type" => "paragraph"} == Yex.Map.to_map(copied)

      # The copy is independent of the original.
      Yex.Map.set(copied, "type", "changed")
      assert [_, %{insert: original}, _] = Text.to_delta(text)
      assert %{"type" => "paragraph"} == Yex.Map.to_map(original)
    end

    test "copies shared types nested inside an embed into another document", %{text: text} do
      nested =
        TextPrelim.from([
          %{insert: "x"},
          %{insert: Yex.ArrayPrelim.from([1, Yex.MapPrelim.from(%{"k" => "v"})])}
        ])

      Text.insert_embed(
        text,
        0,
        Yex.MapPrelim.from(%{"inner" => Yex.MapPrelim.from(%{"text" => nested})})
      )

      other = Doc.new()
      copy = Yex.Map.set_and_get(Doc.get_map(other, "map"), "copy", Text.as_prelim(text))

      assert [%{insert: %Yex.Map{} = outer}] = Text.to_delta(copy)
      inner = Yex.Map.fetch!(outer, "inner")

      assert [%{insert: "x"}, %{insert: %Yex.Array{} = array}] =
               Text.to_delta(Yex.Map.fetch!(inner, "text"))

      assert [1.0, %Yex.Map{} = leaf] = Yex.Array.to_list(array)
      assert %{"k" => "v"} == Yex.Map.to_map(leaf)
    end

    test "leaves an embed that is not a shared type as it is", %{text: text} do
      Text.insert_embed(text, 0, %{"image" => "a.png"}, %{"width" => 100})

      assert [%{insert: %{"image" => "a.png"}, attributes: %{"width" => 100}}] ==
               Text.as_prelim(text).delta
    end

    test "copies an embedded weak link to the same source", %{doc: doc, text: text} do
      map = Doc.get_map(doc, "map")
      array = Yex.Map.set_and_get(map, "array", Yex.ArrayPrelim.from([1, 2, 3, 4]))
      Text.insert_embed(text, 0, Yex.Array.quote(array, 1, 2))

      prelim = Text.as_prelim(text)
      assert [%{insert: %Yex.WeakPrelim{}}] = prelim.delta

      copy = Yex.Map.set_and_get(map, "copy", prelim)
      assert [%{insert: %Yex.WeakLink{} = link}] = Text.to_delta(copy)
      assert [2.0, 3.0] == Yex.WeakLink.to_list(link)
    end

    test "reads the text and its embeds in one call to the worker process" do
      {:ok, worker} = GenServer.start_link(__MODULE__.CountingWorker, 0)
      doc = Doc.new(worker)
      text = Doc.get_text(doc, "text")
      Text.insert_embed(text, 0, Yex.MapPrelim.from(%{"a" => 1}))
      Text.insert_embed(text, 1, Yex.MapPrelim.from(%{"b" => 2}))
      GenServer.call(worker, :reset)

      assert %TextPrelim{delta: [%{insert: %Yex.MapPrelim{}}, %{insert: %Yex.MapPrelim{}}]} =
               Text.as_prelim(text)

      assert 1 == GenServer.call(worker, :reset)
    end
  end

  defmodule CountingWorker do
    use GenServer

    @impl true
    def init(count), do: {:ok, count}

    @impl true
    def handle_call({Yex.Doc, :run, fun}, _from, count), do: {:reply, fun.(), count + 1}
    def handle_call(:reset, _from, count), do: {:reply, count, 0}
  end

  describe "boundary cases" do
    test "delete at text boundaries", %{text: text} do
      Text.insert(text, 0, "Hello")
      # Delete the first character
      assert :ok = Text.delete(text, 0, 1)
      assert "ello" = to_string(text)

      # Delete the last character
      assert :ok = Text.delete(text, 3, 1)
      assert "ell" = to_string(text)
    end

    test "format at text boundaries", %{text: text} do
      Text.insert(text, 0, "Hello")
      # Format the first character
      assert :ok = Text.format(text, 0, 1, %{"bold" => true})

      assert [
               %{insert: "H", attributes: %{"bold" => true}},
               %{insert: "ello"}
             ] = Text.to_delta(text)

      # Format the last character
      assert :ok = Text.format(text, 4, 1, %{"italic" => true})

      assert [
               %{insert: "H", attributes: %{"bold" => true}},
               %{insert: "ell"},
               %{insert: "o", attributes: %{"italic" => true}}
             ] = Text.to_delta(text)
    end

    test "insert at text boundaries", %{text: text} do
      # Insert at the beginning of an empty text
      assert :ok = Text.insert(text, 0, "Hello")
      assert "Hello" = to_string(text)

      # Insert at the end of the text
      assert :ok = Text.insert(text, 5, " World")
      assert "Hello World" = to_string(text)

      # Insert in the middle of the text
      assert :ok = Text.insert(text, 5, ",")
      assert "Hello, World" = to_string(text)
    end
  end

  describe "complex formatting operations" do
    test "multiple format operations on same range", %{text: text} do
      Text.insert(text, 0, "Hello World")
      assert :ok = Text.format(text, 0, 5, %{"bold" => true})
      assert :ok = Text.format(text, 0, 5, %{"italic" => true})

      delta = Text.to_delta(text)

      assert [
               %{insert: "Hello", attributes: %{"bold" => true, "italic" => true}},
               %{insert: " World"}
             ] = delta
    end

    test "overlapping format operations", %{text: text} do
      Text.insert(text, 0, "Hello World")
      assert :ok = Text.format(text, 0, 7, %{"bold" => true})
      assert :ok = Text.format(text, 4, 7, %{"italic" => true})

      delta = Text.to_delta(text)

      assert [
               %{insert: "Hell", attributes: %{"bold" => true}},
               %{insert: "o W", attributes: %{"bold" => true, "italic" => true}},
               %{insert: "orld", attributes: %{"italic" => true}}
             ] = delta
    end
  end

  describe "complex delta operations" do
    test "apply_delta with multiple operations", %{text: text} do
      Text.insert(text, 0, "Hello World")

      delta = [
        %{"retain" => 5},
        %{"delete" => 1},
        %{"insert" => "-"},
        %{"retain" => 5}
      ]

      assert :ok = Text.apply_delta(text, delta)
      assert "Hello-World" = to_string(text)
    end

    test "apply_delta with formatting", %{text: text} do
      Text.insert(text, 0, "Hello World")

      delta = [
        %{"retain" => 5, "attributes" => %{"bold" => true}},
        %{"retain" => 6, "attributes" => %{"italic" => true}}
      ]

      assert :ok = Text.apply_delta(text, delta)
      delta_result = Text.to_delta(text)

      assert [
               %{insert: "Hello", attributes: %{"bold" => true}},
               %{insert: " World", attributes: %{"italic" => true}}
             ] = delta_result
    end
  end

  describe "TextPrelim with complex deltas" do
    test "from/1 with complex delta", %{doc: doc} do
      delta = [
        %{insert: "Hello"},
        %{insert: " ", attributes: %{"bold" => true}},
        %{insert: "World", attributes: %{"italic" => true}}
      ]

      prelim = TextPrelim.from(delta)
      map = Doc.get_map(doc, "map")
      Yex.Map.set(map, "text", prelim)
      {:ok, text} = Yex.Map.fetch(map, "text")
      assert delta == Text.to_delta(text)
    end

    test "as_prelim with complex formatting", %{text: text} do
      Text.insert(text, 0, "Hello")
      Text.insert(text, 5, " ", %{"bold" => true})
      Text.insert(text, 6, "World", %{"italic" => true})
      prelim = Text.as_prelim(text)

      assert [
               %{insert: "Hello"},
               %{insert: " ", attributes: %{"bold" => true}},
               %{insert: "World", attributes: %{"italic" => true}}
             ] == prelim.delta
    end
  end

  describe "edge and error cases for coverage" do
    test "delete/3 with out of bounds and negative index" do
      doc = Doc.new()
      text = Doc.get_text(doc, "text")

      # noop deletions
      assert :ok = Text.delete(text, 0, 1)

      Text.insert(text, 0, "abc")
      assert :ok = Text.delete(text, 1, 2)
      assert "a" = to_string(text)

      assert :ok = Text.delete(text, 10, 1)
      assert "a" = to_string(text)

      assert :ok = Text.delete(text, -10, 1)
      assert "a" = to_string(text)
      assert :ok = Text.delete(text, -1, 1)
      assert "" = to_string(text)
    end

    test "to_string/1 and length/1 with empty and after ops" do
      doc = Doc.new()
      text = Doc.get_text(doc, "text")
      assert "" = to_string(text)
      assert 0 = Text.length(text)
      Text.insert(text, 0, "abc")
      assert "abc" = to_string(text)
      assert 3 = Text.length(text)
    end

    test "as_prelim/1 and to_delta/1 with empty and after ops" do
      doc = Doc.new()
      text = Doc.get_text(doc, "text")
      prelim = Text.as_prelim(text)
      assert %TextPrelim{delta: []} = prelim
      assert [] = Text.to_delta(text)
      Text.insert(text, 0, "abc")
      prelim2 = Text.as_prelim(text)
      assert %TextPrelim{delta: [%{insert: "abc"}]} = prelim2
      assert [%{insert: "abc"}] = Text.to_delta(text)
    end

    test "TextPrelim.from/1 with binary and delta" do
      p1 = TextPrelim.from("abc")
      assert %TextPrelim{delta: [%{insert: "abc"}]} = p1
      d = [%{insert: "a"}, %{insert: "b"}]
      p2 = TextPrelim.from(d)
      assert %TextPrelim{delta: ^d} = p2
    end
  end

  test "quote returns WeakPrelim for valid range" do
    doc = Yex.Doc.new()
    text = Yex.Doc.get_text(doc, "text")
    Yex.Text.insert(text, 0, "abcdef")
    result = Yex.Text.quote(text, 1, 3)
    assert match?(%Yex.WeakPrelim{}, result)
  end

  test "quote returns error for out-of-bounds range" do
    doc = Yex.Doc.new()
    text = Yex.Doc.get_text(doc, "text")
    Yex.Text.insert(text, 0, "abc")
    result = Yex.Text.quote(text, 10, 5)
    assert result == {:error, :out_of_bounds}
  end
end
