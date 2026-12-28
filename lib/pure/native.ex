defmodule Yex.Pure.Native do
  @moduledoc false
  # Rust NIFs (native/yex_pure) for the hot, self-contained steps of `Yex.LocalDoc`:
  # translating between the Yjs update binary and the terms of `Yex.Pure.Update`. The
  # document model stays in Elixir; these only build or read terms. Nothing here needs yrs
  # or `Yex.Nif`.
  #
  # Every NIF returns `{:ok, result}` or `:fallback`. On `:fallback` the caller runs the
  # Elixir implementation, which handles malformed input (with its usual errors) and the
  # rare shapes the NIF leaves out. Build with YEX_PURE_NIF=0 to leave the NIF out
  # entirely: every call then falls back to Elixir.

  @enabled System.get_env("YEX_PURE_NIF") not in ["0", "false"]

  if @enabled do
    version = Mix.Project.config()[:version]

    # as in Yex.Nif, whose variable builds both
    force_build =
      case System.get_env("RUSTLER_PRECOMPILATION_YEX_BUILD") do
        nil -> []
        value -> [force_build: value in ["1", "true"]]
      end

    use RustlerPrecompiled,
        [
          otp_app: :y_ex,
          crate: "yex_pure",
          base_url: "https://github.com/satoren/y_ex/releases/download/v#{version}",
          version: version,
          # keep in sync with the release workflow's matrix
          nif_versions: ["2.15"]
        ] ++ force_build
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

  # A text has at most one struct for each clock. The size of the document alone says nothing
  # about a short text in it.
  @doc "Concatenated live strings of the text list starting at `start`, `len` long."
  def text_string(items, start, len)
      when (map_size(items) > @dirty_items and len > @dirty_items) or len > @dirty_clocks,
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

  # what the functions above call: {name, arity}
  # (not `@nifs`: Elixir reads that one itself, and since 1.19 it refuses functions that are
  # defined from it)
  @functions [
    decode_update_v1: 2,
    decode_update_v1_dirty: 2,
    decode_update_v2: 2,
    decode_update_v2_dirty: 2,
    encode_structs_v1: 4,
    encode_structs_v1_dirty: 4,
    encode_store_v2_nif: 5,
    encode_store_v2_dirty: 5,
    encode_decoded_v2_nif: 2,
    encode_decoded_v2_dirty: 2,
    load_update_v1: 4,
    load_update_v1_dirty: 4,
    load_update_v2: 4,
    load_update_v2_dirty: 4,
    text_string_nif: 2,
    text_string_dirty: 2,
    encode_ds_nif: 3,
    encode_ds_dirty: 3
  ]

  for {name, arity} <- @functions do
    args = Macro.generate_unique_arguments(arity, __MODULE__)

    if @enabled do
      def unquote(name)(unquote_splicing(args)) do
        _ = unquote(args)
        :erlang.nif_error(:nif_not_loaded)
      end
    else
      def unquote(name)(unquote_splicing(args)) do
        _ = unquote(args)
        :fallback
      end
    end
  end
end
