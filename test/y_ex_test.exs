defmodule YexTest do
  use ExUnit.Case, async: true
  doctest Yex

  describe "apply_update" do
    test "apply_update" do
      doc1 = Yex.Doc.new()

      text1 = Yex.Doc.get_text(doc1, "text")
      Yex.Text.insert(text1, 0, "Hello")

      doc2 = Yex.Doc.new()
      Yex.Doc.get_text(doc2, "text")

      {:ok, state1} = Yex.encode_state_as_update(doc1)
      {:ok, state2} = Yex.encode_state_as_update(doc2)
      :ok = Yex.apply_update(doc1, state2)
      :ok = Yex.apply_update(doc2, state1)
    end

    test "apply_update_v2" do
      doc1 = Yex.Doc.new()

      text1 = Yex.Doc.get_text(doc1, "text")
      Yex.Text.insert(text1, 0, "Hello")

      doc2 = Yex.Doc.new()
      Yex.Doc.get_text(doc2, "text")

      {:ok, state1} = Yex.encode_state_as_update_v2(doc1)
      {:ok, state2} = Yex.encode_state_as_update_v2(doc2)
      :ok = Yex.apply_update_v2(doc1, state2)
      :ok = Yex.apply_update_v2(doc2, state1)
    end

    test "merge_updates above dirty_cutoff" do
      updates =
        for client <- 1..2 do
          doc = Yex.Doc.with_options(%Yex.Doc.Options{client_id: client})
          Yex.Array.push(Yex.Doc.get_array(doc, "a"), String.duplicate("a", 20_000))
          Yex.encode_state_as_update!(doc)
        end

      assert {:ok, merged} = Yex.merge_updates(updates)
      doc = Yex.Doc.new()
      assert :ok = Yex.apply_update(doc, merged)
      assert Yex.Array.length(Yex.Doc.get_array(doc, "a")) == 2
    end

    test "apply_update above dirty_cutoff" do
      doc1 = Yex.Doc.new()
      map1 = Yex.Doc.get_map(doc1, "m")

      Yex.Doc.transaction(doc1, fn ->
        for i <- 1..20_000, do: Yex.Map.set(map1, "k#{i}", i)
      end)

      {:ok, update} = Yex.encode_state_as_update(doc1)
      assert byte_size(update) > Yex.Nif.dirty_cutoff()

      doc2 = Yex.Doc.new()
      {:ok, _} = Yex.Doc.monitor_update(doc2)
      :ok = Yex.apply_update(doc2, update)

      assert map_size(Yex.Map.to_map(Yex.Doc.get_map(doc2, "m"))) == 20_000
      assert_receive {:update_v1, _, nil, ^doc2}
    end
  end

  describe "doc-sized calls above the dirty item limits" do
    setup do
      doc = Yex.Doc.new()
      map = Yex.Doc.get_map(doc, "m")
      array = Yex.Doc.get_array(doc, "a")
      items = Yex.Nif.dirty_encode_items() + 1

      Yex.Doc.transaction(doc, fn ->
        for i <- 1..items, do: Yex.Map.set(map, "k#{i}", i)
      end)

      # The item count is doc-wide: the map entries alone put the doc over both limits,
      # so the array declines too.
      Yex.Array.insert_list(array, 0, Enum.to_list(1..Yex.Nif.dirty_json_items()))
      %{doc: doc, map: map, array: array}
    end

    test "normal NIFs decline and the public functions use the dirty twins", %{
      doc: doc,
      map: map,
      array: array
    } do
      sv = <<0>>

      assert :dirty =
               Yex.Nif.encode_state_as_update_v1(doc, nil, nil, Yex.Nif.dirty_encode_items())

      assert :dirty =
               Yex.Nif.encode_state_as_update_v2(doc, nil, nil, Yex.Nif.dirty_encode_items())

      assert :dirty =
               Yex.Nif.encode_diff_and_state_vector_v1(doc, nil, sv, Yex.Nif.dirty_encode_items())

      assert :dirty =
               Yex.Nif.encode_sync_step1_response_v1(
                 doc,
                 nil,
                 <<1, 0>>,
                 nil,
                 Yex.Nif.dirty_encode_items()
               )

      assert :dirty = Yex.Nif.map_to_json(map, nil, Yex.Nif.dirty_json_items())
      assert :dirty = Yex.Nif.array_to_json(array, nil, Yex.Nif.dirty_json_items())

      assert Yex.encode_state_as_update_v1(doc) ==
               Yex.Nif.encode_state_as_update_v1(doc, nil, nil, nil)

      assert Yex.encode_state_as_update_v2(doc) ==
               Yex.Nif.encode_state_as_update_v2(doc, nil, nil, nil)

      assert Yex.encode_diff_and_state_vector_v1(doc, sv) ==
               Yex.Nif.encode_diff_and_state_vector_v1(doc, nil, sv, nil)

      assert Yex.Map.to_json(map) == Yex.Nif.map_to_json(map, nil, nil)
      assert Yex.Array.to_json(array) == Yex.Nif.array_to_json(array, nil, nil)
    end

    test "the dirty twins read the open transaction", %{doc: doc, map: map} do
      Yex.Doc.transaction(doc, fn ->
        Yex.Map.set(map, "inside", true)
        assert %{"inside" => true} = Yex.Map.to_json(map)

        {:ok, update} = Yex.encode_state_as_update_v1(doc)
        other = Yex.Doc.new()
        :ok = Yex.apply_update_v1(other, update)
        assert {:ok, true} = Yex.Map.fetch(Yex.Doc.get_map(other, "m"), "inside")
      end)
    end
  end

  describe "merge_updates" do
    test "merge_updates_v1" do
      doc1 = Yex.Doc.new()
      text1 = Yex.Doc.get_text(doc1, "text")
      Yex.Text.insert(text1, 0, "Hello")

      doc2 = Yex.Doc.new()
      Yex.Doc.get_text(doc2, "text")

      {:ok, state1} = Yex.encode_state_as_update(doc1)
      {:ok, state2} = Yex.encode_state_as_update(doc2)
      {:ok, merged} = Yex.merge_updates_v1([state1, state2])
      assert {:ok, ^merged} = Yex.merge_updates([state1, state2])

      doc3 = Yex.Doc.new()
      text3 = Yex.Doc.get_text(doc3, "text")
      :ok = Yex.apply_update_v1(doc3, merged)

      assert Yex.Text.to_string(text3) == "Hello"
    end

    test "merge_updates_v2" do
      doc1 = Yex.Doc.new()
      text1 = Yex.Doc.get_text(doc1, "text")
      Yex.Text.insert(text1, 0, "Hello")

      doc2 = Yex.Doc.new()
      Yex.Doc.get_text(doc2, "text")

      {:ok, state1} = Yex.encode_state_as_update_v2(doc1)
      {:ok, state2} = Yex.encode_state_as_update_v2(doc2)
      {:ok, merged} = Yex.merge_updates_v2([state1, state2])

      doc3 = Yex.Doc.new()
      text3 = Yex.Doc.get_text(doc3, "text")
      :ok = Yex.apply_update_v2(doc3, merged)

      assert Yex.Text.to_string(text3) == "Hello"
    end
  end

  describe "update_debug" do
    test "update_debug_v1" do
      doc = Yex.Doc.new()
      text = Yex.Doc.get_text(doc, "text")
      Yex.Text.insert(text, 0, "Hello")

      {:ok, update} = Yex.encode_state_as_update_v1(doc)
      {:ok, debug} = Yex.update_debug_v1(update)

      assert is_binary(debug)
      assert String.length(debug) > 0
      assert {:error, {:encoding_exception, _}} = Yex.update_debug_v1(<<1, 2, 3>>)
    end

    test "update_debug_v2" do
      doc = Yex.Doc.new()
      text = Yex.Doc.get_text(doc, "text")
      Yex.Text.insert(text, 0, "Hello")

      {:ok, update} = Yex.encode_state_as_update_v2(doc)
      {:ok, debug} = Yex.update_debug_v2(update)

      assert is_binary(debug)
      assert String.length(debug) > 0
      assert {:error, {:encoding_exception, _}} = Yex.update_debug_v2(<<1, 2, 3>>)
    end
  end

  describe "malformed v2 input" do
    # A truncated length varint at the end of a v2 update makes yrs index past the
    # input (DecoderV2::read_usize); these must come back as encoding errors.
    @truncated_v2 [<<0, 128>>, <<255, 255, 255>>]

    # A valid 16_390 byte first column, then a truncated varint: decoding panics at
    # the last byte, and the input is above Yex.Nif.dirty_cutoff().
    @oversized_truncated_v2 <<0, 134, 128, 1>> <> :binary.copy(<<0>>, 16_390) <> <<128>>

    test "apply_update_v2 returns an encoding error" do
      doc = Yex.Doc.new()

      for update <- @truncated_v2 do
        assert {:error, {:encoding_exception, _}} = Yex.apply_update_v2(doc, update)
      end
    end

    test "apply_update_v2 above the dirty cutoff returns an encoding error" do
      assert byte_size(@oversized_truncated_v2) > Yex.Nif.dirty_cutoff()
      doc = Yex.Doc.new()

      assert {:error, {:encoding_exception, _}} =
               Yex.apply_update_v2(doc, @oversized_truncated_v2)
    end

    test "apply_update_v2 inside a transaction returns an encoding error" do
      doc = Yex.Doc.new()
      text = Yex.Doc.get_text(doc, "text")

      Yex.Doc.transaction(doc, fn ->
        Yex.Text.insert(text, 0, "a")
        assert {:error, {:encoding_exception, _}} = Yex.apply_update_v2(doc, <<0, 128>>)
        Yex.Text.insert(text, 1, "b")
      end)

      assert Yex.Text.to_string(text) == "ab"
    end

    test "merge_updates_v2 returns an encoding error" do
      for update <- @truncated_v2 do
        assert {:error, {:encoding_exception, _}} = Yex.merge_updates_v2([update])
      end

      {:ok, valid} = Yex.encode_state_as_update_v2(Yex.Doc.new())
      assert {:error, {:encoding_exception, _}} = Yex.merge_updates_v2([valid, <<0, 128>>])
    end

    test "merge_updates_v2 output on valid input is unchanged" do
      # Bytes from yrs::merge_updates_v2 before decoding moved into y_ex.
      u1 = Base.decode16!("000001010000010407047461626301030101000001010000")
      u2 = Base.decode16!("000001020000012805026D6B4100010100010101010077017600")

      merged =
        Base.decode16!("00000202010000032800040A066D6B746162634101030101000101020100770176010000")

      assert {:ok, ^merged} = Yex.merge_updates_v2([u1, u2])
      assert {:ok, ^merged} = Yex.Nif.merge_updates_v2_dirty([u1, u2])
    end

    test "merge_updates_v2 above the dirty cutoff returns an encoding error" do
      assert {:error, {:encoding_exception, _}} =
               Yex.merge_updates_v2([@oversized_truncated_v2])
    end

    test "update_debug_v2 returns an encoding error" do
      for update <- @truncated_v2 do
        assert {:error, {:encoding_exception, _}} = Yex.update_debug_v2(update)
      end
    end

    test "encode_state_as_update_v2 with a malformed state vector returns an encoding error" do
      doc = Yex.Doc.new()

      for sv <- @truncated_v2 do
        assert {:error, {:encoding_exception, _}} = Yex.encode_state_as_update_v2(doc, sv)
      end
    end
  end

  describe "malformed-but-decodable update that panics on apply" do
    # A v1 update carrying a WeakLink whose quoted range points past the referenced
    # block's content. It decodes cleanly, but applying it makes yrs panic in
    # ItemContent::splice (y-crdt/y-crdt#733). The NIF catches the panic and returns an
    # encoding error instead of crashing the caller.
    @weak_link_apply_panic_v1_b64 "ARIBAAQBAXQBaIQBAAFlgQEBAoEBAwGEAQQGIHdvcmxkxgEAAQEEYm9sZAR0cnVlxgEDAQQEYm9sZARudWxsAQEBYQGIAQ0CfQJ9A8cBDQEOASgAARABawF3AXYnAQFvAWEAJwEBbQRsaW5rBwEBDwEOJwEBbQIEBwEBeAMBcAcAARUGBAABFgNhYmMpAQFtA2RvYyQ5MGMzNDY2Yy04MjYxLTQ4NmItOWU5My1kODdiMjk0YmM1M2R2BAJnY3gIZW5jb2Rpbmd9AQhhdXRvTG9hZHkKc2hvdWxkTG9hZHgBAQICAw0B"

    test "apply_update_v1 returns an encoding error instead of crashing" do
      update = Base.decode64!(@weak_link_apply_panic_v1_b64)
      doc = Yex.Doc.new()
      assert {:error, {:encoding_exception, _}} = Yex.apply_update(doc, update)
    end

    test "the document stays usable after a caught apply panic" do
      update = Base.decode64!(@weak_link_apply_panic_v1_b64)
      doc = Yex.Doc.new()
      text = Yex.Doc.get_text(doc, "text")
      Yex.Text.insert(text, 0, "hello")

      assert {:error, {:encoding_exception, _}} = Yex.apply_update(doc, update)

      # The doc is still readable and writable.
      assert {:ok, _} = Yex.encode_state_as_update(doc)
      Yex.Text.insert(text, 0, "X")
      assert Yex.Text.to_string(text) == "Xhello"
    end

    test "apply inside a transaction returns an encoding error and the transaction commits" do
      update = Base.decode64!(@weak_link_apply_panic_v1_b64)
      doc = Yex.Doc.new()
      text = Yex.Doc.get_text(doc, "text")

      Yex.Doc.transaction(doc, fn ->
        Yex.Text.insert(text, 0, "a")
        assert {:error, {:encoding_exception, _}} = Yex.apply_update(doc, update)
        Yex.Text.insert(text, 1, "b")
      end)

      assert Yex.Text.to_string(text) == "ab"
    end
  end

  describe "encode_state_as_update" do
    test "encode_state_as_update" do
      doc = Yex.Doc.new()
      {:ok, _binary} = Yex.encode_state_as_update(doc)
    end

    test "encode_state_as_update!" do
      doc = Yex.Doc.new()
      assert is_binary(Yex.encode_state_as_update!(doc))

      assert_raise ArgumentError, fn -> Yex.encode_state_as_update!(doc, <<11>>) end
    end

    test "encode_state_as_update_v2" do
      doc = Yex.Doc.new()
      {:ok, _binary} = Yex.encode_state_as_update_v2(doc)
    end

    test "encode_diff_and_state_vector_v1 matches separate encode calls" do
      doc = Yex.Doc.new()
      text = Yex.Doc.get_text(doc, "t")
      Yex.Text.insert(text, 0, "abc")
      {:ok, remote_sv} = Yex.encode_state_vector(Yex.Doc.new())

      {:ok, diff, sv} = Yex.encode_diff_and_state_vector_v1(doc, remote_sv)
      {:ok, diff2} = Yex.encode_state_as_update(doc, remote_sv)
      {:ok, sv2} = Yex.encode_state_vector(doc)

      assert diff == diff2
      assert sv == sv2
    end
  end

  describe "encode_state_vector" do
    test "encode_state_vector" do
      doc = Yex.Doc.new()
      {:ok, _binary} = Yex.encode_state_vector(doc)
    end

    test "encode_state_vector!" do
      doc = Yex.Doc.new()
      assert is_binary(Yex.encode_state_vector!(doc))
    end

    test "encode_state_vector_v2" do
      doc = Yex.Doc.new()
      {:ok, _binary} = Yex.encode_state_vector_v2(doc)
    end
  end

  describe "get_pending_update / get_pending_ds" do
    test "report the same pending state as Yex.Doc" do
      doc1 = Yex.Doc.new()
      text = Yex.Doc.get_text(doc1, "text")
      Yex.Text.insert(text, 0, "Hello")
      {:ok, sv} = Yex.encode_state_vector(doc1)
      Yex.Text.insert(text, 5, " World")
      Yex.Text.delete(text, 0, 5)
      {:ok, gapped} = Yex.encode_state_as_update(doc1, sv)

      doc2 = Yex.Doc.new()
      :ok = Yex.apply_update(doc2, gapped)

      assert {:ok, update} = Yex.get_pending_update(doc2)
      assert is_binary(update)
      assert {:ok, update} == Yex.Doc.get_pending_update(doc2)

      assert {:ok, ds} = Yex.get_pending_ds(doc2)
      assert is_binary(ds)
      assert {:ok, ds} == Yex.Doc.get_pending_ds(doc2)
    end
  end
end
