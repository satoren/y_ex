defmodule Yex.MalformedInputTest do
  # Malformed (possibly malicious) payloads: they must be rejected with an error, quickly
  # and without using much memory, and leave the document as it was. Most inputs come from
  # yrs/tests/malformed_input.rs (y-crdt/y-crdt#787).
  use ExUnit.Case, async: true
  alias Yex.{LocalApi, LocalDoc}
  alias Yex.LocalApi.{Array, Doc, Text}

  @max_u32 <<0xFF, 0xFF, 0xFF, 0xFF, 0x0F>>

  # 2^32 GC structs in 27 bytes: the info column repeats GC, the length column repeats 1
  @v2_gc_bomb <<0, 0, 1, 1, 0, 0, 1, 0, 1, 0, 0, 0, 6, 0x41, 0xFD, 0xFF, 0xFF, 0xFF, 0x0F, 1>> <>
                @max_u32 <> <<0, 0>>

  # one struct with JSON content of 2^32 - 2 empty strings
  @v2_json_bomb <<0, 0, 1, 1, 0, 0, 1, 2, 7, 0, 0x40, 0xFD, 0xFF, 0xFF, 0xFF, 0x0F, 1, 1, 0, 5,
                  0xBE, 0xFF, 0xFF, 0xFF, 0x1F, 1, 1, 0, 0>>

  # runs `fun` in a process that is killed when its heap passes 64 MB of words
  defp limited(fun) do
    task =
      Task.async(fn ->
        Process.flag(:max_heap_size, %{size: 8_000_000, kill: true, error_logger: false})
        fun.()
      end)

    Task.await(task, 10_000)
  end

  defp new_doc(id \\ 9), do: Doc.new(client_id: id)

  defp abc_doc do
    doc = new_doc(1)
    Text.insert(Doc.get_text(doc, "t"), 0, "abc")
    doc
  end

  defp assert_rejected(doc, update, apply \\ &LocalApi.apply_update/2) do
    before = LocalApi.encode_state_as_update!(doc)
    assert {:error, {:encoding_exception, _}} = apply.(doc, update)
    assert LocalApi.encode_state_as_update!(doc) == before
    assert LocalApi.pending_update(doc) == nil
  end

  # client 1, one ContentAny struct in the root array "a", holding `any`
  defp any_update(any), do: <<1, 1, 1, 0, 8, 1, 1, ?a, 1>> <> any <> <<0>>
  defp nested_array(n), do: :binary.copy(<<117, 1>>, n) <> <<126>>
  defp nested_map(n), do: :binary.copy(<<118, 1, 1, ?k>>, n) <> <<126>>

  describe "clock overflow" do
    # client 1: GC of length 2 at clock 2^32 - 2, then "x" in the root text "t"
    @overflow <<1, 2, 1, 0xFE, 0xFF, 0xFF, 0xFF, 0x0F, 0, 2, 4, 1, 1, ?t, 1, ?x, 0>>

    test "between structs" do
      doc = abc_doc()
      assert_rejected(doc, @overflow)
      assert Text.to_string(Doc.get_text(doc, "t")) == "abc"
      assert_rejected(new_doc(), @overflow)
    end

    test "inside a struct" do
      update = <<1, 1, 1, 0xFC, 0xFF, 0xFF, 0xFF, 0x0F, 4, 1, 1, ?t, 8, "xxxxxxxx", 0>>
      doc = abc_doc()
      assert_rejected(doc, update)
      assert Text.to_string(Doc.get_text(doc, "t")) == "abc"
    end

    test "in GC, deleted and skip lengths" do
      for head <- [<<0>>, <<10>>, <<1, 1, 1, ?t>>] do
        # clock 1 + (2^32 - 1)
        assert_rejected(new_doc(), <<1, 1, 1, 1>> <> head <> @max_u32 <> <<0>>)
      end
    end

    test "in delete sets" do
      assert_rejected(abc_doc(), <<0, 1, 1, 1>> <> @max_u32 <> <<2>>)
      assert {:error, _} = LocalDoc.Snapshot.decode(<<1, 1, 1>> <> @max_u32 <> <<2, 0>>)

      v2_empty = <<0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0>>
      assert :ok = LocalApi.apply_update(new_doc(), v2_empty <> <<0, 0>>, :v2)
      update = v2_empty <> <<0, 1, 1, 1>> <> @max_u32 <> <<1>>
      assert_rejected(new_doc(), update, &LocalApi.apply_update(&1, &2, :v2))
    end

    test "structs up to the last clock are accepted" do
      for head <- [<<0>>, <<1, 1, 1, ?t>>] do
        limited(fn ->
          doc = new_doc()
          assert :ok = LocalApi.apply_update(doc, <<1, 1, 1, 0>> <> head <> @max_u32 <> <<0>>)
          assert {%{1 => 0xFFFFFFFF}, ""} = Yex.Pure.Update.decode_sv(sv(doc))
          assert {:ok, update} = LocalApi.encode_state_as_update(doc)
          assert :ok = LocalApi.apply_update(new_doc(), update)
        end)
      end
    end

    defp sv(doc), do: LocalApi.encode_state_vector(doc)
  end

  describe "v2 element limit" do
    test "structs" do
      limited(fn ->
        for doc <- [new_doc(), abc_doc()] do
          assert_rejected(doc, @v2_gc_bomb, &LocalApi.apply_update(&1, &2, :v2))
        end
      end)

      limited(fn ->
        assert {:error, _} = LocalDoc.Update.merge([@v2_gc_bomb], :v2)
        assert {:error, _} = LocalDoc.Update.to_v1(@v2_gc_bomb)
        assert {:error, _} = LocalDoc.Update.state_vector(@v2_gc_bomb, :v2)
      end)
    end

    test "JSON values" do
      limited(fn ->
        for doc <- [new_doc(), abc_doc()] do
          assert_rejected(doc, @v2_json_bomb, &LocalApi.apply_update(&1, &2, :v2))
        end
      end)
    end

    test "many empty shared types stay within it" do
      # client 1: 20_000 maps in the root array "array", 0 to 19_999
      n = 20_000

      structs =
        for i <- 0..(n - 1) do
          if i == 0,
            do: <<7, 1, 5, "array", 1>>,
            else: [<<0x87, 1>>, Yex.Pure.Lib0.var_uint(i - 1), <<1>>]
        end

      v1 = IO.iodata_to_binary([1, Yex.Pure.Lib0.var_uint(n), 1, 0, structs, 0])
      v2 = Yex.Pure.UpdateV2.from_v1(v1)
      assert byte_size(v2) < 100

      doc = new_doc()
      assert :ok = LocalApi.apply_update(doc, v2, :v2)
      assert Array.length(Doc.get_array(doc, "array")) == n
    end
  end

  describe "nested values" do
    test "are accepted up to 512 levels" do
      for any <- [nested_array(512), nested_map(512)] do
        doc = new_doc()
        assert :ok = LocalApi.apply_update(doc, any_update(any))
        {:ok, v1} = LocalApi.encode_state_as_update(doc)
        {:ok, v2} = LocalApi.encode_state_as_update(doc, nil, :v2)
        assert :ok = LocalApi.apply_update(new_doc(), v1)
        assert :ok = LocalApi.apply_update(new_doc(), v2, :v2)
      end
    end

    test "are rejected past 512 levels" do
      for n <- [513, 200_000], any <- [nested_array(n), nested_map(n)] do
        assert_rejected(new_doc(), any_update(any))
        assert_rejected(abc_doc(), any_update(any))
      end
    end

    test "are rejected past 512 levels in JSON" do
      embed = fn n ->
        json = String.duplicate("[", n) <> String.duplicate("]", n)

        <<1, 1, 1, 0, 5, 1, 1, ?t>> <>
          IO.iodata_to_binary(Yex.Pure.Lib0.var_string(json)) <> <<0>>
      end

      assert :ok = LocalApi.apply_update(new_doc(), embed.(512))
      assert_rejected(new_doc(), embed.(513))
      assert_rejected(abc_doc(), embed.(100_000))
    end
  end

  test "declared lengths are not allocated up front" do
    limited(fn ->
      assert_rejected(new_doc(), any_update(<<118>> <> @max_u32))
      assert_rejected(new_doc(), any_update(<<117>> <> @max_u32))
      assert {:error, _} = LocalDoc.Update.decode_state_vector(@max_u32)
    end)
  end

  test "overlong variable length integers are rejected" do
    long = :binary.copy(<<0xFF>>, 200_000) <> <<1>>
    assert_rejected(new_doc(), long)
    assert {:error, _} = LocalDoc.Update.decode_state_vector(long)
  end

  test "deeply nested shared types can be deleted" do
    # client 1: 20_000 arrays, each inside the previous one, the first in the root array "a"
    n = 20_000

    structs =
      for i <- 0..(n - 1) do
        if i == 0,
          do: <<7, 1, 1, ?a, 0>>,
          else: [<<7, 0, 1>>, Yex.Pure.Lib0.var_uint(i - 1), <<0>>]
      end

    update = IO.iodata_to_binary([1, Yex.Pure.Lib0.var_uint(n), 1, 0, structs, <<1, 1, 1, 0, 1>>])
    doc = new_doc()
    assert :ok = LocalApi.apply_update(doc, update)
    assert Array.length(Doc.get_array(doc, "a")) == 0
  end

  test "a struct next to a GC struct is garbage collected" do
    doc = new_doc(1)
    Array.insert(Doc.get_array(doc, "arr"), 0, 1)
    update = <<1, 2, 2, 0, 0, 1, 0xC8, 1, 0, 2, 0, 1, 125, 5, 0>>
    assert :ok = LocalApi.apply_update(doc, update)
    assert Array.to_list(Doc.get_array(doc, "arr")) == [1.0]
  end

  test "an update that cannot be integrated does not break encoding" do
    update = <<1, 2, 10, 0, 196, 89, 74, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 29, 1>>
    doc = new_doc(100)
    _ = LocalApi.apply_update(doc, update)
    assert {:ok, _} = LocalApi.encode_state_as_update(doc)
    assert {:ok, _} = LocalApi.encode_state_as_update(doc, nil, :v2)
  end
end
