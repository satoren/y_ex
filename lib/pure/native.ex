defmodule Yex.Pure.Native do
  @moduledoc false
  # Rust NIFs (native/yex_pure) for the hot, self-contained steps of the pure backend:
  # translating between the Yjs update binary and the terms of `Yex.Pure.Update`. The
  # document model and its processes stay in Elixir; these only build or read terms.
  #
  # Every NIF returns `{:ok, result}` or `:fallback`. On `:fallback` the caller runs the
  # Elixir implementation, which handles malformed input (with its usual errors) and the
  # rare shapes the NIF leaves out. Build with YEX_PURE_NIF=0 to leave the NIF out
  # entirely: every call then falls back to Elixir.

  @enabled System.get_env("YEX_PURE_NIF") not in ["0", "false"]

  if @enabled do
    use Rustler, otp_app: :y_ex, crate: "yex_pure", mode: :release
  end

  @doc "Whether the NIF is compiled in."
  def enabled?, do: @enabled

  # The variants for a normal scheduler give up after 1 ms and return `:dirty`: an input may
  # be far more work than its size tells. The dirty variant then starts over.
  #
  # Inputs above these sizes run on a dirty CPU scheduler: a NIF should not hold a normal
  # one for more than about 1 ms, and each of these took 0.3 to 0.8 ms at its limit when
  # measured. Not everything goes there, as the switch costs from 6 to over 100 us.
  @dirty_v1_bytes 32_768
  @dirty_v2_bytes 16_384
  @dirty_load_v1_bytes 8_192
  @dirty_load_v2_bytes 4_096
  @dirty_items 2_000
  # clocks to write: a few structs can hold a long text
  @dirty_clocks 262_144
  @dirty_ds_ranges 5_000

  @doc """
  Decodes an update v1 like `Yex.Pure.Update.decode/2`: `{:ok, decoded}` or `:fallback`. `known` is the receiver's own encoded delete set: a sender's
  delete set equal to it is skipped and returned as `%{}` (it deletes nothing new).
  """
  def decode_v1(bin, known \\ "")

  def decode_v1(bin, known) when byte_size(bin) > @dirty_v1_bytes,
    do: decoded(decode_update_v1_dirty(bin, known))

  def decode_v1(bin, known) do
    with(:dirty <- decode_update_v1(bin, known), do: decode_update_v1_dirty(bin, known))
    |> decoded()
  end

  @doc """
  Encodes the structs part of an update v1 from the store: `{:ok, binary}` or `:fallback`.
  `clients` is `[{client, from_clock, start_of_struct_holding_it}]` in output order, and
  `{clocks, most}` how many clocks they ask for and whether that is most of the store.
  """
  def encode_structs(items, index, clients, {clocks, most})
      when map_size(items) > @dirty_items or clocks > @dirty_clocks,
      do: encode_structs_v1_dirty(items, index, clients, most)

  def encode_structs(items, index, clients, {_clocks, most}) do
    with :dirty <- encode_structs_v1(items, index, clients, most),
         do: encode_structs_v1_dirty(items, index, clients, most)
  end

  @doc "Decodes an update v2, with `known` as for decode_v1/2 (the v2 delete set)."
  def decode_v2(bin, known \\ "")

  def decode_v2(bin, known) when byte_size(bin) > @dirty_v2_bytes,
    do: decoded(decode_update_v2_dirty(bin, known))

  def decode_v2(bin, known) do
    with(:dirty <- decode_update_v2(bin, known), do: decode_update_v2_dirty(bin, known))
    |> decoded()
  end

  # The decoders return structs as tuples; map literals here are far cheaper
  # than building maps through the NIF API.
  defp decoded({:ok, decoded}) do
    clients = :maps.map(fn _, l -> structs(l, []) end, elem(decoded, 0))
    {:ok, put_elem(decoded, 0, clients)}
  end

  defp decoded(:fallback), do: :fallback

  defp structs([], acc), do: :lists.reverse(acc)

  defp structs([{id, len, o, ro, p, ps, c} | t], acc) do
    it = %{
      kind: :item,
      id: id,
      len: len,
      origin: o,
      right_origin: ro,
      parent: p,
      parent_sub: ps,
      content: c
    }

    structs(t, [it | acc])
  end

  defp structs([{kind, id, len} | t], acc),
    do: structs(t, [%{kind: kind, id: id, len: len} | acc])

  @doc "`Yex.Pure.UpdateV2.encode_state_as_update/2`; `ds` is the encoded v2 delete set."
  def encode_store_v2(items, index, clients, ds, {clocks, most})
      when map_size(items) > @dirty_items or clocks > @dirty_clocks,
      do: encode_store_v2_dirty(items, index, clients, ds, most)

  def encode_store_v2(items, index, clients, ds, {_clocks, most}) do
    with :dirty <- encode_store_v2_nif(items, index, clients, ds, most),
         do: encode_store_v2_dirty(items, index, clients, ds, most)
  end

  @doc "`Yex.Pure.UpdateV2.encode_decoded/3` for sorted, non-empty `[{client, structs}]`."
  def encode_decoded_v2(clients, ds) do
    small = Enum.reduce(clients, 0, fn {_, l}, n -> n + length(l) end) <= @dirty_items

    with :dirty <- if(small, do: encode_decoded_v2_nif(clients, ds), else: :dirty),
         do: encode_decoded_v2_dirty(clients, ds)
  end

  @doc "`Yex.Pure.Update.load_into_empty/2`: the store fields after loading `bin`, or `:fallback`."
  def load_v1(bin, roots, utf16, skip_gc) when byte_size(bin) > @dirty_load_v1_bytes,
    do: load_update_v1_dirty(bin, roots, utf16, skip_gc)

  def load_v1(bin, roots, utf16, skip_gc) do
    with :dirty <- load_update_v1(bin, roots, utf16, skip_gc),
         do: load_update_v1_dirty(bin, roots, utf16, skip_gc)
  end

  def load_v2(bin, roots, utf16, skip_gc) when byte_size(bin) > @dirty_load_v2_bytes,
    do: load_update_v2_dirty(bin, roots, utf16, skip_gc)

  def load_v2(bin, roots, utf16, skip_gc) do
    with :dirty <- load_update_v2(bin, roots, utf16, skip_gc),
         do: load_update_v2_dirty(bin, roots, utf16, skip_gc)
  end

  @doc "Concatenated live strings of the text list starting at `start`, `len` long."
  def text_string(items, start, len)
      when map_size(items) > @dirty_items or len > @dirty_clocks,
      do: text_string_dirty(items, start)

  def text_string(items, start, _len) do
    with :dirty <- text_string_nif(items, start), do: text_string_dirty(items, start)
  end

  @doc "The delete set `ds` with the `pend`ing ranges, encoded (v2 with `v2` true)."
  def encode_ds(ds, pend, v2) do
    small = Enum.reduce(ds, 0, fn {_, l}, n -> n + length(l) end) <= @dirty_ds_ranges

    with :dirty <- if(small, do: encode_ds_nif(ds, pend, v2), else: :dirty),
         do: encode_ds_dirty(ds, pend, v2)
  end

  if @enabled do
    def guard_new(_pid, _msg), do: :erlang.nif_error(:nif_not_loaded)
    def load_update_v1(_b, _r, _u, _g), do: :erlang.nif_error(:nif_not_loaded)
    def load_update_v1_dirty(_b, _r, _u, _g), do: :erlang.nif_error(:nif_not_loaded)
    def load_update_v2(_b, _r, _u, _g), do: :erlang.nif_error(:nif_not_loaded)
    def load_update_v2_dirty(_b, _r, _u, _g), do: :erlang.nif_error(:nif_not_loaded)
    def encode_ds_nif(_ds, _pend, _v2), do: :erlang.nif_error(:nif_not_loaded)
    def encode_ds_dirty(_ds, _pend, _v2), do: :erlang.nif_error(:nif_not_loaded)
    def text_string_nif(_items, _start), do: :erlang.nif_error(:nif_not_loaded)
    def text_string_dirty(_items, _start), do: :erlang.nif_error(:nif_not_loaded)
    def decode_update_v1(_bin, _known), do: :erlang.nif_error(:nif_not_loaded)
    def decode_update_v1_dirty(_bin, _known), do: :erlang.nif_error(:nif_not_loaded)
    def encode_structs_v1(_items, _index, _clients, _most), do: :erlang.nif_error(:nif_not_loaded)

    def encode_structs_v1_dirty(_items, _index, _clients, _most),
      do: :erlang.nif_error(:nif_not_loaded)

    def decode_update_v2(_bin, _known), do: :erlang.nif_error(:nif_not_loaded)
    def decode_update_v2_dirty(_bin, _known), do: :erlang.nif_error(:nif_not_loaded)
    def encode_store_v2_nif(_i, _x, _c, _d, _m), do: :erlang.nif_error(:nif_not_loaded)
    def encode_store_v2_dirty(_i, _x, _c, _d, _m), do: :erlang.nif_error(:nif_not_loaded)
    def encode_decoded_v2_nif(_c, _d), do: :erlang.nif_error(:nif_not_loaded)
    def encode_decoded_v2_dirty(_c, _d), do: :erlang.nif_error(:nif_not_loaded)
  else
    def guard_new(_pid, _msg), do: nil
    def load_update_v1(_b, _r, _u, _g), do: :fallback
    def load_update_v1_dirty(_b, _r, _u, _g), do: :fallback
    def load_update_v2(_b, _r, _u, _g), do: :fallback
    def load_update_v2_dirty(_b, _r, _u, _g), do: :fallback
    def encode_ds_nif(_ds, _pend, _v2), do: :fallback
    def encode_ds_dirty(_ds, _pend, _v2), do: :fallback
    def text_string_nif(_items, _start), do: :fallback
    def text_string_dirty(_items, _start), do: :fallback
    def decode_update_v1(_bin, _known), do: :fallback
    def decode_update_v1_dirty(_bin, _known), do: :fallback
    def encode_structs_v1(_items, _index, _clients, _most), do: :fallback
    def encode_structs_v1_dirty(_items, _index, _clients, _most), do: :fallback
    def decode_update_v2(_bin, _known), do: :fallback
    def decode_update_v2_dirty(_bin, _known), do: :fallback
    def encode_store_v2_nif(_i, _x, _c, _d, _m), do: :fallback
    def encode_store_v2_dirty(_i, _x, _c, _d, _m), do: :fallback
    def encode_decoded_v2_nif(_c, _d), do: :fallback
    def encode_decoded_v2_dirty(_c, _d), do: :fallback
  end
end
