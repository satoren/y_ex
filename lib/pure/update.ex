defmodule Yex.Pure.Update do
  @moduledoc false
  # Yjs update format v1: decoding, encoding and integration.
  import Bitwise
  import Yex.Pure.Item
  alias Yex.Pure.{ClockIndex, Lib0, Content, Native, Store}
  @compile {:inline, read_id: 1, gc_item?: 1, dep_missing?: 3}

  # ------------------------------------------------------------------ decoding

  @doc "Like decode/1 but the update must span all of `bin`."
  def decode_exact(bin) do
    {structs, ds, rest} = decode(bin)
    if rest != <<>>, do: throw("malformed update: trailing bytes")
    {structs, ds, rest}
  end

  @doc """
  Decodes an update into {structs_by_client, delete_set}. Throws on malformed input.
  With `known` (the receiver's encoded delete set, see ds_bin/2) a delete set equal to
  it comes back as `%{}`: applying it would change nothing.
  """
  def decode(bin, known \\ "") do
    case Native.decode_v1(bin, known) do
      {:ok, decoded} -> decoded
      :fallback -> decode_elixir(bin, known)
    end
  end

  @doc false
  # The Elixir decoder: the reference for the NIF, and what runs when it falls back.
  def decode_elixir(bin, known \\ "") do
    {n, rest} = Lib0.read_var_uint(bin)

    {clients, rest} =
      Enum.reduce(1..n//1, {%{}, rest}, fn _, {acc, r} ->
        {num, r} = Lib0.read_var_uint(r)
        {client, r} = Lib0.read_var_uint(r)
        {clock, r} = Lib0.read_var_uint(r)
        {structs, r, _} = read_structs(r, num, client, clock, [])
        {Map.update(acc, client, structs, &(&1 ++ structs)), r}
      end)

    {ds, rest} = decode_ds(rest, known)
    {clients, ds, rest}
  end

  defp read_structs(r, 0, _client, clock, acc), do: {Enum.reverse(acc), r, clock}

  defp read_structs(<<info, r::binary>>, n, client, clock, acc) do
    {st, r} = read_struct(info, r, client, clock)
    read_structs(r, n - 1, client, Lib0.clock_end(clock, st.len), [st | acc])
  end

  defp read_structs(<<>>, _n, _c, _k, _acc), do: throw(:unexpected_end)

  defp read_struct(info, r, client, clock) do
    case info &&& 0x1F do
      0 ->
        {len, r} = Lib0.read_var_uint(r)
        {%{kind: :gc, id: {client, clock}, len: len}, r}

      10 ->
        {len, r} = Lib0.read_var_uint(r)
        {%{kind: :skip, id: {client, clock}, len: len}, r}

      ref ->
        {origin, r} = if (info &&& 0x80) != 0, do: read_id(r), else: {nil, r}
        {right_origin, r} = if (info &&& 0x40) != 0, do: read_id(r), else: {nil, r}
        cant_copy = (info &&& 0xC0) == 0

        {parent, r} =
          if cant_copy do
            {is_key, r} = Lib0.read_var_uint(r)

            if is_key == 1 do
              {name, r} = Lib0.read_var_string(r)
              {{:root, name}, r}
            else
              {id, r} = read_id(r)
              {{:id, id}, r}
            end
          else
            {nil, r}
          end

        {parent_sub, r} =
          if cant_copy and (info &&& 0x20) != 0, do: Lib0.read_var_string(r), else: {nil, r}

        {content, len, r} = Content.decode(ref, r, nil)

        st = %{
          kind: :item,
          id: {client, clock},
          len: len,
          origin: origin,
          right_origin: right_origin,
          parent: parent,
          parent_sub: parent_sub,
          content: content
        }

        {st, r}
    end
  end

  @doc """
  Applies a v1 update straight from its bytes, integrating each struct as it is read:
  the usual sync message (one client, nothing pending, no holes, every struct ready to
  go in) needs no decoded update. Returns `{:ok, store}`, or `:fallback` when the update
  needs the general path (`decode/1` then `apply/3`), which must then start again from
  the store given here. Errors throw as in `decode/1`.
  """
  def apply_direct(%Store{pending: nil, pending_ds: nil, skips: skips} = s, <<1, r::binary>>)
      when skips == %{} do
    {num, r} = Lib0.read_var_uint(r)
    {client, r} = Lib0.read_var_uint(r)
    {clock, r} = Lib0.read_var_uint(r)

    case direct_structs(s, r, num, client, clock) do
      {s, r} ->
        case new_ds(s, r) do
          {ds, s} when ds == %{} -> {:ok, s}
          {ds, s} -> {:ok, general_apply(s, %{}, ds)}
        end

      :fallback ->
        :fallback
    end
  end

  def apply_direct(_s, _bin), do: :fallback

  # An update's delete set, not read when it is the store's own: a peer in sync sends its
  # whole delete set with every update (see ds_bin/2). Not worth a look for a short one.
  defp new_ds(s, r) when byte_size(r) < 64, do: {elem(decode_ds(r), 0), s}

  defp new_ds(s, r) do
    {known, s} = ds_bin(s)
    {elem(decode_ds(r, known), 0), s}
  end

  defp direct_structs(s, r, 0, _client, _clock), do: {s, r}

  # The shape of typing: a string with an origin and/or a right origin. Its numbers are
  # read in one go (see read_uints/3) instead of one {value, rest} at a time.
  defp direct_structs(s, <<info, r::binary>>, n, client, clock)
       when (info &&& 0x1F) == 4 and (info &&& 0xC0) != 0 do
    {nums, r} =
      read_uints(
        r,
        if((info &&& 0x80) != 0, do: 3, else: 1) + if((info &&& 0x40) != 0, do: 2, else: 0),
        []
      )

    [slen | ids] = nums

    {origin, right_origin} =
      case ids do
        [rk, rc, ok, oc] -> {{oc, ok}, {rc, rk}}
        [k, c] when (info &&& 0x80) != 0 -> {{c, k}, nil}
        [k, c] -> {nil, {c, k}}
      end

    case r do
      <<str::binary-size(slen), r::binary>> ->
        {content, len} = Content.string_content(str)

        st = %{
          kind: :item,
          id: {client, clock},
          len: len,
          origin: origin,
          right_origin: right_origin,
          parent: nil,
          parent_sub: nil,
          content: content
        }

        direct_struct(s, st, r, n, client, clock)

      _ ->
        throw({:end_of_buffer, slen})
    end
  end

  defp direct_structs(s, <<info, r::binary>>, n, client, clock) do
    case read_struct(info, r, client, clock) do
      {%{kind: :skip}, _} ->
        :fallback

      {%{content: {:type, :weak_link, _}}, _} ->
        :fallback

      {st, r} ->
        direct_struct(s, st, r, n, client, clock)
    end
  end

  defp direct_structs(_s, <<>>, _n, _c, _k), do: throw(:unexpected_end)

  defp direct_struct(s, %{len: len} = st, r, n, client, clock) do
    next = clock + len
    if next > 0xFFFFFFFF, do: throw(:unexpected_value)

    state =
      case s.sv do
        %{^client => state} -> state
        _ -> 0
      end

    cond do
      next <= state -> direct_structs(s, r, n - 1, client, next)
      clock > state -> :fallback
      missing(s, st) != nil -> :fallback
      true -> direct_structs(integrate_struct(s, st, state - clock), r, n - 1, client, next)
    end
  end

  # `n` unsigned varints, last first
  defp read_uints(r, 0, acc), do: {acc, r}
  defp read_uints(<<0::1, a::7, r::binary>>, n, acc), do: read_uints(r, n - 1, [a | acc])

  defp read_uints(<<1::1, a::7, 0::1, b::7, r::binary>>, n, acc),
    do: read_uints(r, n - 1, [a ||| b <<< 7 | acc])

  defp read_uints(<<1::1, a::7, 1::1, b::7, 0::1, c::7, r::binary>>, n, acc),
    do: read_uints(r, n - 1, [a ||| b <<< 7 ||| c <<< 14 | acc])

  defp read_uints(<<1::1, a::7, 1::1, b::7, 1::1, c::7, 0::1, d::7, r::binary>>, n, acc),
    do: read_uints(r, n - 1, [a ||| b <<< 7 ||| c <<< 14 ||| d <<< 21 | acc])

  defp read_uints(
         <<1::1, a::7, 1::1, b::7, 1::1, c::7, 1::1, d::7, 0::1, e::7, r::binary>>,
         n,
         acc
       ),
       do: read_uints(r, n - 1, [a ||| b <<< 7 ||| c <<< 14 ||| d <<< 21 ||| e <<< 28 | acc])

  defp read_uints(r, n, acc) do
    {v, r} = Lib0.read_var_uint(r)
    read_uints(r, n - 1, [v | acc])
  end

  defp read_id(r) do
    {c, r} = Lib0.read_var_uint(r)
    {k, r} = Lib0.read_var_uint(r)
    {{c, k}, r}
  end

  def decode_ds(bin) do
    {n, rest} = Lib0.read_var_uint(bin)

    Enum.reduce(1..n//1, {%{}, rest}, fn _, {acc, r} ->
      {client, r} = Lib0.read_var_uint(r)
      {m, r} = Lib0.read_var_uint(r)

      {ranges, r} =
        Lib0.read_n(r, m, fn b ->
          {k, b} = Lib0.read_var_uint(b)
          {l, b} = Lib0.read_var_uint(b)
          _ = Lib0.clock_end(k, l)
          {{k, l}, b}
        end)

      ranges = Enum.filter(ranges, fn {_, l} -> l > 0 end)
      if ranges == [], do: {acc, r}, else: {Map.update(acc, client, ranges, &(&1 ++ ranges)), r}
    end)
  end

  # The delete set at the start of `bin`, or `%{}` when it is the encoded one in `known`.
  defp decode_ds(bin, known) do
    if known != "" and String.starts_with?(bin, known),
      do: {%{}, binary_part(bin, byte_size(known), byte_size(bin) - byte_size(known))},
      else: decode_ds(bin)
  end

  def decode_sv(bin) do
    {n, rest} = Lib0.read_var_uint(bin)

    {pairs, rest} =
      Lib0.read_n(rest, n, fn b ->
        {c, b} = Lib0.read_var_uint(b)
        {k, b} = Lib0.read_var_uint(b)
        {{c, k}, b}
      end)

    {Map.new(pairs), rest}
  end

  # ------------------------------------------------------------------ encoding

  def encode_sv(sv) do
    entries = sv |> Enum.filter(fn {_, k} -> k > 0 end) |> Enum.sort_by(fn {c, _} -> -c end)

    IO.iodata_to_binary([
      Lib0.var_uint(length(entries)),
      Enum.map(entries, fn {c, k} -> [Lib0.var_uint(c), Lib0.var_uint(k)] end)
    ])
  end

  def encode_ds(ds) do
    case Native.encode_ds(ds, [], false) do
      {:ok, bin} -> bin
      :fallback -> encode_ds_elixir(ds)
    end
  end

  @doc "Delete set bytes of the whole store (v1, or v2 with `v2: true`)."
  def store_ds_bin(s, v2 \\ false)

  # nothing deleted: a zero count in both formats
  def store_ds_bin(%Store{dsx: {ds, []}}, _v2) when ds == %{}, do: <<0>>

  # the cache from ds_bin/2 holds while the delete set is the same term
  def store_ds_bin(%Store{dsx: dsx, extra: %{dsb: {dsx, b1, _}}}, false) when b1 != nil, do: b1
  def store_ds_bin(%Store{dsx: dsx, extra: %{dsb: {dsx, _, b2}}}, true) when b2 != nil, do: b2

  def store_ds_bin(%Store{dsx: {ds, pend}} = s, v2) do
    case Native.encode_ds(ds, pend, v2) do
      {:ok, bin} ->
        bin

      :fallback ->
        if v2, do: Yex.Pure.UpdateV2.store_ds(s), else: put_store_ds(<<>>, s)
    end
  end

  @doc """
  The store's encoded delete set (v1 or v2), and the store caching it. Every update
  carries the sender's whole delete set, so a peer in sync sends and receives the same
  bytes again and again: encode them once, and let decode/2 skip an equal one.
  """
  def ds_bin(s, v2 \\ false)
  def ds_bin(%Store{dsx: {ds, []}} = s, _v2) when ds == %{}, do: {<<0>>, s}

  def ds_bin(%Store{dsx: dsx, extra: extra} = s, v2) do
    bin = store_ds_bin(s, v2)

    {b1, b2} =
      case extra do
        %{dsb: {^dsx, b1, b2}} -> {b1, b2}
        _ -> {nil, nil}
      end

    dsb = if v2, do: {dsx, b1, bin}, else: {dsx, bin, b2}
    {bin, %{s | extra: Map.put(extra, :dsb, dsb)}}
  end

  @doc false
  def encode_ds_elixir(ds) do
    entries =
      ds
      |> Enum.map(fn {c, r} -> {c, Store.merge_ranges(r)} end)
      |> Enum.reject(fn {_, r} -> r == [] end)
      |> Enum.sort_by(fn {c, _} -> -c end)

    [
      Lib0.var_uint(length(entries)),
      Enum.map(entries, fn {c, ranges} ->
        [Lib0.var_uint(c), Lib0.var_uint(length(ranges)), ranges_io(ranges, [])]
      end)
    ]
  end

  defp ranges_io([], acc), do: Enum.reverse(acc)

  defp ranges_io([{k, l} | rest], acc),
    do: ranges_io(rest, [Lib0.var_uint(l), Lib0.var_uint(k) | acc])

  @doc "Encodes all structs newer than `remote_sv` plus the full delete set."
  def encode_state_as_update(%Store{} = s, remote_sv) do
    IO.iodata_to_binary([encode_structs(s, remote_sv), store_ds_bin(s)])
  end

  @doc "Appends the store's delete set (v1) to `acc`, in one pass over it."
  def put_store_ds(acc, s) do
    entries =
      Store.reduce_ds(s, fn _ -> <<>> end, fn bin, k, l -> bin |> put_uint(k) |> put_uint(l) end)

    Enum.reduce(entries, put_uint(acc, length(entries)), fn {c, n, bin}, acc ->
      <<acc |> put_uint(c) |> put_uint(n)::binary, bin::binary>>
    end)
  end

  # The structs are appended to one binary: BEAM grows a binary that is only appended to in
  # place, which is cheaper than building and flattening an iolist of small pieces.
  def encode_structs(s, remote_sv), do: encode_specs(s, client_specs(s, remote_sv))

  # The NIF first goes over the clock index to find its structs, however few they are:
  # not worth it for the diff of some edits. So a client's structs are written from here
  # as long as they are few, and by the NIF when there turn out to be more.
  @native_structs 16

  defp encode_specs(s, specs) do
    limit = if Native.enabled?(), do: @native_structs, else: :infinity

    with :many <- encode_walk(s, specs, limit),
         :fallback <- encode_native(s, specs) do
      encode_walk(s, specs, :infinity)
    else
      {:ok, bin} -> bin
      bin -> bin
    end
  end

  defp encode_native(s, specs),
    do: Native.encode_structs(s.items, s.index, native_specs(s, specs), wanted(s, specs))

  @doc "The Elixir encoder for `encode_structs/2`: the reference for the NIF, and its fallback."
  def encode_structs_elixir(s, specs), do: encode_walk(s, specs, :infinity)

  # :many when there are more than `limit` structs to send
  defp encode_walk(s, specs, limit),
    do: encode_walk(specs, s, limit, put_uint(<<>>, length(specs)))

  defp encode_walk([], _s, _limit, acc), do: acc

  defp encode_walk([{c, clock} | rest], s, limit, acc) do
    case walk_client(s, c, clock, limit) do
      {n, bin} ->
        acc = <<acc |> put_uint(n) |> put_uint(c) |> put_uint(clock)::binary, bin::binary>>
        encode_walk(rest, s, less(limit, n), acc)

      :many ->
        :many

      :hole ->
        entries = Store.client_entries_from(s, c, clock)
        n = length(entries)
        acc = acc |> put_uint(n) |> put_uint(c) |> put_uint(clock)
        encode_walk(rest, s, less(limit, n), put_entries(entries, acc))
    end
  end

  defp less(:infinity, _n), do: :infinity
  defp less(limit, n), do: limit - n

  @doc "`specs` as the NIFs take them: `[{client, from_clock, start_of_the_struct_holding_it}]`."
  def native_specs(s, specs) do
    Enum.map(specs, fn {c, clock} ->
      case Store.find_start(s, {c, clock}) do
        {_, k} -> {c, clock, k}
        nil -> {c, clock, clock}
      end
    end)
  end

  @doc "Whether `specs` ask for so little that the NIF is not worth its call."
  def few?(s, specs), do: clocks(s, specs) <= @native_structs

  @doc "`{clocks, most}`: how many clocks `specs` ask for, and whether it is most of them all."
  def wanted(%{sv: sv} = s, specs) do
    clocks = clocks(s, specs)
    {clocks, 2 * clocks >= Enum.reduce(sv, 0, fn {_, k}, n -> n + k end)}
  end

  defp clocks(%{sv: sv}, specs),
    do: Enum.reduce(specs, 0, fn {c, k}, n -> n + Map.get(sv, c, 0) - k end)

  @doc false
  # encode_structs/2 without the walk, for tests
  def encode_structs_general(s, remote_sv) do
    specs = client_specs(s, remote_sv)

    Enum.reduce(specs, put_uint(<<>>, length(specs)), fn {c, clock}, acc ->
      entries = Store.client_entries_from(s, c, clock)
      acc = acc |> put_uint(length(entries)) |> put_uint(c) |> put_uint(clock)
      put_entries(entries, acc)
    end)
  end

  # The client's structs from `clock` on, written as they are found by stepping from one
  # to the next by clock (they tile the clocks unless there is a hole: then :hole, and
  # the caller takes the general path). `{count, bytes}`.
  defp walk_client(%{items: items} = s, c, clock, limit) do
    stop = Map.get(s.sv, c, 0)

    case Store.find_start(s, {c, clock}) do
      {_, k} = id when clock < stop ->
        itm(len: len) = it = :erlang.map_get(id, items)
        first = put_item(<<>>, it, clock - k)
        walk_items(items, c, put_uint(<<>>, c), k + len, stop, first, 1, limit)

      _ ->
        :hole
    end
  end

  defp walk_items(_items, _c, _cb, k, stop, acc, n, _limit) when k >= stop, do: {n, acc}
  defp walk_items(_items, _c, _cb, _k, _stop, _acc, n, limit) when n >= limit, do: :many

  defp walk_items(items, c, cb, k, stop, acc, n, limit) do
    case items do
      %{{^c, ^k} => itm(len: len) = it} ->
        walk_items(items, c, cb, k + len, stop, put_own_item(acc, it, c, cb), n + 1, limit)

      _ ->
        :hole
    end
  end

  # put_item/3 for a whole item, with the bytes of its own client id at hand: typing makes
  # mostly strings whose origins are of the same client
  defp put_own_item(
         acc,
         itm(origin: o, right_origin: ro, parent_sub: ps, content: {:string, str}) = it,
         c,
         cb
       )
       when o != nil or ro != nil do
    info =
      4 ||| if(o, do: 0x80, else: 0) ||| if(ro, do: 0x40, else: 0) |||
        if(ps, do: 0x20, else: 0)

    _ = it
    acc = <<acc::binary, info>>

    acc =
      case o do
        nil -> acc
        {^c, k} -> put_uint(<<acc::binary, cb::binary>>, k)
        {oc, k} -> acc |> put_uint(oc) |> put_uint(k)
      end

    acc =
      case ro do
        nil -> acc
        {^c, k} -> put_uint(<<acc::binary, cb::binary>>, k)
        {rc, k} -> acc |> put_uint(rc) |> put_uint(k)
      end

    <<put_uint(acc, byte_size(str))::binary, str::binary>>
  end

  defp put_own_item(acc, it, _c, _cb), do: put_item(acc, it, 0)

  defp put_entries([], acc), do: acc
  defp put_entries([{:item, it, off} | t], acc), do: put_entries(t, put_item(acc, it, off))

  defp put_entries([{:skip, _k, len} | t], acc),
    do: put_entries(t, put_uint(<<acc::binary, 10>>, len))

  defp put_item(acc, itm(content: {:gc}, len: len), off),
    do: put_uint(<<acc::binary, 0>>, len - off)

  # the common case: a whole item
  defp put_item(
         acc,
         itm(origin: o, right_origin: ro, parent_sub: ps, content: c, len: len) = it,
         0
       ) do
    info =
      (Content.ref(c) &&& 0x1F) ||| if(o, do: 0x80, else: 0) ||| if(ro, do: 0x40, else: 0) |||
        if(ps, do: 0x20, else: 0)

    acc = <<acc::binary, info>>
    acc = if o, do: put_id(acc, o), else: acc
    acc = if ro, do: put_id(acc, ro), else: acc
    acc = if o == nil and ro == nil, do: put_parent(acc, itm(it, :parent), ps), else: acc
    put_content(acc, c, len)
  end

  defp put_item(acc, it, off),
    do: <<acc::binary, IO.iodata_to_binary(write_item(nil, it, off))::binary>>

  defp put_parent(acc, parent, ps) do
    acc =
      case parent do
        {:root, name} -> put_str(<<acc::binary, 1>>, name)
        {:item, pid} -> put_id(<<acc::binary, 0>>, pid)
        {:id, pid} -> put_id(<<acc::binary, 0>>, pid)
        # parent lost (e.g. through gc), but item still referenced
        nil -> <<acc::binary, 1, 0>>
      end

    if ps, do: put_str(acc, ps), else: acc
  end

  defp put_content(acc, {:deleted}, len), do: put_uint(acc, len)
  defp put_content(acc, {:string, str}, _len), do: put_str(acc, str)

  defp put_content(acc, c, _len),
    do: <<acc::binary, IO.iodata_to_binary(Content.encode(c))::binary>>

  defp put_id(acc, {c, k}), do: acc |> put_uint(c) |> put_uint(k)
  defp put_str(acc, str), do: <<put_uint(acc, byte_size(str))::binary, str::binary>>

  @doc false
  def put_uint(acc, n) when n < 128, do: <<acc::binary, n>>
  def put_uint(acc, n) when n < 0x4000, do: <<acc::binary, 1::1, n &&& 0x7F::7, n >>> 7>>

  def put_uint(acc, n) when n < 0x200000,
    do: <<acc::binary, 1::1, n &&& 0x7F::7, 1::1, n >>> 7 &&& 0x7F::7, n >>> 14>>

  def put_uint(acc, n) when n < 0x10000000,
    do:
      <<acc::binary, 1::1, n &&& 0x7F::7, 1::1, n >>> 7 &&& 0x7F::7, 1::1, n >>> 14 &&& 0x7F::7,
        n >>> 21>>

  # client ids are often 32 bits or more
  def put_uint(acc, n),
    do:
      put_uint(
        <<acc::binary, 1::1, n &&& 0x7F::7, 1::1, n >>> 7 &&& 0x7F::7, 1::1, n >>> 14 &&& 0x7F::7,
          1::1, n >>> 21 &&& 0x7F::7>>,
        n >>> 28
      )

  @doc "The clients a peer at `remote_sv` needs, in output order: `[{client, from_clock}]`."
  def client_specs(s, remote_sv) do
    # clients are compared by the state peers see (holes count as the end), as yrs does
    s
    |> Store.public_sv()
    |> Enum.filter(fn {c, k} -> newer?(remote_sv, c, k) end)
    |> Enum.sort_by(fn {c, _} -> -c end)
    |> Enum.map(fn {c, _} -> {c, max(Map.get(remote_sv, c, 0), first_clock(s, c))} end)
  end

  defp first_clock(s, c), do: Store.first_clock(s, c) || 0

  @doc false
  # yrs: a client the remote does not know is sent whole, even when it starts behind a hole
  def newer?(remote_sv, c, k) do
    case remote_sv do
      %{^c => rk} -> k > rk
      _ -> true
    end
  end

  @doc "Encodes one stored item with offset."
  def write_item(_s, itm(content: {:gc}, len: len), offset),
    do: [<<0>>, Lib0.var_uint(len - offset)]

  def write_item(s, it, offset) do
    {c, k} = itm(it, :id)
    origin = if offset > 0, do: {c, k + offset - 1}, else: itm(it, :origin)
    content = if offset > 0, do: elem(split_content(it, offset), 1), else: itm(it, :content)
    len = itm(it, :len) - offset

    info =
      (Content.ref(content) &&& 0x1F) ||| if(origin, do: 0x80, else: 0) |||
        if(itm(it, :right_origin), do: 0x40, else: 0) |||
        if(itm(it, :parent_sub), do: 0x20, else: 0)

    parent_info =
      if origin == nil and itm(it, :right_origin) == nil do
        p =
          case itm(it, :parent) do
            {:root, name} ->
              [Lib0.var_uint(1), Lib0.var_string(name)]

            {:item, pid} ->
              [Lib0.var_uint(0), write_id(pid)]

            {:id, pid} ->
              [Lib0.var_uint(0), write_id(pid)]

            nil ->
              # parent lost (e.g. through gc), but item still referenced
              [Lib0.var_uint(1), Lib0.var_string("")]
          end

        [p, if(itm(it, :parent_sub), do: Lib0.var_string(itm(it, :parent_sub)), else: [])]
      else
        []
      end

    _ = s

    [
      <<info>>,
      if(origin, do: write_id(origin), else: []),
      if(itm(it, :right_origin), do: write_id(itm(it, :right_origin)), else: []),
      parent_info,
      case content do
        {:deleted} -> Lib0.var_uint(len)
        other -> Content.encode(other)
      end
    ]
  end

  defp split_content(itm(content: {:deleted}), _offset), do: {{:deleted}, {:deleted}}
  defp split_content(it, offset), do: Content.split(itm(it, :content), offset)

  def write_id({c, k}), do: [Lib0.var_uint(c), Lib0.var_uint(k)]

  @doc "Update produced by a transaction."
  def encode_txn_update(s, before_state, ds, touched \\ nil)

  def encode_txn_update(s, before_state, ds, nil),
    do: IO.iodata_to_binary([encode_structs(s, before_state), encode_ds(ds)])

  # only the clients the transaction touched can have structs past `before_state`: a server
  # document holds many clients, and a keystroke touches one
  def encode_txn_update(s, before_state, ds, touched) do
    specs =
      touched
      |> Map.keys()
      |> Enum.flat_map(fn c ->
        case public_clock(s, c) do
          nil -> []
          k -> if newer?(before_state, c, k), do: [c], else: []
        end
      end)
      |> Enum.sort(:desc)
      |> Enum.map(fn c -> {c, max(Map.get(before_state, c, 0), first_clock(s, c))} end)

    IO.iodata_to_binary([encode_specs(s, specs), encode_ds(ds)])
  end

  # the client's entry of Store.public_sv/1
  defp public_clock(%{skips: skips, sv: sv}, c) do
    case skips do
      %{^c => [{k, _} | _]} -> k
      _ -> Map.get(sv, c)
    end
  end

  # Encodes decoded (not integrated) structs, e.g. pending ones.
  def encode_decoded(structs_by_client, ds) do
    clients =
      structs_by_client
      |> Enum.reject(fn {_, l} -> l == [] end)
      |> Enum.sort_by(fn {c, _} -> -c end)

    IO.iodata_to_binary([
      Lib0.var_uint(length(clients)),
      Enum.map(clients, fn {c, structs} ->
        structs = Enum.sort_by(structs, fn %{id: {_, k}} -> k end)
        [%{id: {_, k0}} | _] = structs
        {written, _} = fill_gaps(structs, k0)

        [
          Lib0.var_uint(length(written)),
          Lib0.var_uint(c),
          Lib0.var_uint(k0),
          Enum.map(written, &write_decoded/1)
        ]
      end),
      encode_ds(ds)
    ])
  end

  defp fill_gaps(structs, k0) do
    Enum.flat_map_reduce(structs, k0, fn %{id: {c, k}, len: len} = st, next ->
      cond do
        k > next -> {[%{kind: :skip, id: {c, next}, len: k - next}, st], k + len}
        k < next -> {[], next}
        true -> {[st], k + len}
      end
    end)
  end

  def write_decoded(%{kind: :gc, len: len}), do: [<<0>>, Lib0.var_uint(len)]
  def write_decoded(%{kind: :skip, len: len}), do: [<<10>>, Lib0.var_uint(len)]

  def write_decoded(%{kind: :item} = st) do
    info =
      (Content.ref(st.content) &&& 0x1F) ||| if(st.origin, do: 0x80, else: 0) |||
        if(st.right_origin, do: 0x40, else: 0) ||| if(st.parent_sub, do: 0x20, else: 0)

    parent_info =
      if st.origin == nil and st.right_origin == nil do
        p =
          case st.parent do
            {:root, name} -> [Lib0.var_uint(1), Lib0.var_string(name)]
            {:id, pid} -> [Lib0.var_uint(0), write_id(pid)]
            {:item, pid} -> [Lib0.var_uint(0), write_id(pid)]
            nil -> [Lib0.var_uint(1), Lib0.var_string("")]
          end

        [p, if(st.parent_sub, do: Lib0.var_string(st.parent_sub), else: [])]
      else
        []
      end

    [
      <<info>>,
      if(st.origin, do: write_id(st.origin), else: []),
      if(st.right_origin, do: write_id(st.right_origin), else: []),
      parent_info,
      case st.content do
        {:deleted} -> Lib0.var_uint(st.len)
        other -> Content.encode(other)
      end
    ]
  end

  # ------------------------------------------------------------------ applying

  @doc """
  Applies update `bin` (v1, or v2 with `version` :v2) to a store with no structs and no
  open transaction in one native pass: the same store as `Txn.begin |> apply |> Txn.commit` would give, when
  nothing in that commit is observable (no subscriptions, undo managers or sub
  documents). Returns `{:ok, store}` or `:fallback`.
  """
  def load_into_empty(%Store{} = s, bin, version \\ :v1) do
    if loadable?(s) do
      roots = for {{:root, name}, b} <- s.branches, do: {name, b.kind, b.tag}
      load = if version == :v2, do: &Native.load_v2/4, else: &Native.load_v1/4

      case with_heap_for(bin, version, fn ->
             load.(bin, roots, s.offset_kind == :utf16, s.skip_gc)
           end) do
        {:ok, {items, index, sv, branches, dsx}} ->
          index = Map.new(index, fn {c, buckets} -> {c, ClockIndex.from_buckets(buckets)} end)

          {:ok,
           %{
             s
             | items: items,
               index: index,
               sv: sv,
               branches: branches,
               dsx: {dsx, []},
               marks: %{},
               extra: Map.delete(s.extra, :strs)
           }}

        :fallback ->
          :fallback
      end
    else
      :fallback
    end
  end

  # The loaded store is one big term (about 3 words per v1 byte, 6 per v2 byte).
  # Growing the heap to fit it ahead saves the series of collections that would
  # otherwise copy it again and again as the heap grows step by step.
  @max_heap_hint 32_000_000
  defp with_heap_for(bin, version, fun) do
    est = min(byte_size(bin) * if(version == :v2, do: 8, else: 4), @max_heap_hint)
    old = Process.flag(:min_heap_size, est)

    # a small process collects cheaply: this only sets up the big heap (a process
    # already that big has the room)
    case Process.info(self(), :total_heap_size) do
      {:total_heap_size, h} when h < est -> :erlang.garbage_collect()
      _ -> :ok
    end

    try do
      fun.()
    after
      Process.flag(:min_heap_size, old)
    end
  end

  defp loadable?(s) do
    s.txn == nil and s.items == %{} and s.pending == nil and s.pending_ds == nil and
      s.skips == %{} and s.subs == %{} and not is_map_key(s.extra, :undo) and
      s.dsx == {%{}, []} and
      Enum.all?(s.branches, fn
        {{:root, _}, %{start: nil, map: m, len: 0, ilen: 0, item: nil}} -> m == %{}
        _ -> false
      end)
  end

  @doc """
  Integrates decoded structs and a delete set into the state (which must have an open
  transaction). Structs and deletions that cannot be applied yet are kept as pending.
  """
  # The common case of a sync message: nothing waits, no holes, and every struct can go
  # in as it comes. One pass, client by client; whatever cannot (a missing dependency,
  # a gap, structs out of order) is left with the rest of its client's list to the
  # general loop below, which then sees the same state its own first pass would.
  def apply(%Store{pending: nil, pending_ds: nil, skips: skips} = s, structs_by_client, ds)
      when skips == %{} do
    {s, rest} =
      structs_by_client
      |> Map.keys()
      |> Enum.sort()
      |> Enum.reduce({s, []}, fn c, {s, rest} ->
        case direct_loop(s, Map.fetch!(structs_by_client, c), -1) do
          {s, []} -> {s, rest}
          {s, left} -> {s, [{c, left} | rest]}
        end
      end)

    cond do
      rest != [] -> general_apply(s, Map.new(rest), ds)
      ds == %{} -> s
      true -> general_apply(s, %{}, ds)
    end
  end

  def apply(%Store{} = s, structs_by_client, ds), do: general_apply(s, structs_by_client, ds)

  defp direct_loop(s, [], _prev), do: {s, []}

  defp direct_loop(s, [%{kind: kind, id: {client, clock}, len: len} = st | rest] = q, prev)
       when kind != :skip and clock > prev do
    state = Store.get_state(s, client)

    cond do
      clock + len <= state -> direct_loop(s, rest, clock)
      clock > state -> {s, q}
      missing(s, st) != nil -> {s, q}
      true -> direct_loop(integrate_struct(s, st, state - clock), rest, clock)
    end
  end

  defp direct_loop(s, q, _prev), do: {s, q}

  defp general_apply(%Store{} = s, structs_by_client, ds) do
    queues = Map.new(structs_by_client, fn {c, l} -> {c, in_order(l)} end)

    # Pending structs are kept in clock order, so the new ones usually go in front or
    # behind them whole: re-sorting everything on each update made a stream of updates
    # arriving in reverse quadratic.
    queues =
      case s.pending do
        nil -> queues
        pend -> Map.merge(pend, queues, fn _, a, b -> join_in_order(a, b) end)
      end

    {s, rest} = integrate_loop(s, queues)
    rest = rest |> Enum.reject(fn {_, l} -> l == [] end) |> Map.new()
    s = %{s | pending: if(rest == %{}, do: nil, else: rest)}

    # delete sets: retry pending ones together with the new one
    all_ds =
      case s.pending_ds do
        nil -> ds
        pds -> Map.merge(pds, ds, fn _, a, b -> a ++ b end)
      end

    {s, unapplied} = apply_ds(s, all_ds)
    %{s | pending_ds: if(unapplied == %{}, do: nil, else: unapplied)}
  end

  defp in_order(l) do
    if sorted_no_skip?(l, -1),
      do: l,
      else: l |> Enum.reject(&(&1.kind == :skip)) |> Enum.sort_by(fn %{id: {_, k}} -> k end)
  end

  # two lists in clock order (no skips) as one
  defp join_in_order([], b), do: b
  defp join_in_order(a, []), do: a

  defp join_in_order([%{id: {_, a0}} | _] = a, [%{id: {_, b0}} | _] = b) do
    %{id: {_, bn}} = List.last(b)

    cond do
      bn < a0 ->
        b ++ a

      b0 > last_clock(a) ->
        a ++ b

      true ->
        :lists.merge(fn %{id: {_, x}}, %{id: {_, y}} -> x <= y end, a, b)
    end
  end

  defp last_clock(a) do
    %{id: {_, k}} = List.last(a)
    k
  end

  # decoded updates are normally already in clock order with no skips
  defp sorted_no_skip?([], _), do: true
  defp sorted_no_skip?([%{kind: :skip} | _], _), do: false
  defp sorted_no_skip?([%{id: {_, k}} | t], prev) when k > prev, do: sorted_no_skip?(t, k)
  defp sorted_no_skip?(_, _), do: false

  defp integrate_loop(s, queues) do
    {s, queues, progress} =
      Enum.reduce(Map.keys(queues) |> Enum.sort(), {s, queues, false}, fn c, {s, qs, prog} ->
        {s, q, p} = process_queue(s, Map.fetch!(qs, c), false)
        {s, Map.put(qs, c, q), prog or p}
      end)

    if progress, do: integrate_loop(s, queues), else: {s, queues}
  end

  defp process_queue(s, [], p), do: {s, [], p}

  defp process_queue(s, [st | rest] = q, p) do
    {client, clock} = st.id
    state = Store.get_state(s, client)

    cond do
      # part of the struct falls into a hole left by an earlier out-of-order struct
      (gap = Store.skip_overlap(s, client, clock, min(st.len, state - clock))) != nil ->
        case missing(s, st) do
          nil ->
            {a, b} = gap
            s = integrate_struct(s, trim_struct(st, b), a - clock)
            s = Store.fill_skip(s, client, a, b - a)
            process_queue(s, q, true)

          _ ->
            {s, q, p}
        end

      clock + st.len <= state ->
        process_queue(s, rest, p)

      true ->
        case missing(s, st) do
          nil when clock > state ->
            # Previous structs of this client are missing but nothing depends on them, so
            # integrate it now and remember the hole (as yrs does).
            s = Store.add_skip(s, client, state, clock - state)
            s = integrate_struct(s, st, 0)
            process_queue(s, rest, true)

          nil ->
            s = integrate_struct(s, st, state - clock)
            process_queue(s, rest, true)

          _ ->
            {s, q, p}
        end
    end
  end

  # keeps the struct's units before clock `stop`
  defp trim_struct(%{id: {_, k}, len: len} = st, stop) when k + len <= stop, do: st
  defp trim_struct(%{kind: :gc, id: {_, k}} = st, stop), do: %{st | len: stop - k}

  defp trim_struct(%{id: {_, k}} = st, stop) do
    {lc, _} = Content.split(st.content, stop - k)
    %{st | content: lc, len: stop - k}
  end

  defp missing(_s, %{kind: :gc}), do: nil

  defp missing(%{skips: skips} = s, st) when skips != %{} do
    dep = fn
      nil -> nil
      {c, _} = id -> if Store.missing?(s, id), do: c
    end

    dep.(st.origin) || dep.(st.right_origin) ||
      case st.parent do
        {:id, pid} -> dep.(pid)
        _ -> nil
      end
  end

  defp missing(s, %{id: {client, _}, origin: o, right_origin: ro, parent: p}) do
    sv = s.sv

    dep_missing?(sv, client, o) || dep_missing?(sv, client, ro) ||
      case p do
        {:id, pid} -> dep_missing?(sv, client, pid)
        _ -> nil
      end
  end

  # own-client dependencies matter too: a struct may be integrated ahead of its predecessors
  defp dep_missing?(sv, _client, {c, k}) do
    case sv do
      %{^c => state} when k < state -> nil
      _ -> c
    end
  end

  defp dep_missing?(_sv, _client, _), do: nil

  defp integrate_struct(s, %{kind: :gc, id: {c, k}, len: len}, offset) do
    it = Store.new_item({c, k + offset}, nil, nil, nil, nil, nil, nil, {:gc}, len - offset)
    Store.add_struct(s, itm(it, deleted: true))
  end

  defp integrate_struct(s, st, offset) do
    {s, left, left_it} =
      case st.origin do
        nil -> {s, nil, nil}
        o -> Store.clean_end_item(s, o)
      end

    {s, right, right_it, split?} =
      case st.right_origin do
        nil -> {s, nil, nil, false}
        ro -> Store.clean_start_item(s, ro)
      end

    # a split at the right origin may have changed the left item too
    left_it = if split? and left, do: Store.item(s, left), else: left_it

    {s, parent, parent_sub} =
      cond do
        gc_item?(left_it) or gc_item?(right_it) ->
          {s, nil, nil}

        st.parent == nil ->
          cond do
            left_it != nil -> {s, itm(left_it, :parent), itm(left_it, :parent_sub)}
            right_it != nil -> {s, itm(right_it, :parent), itm(right_it, :parent_sub)}
            true -> {s, nil, nil}
          end

        match?({:id, _}, st.parent) ->
          {:id, pid} = st.parent

          case Store.get_item(s, pid) do
            itm(content: {:type, _, _}, id: start) ->
              if Map.has_key?(s.branches, {:item, start}),
                do: {s, {:item, start}, st.parent_sub},
                else: {s, nil, nil}

            _ ->
              {s, nil, nil}
          end

        match?({:root, _}, st.parent) ->
          {:root, name} = st.parent
          {s, bid} = Store.get_or_create_root(s, name, :undefined)
          {s, bid, st.parent_sub}
      end

    it =
      Store.new_item(
        st.id,
        left,
        # clean_end left the origin as the last unit of `left`
        left && st.origin,
        right,
        right,
        parent,
        parent_sub,
        st.content,
        st.len
      )

    # the struct is new here (it starts past the state or in a hole) and its neighbours
    # are at hand
    {s, _} =
      if offset == 0,
        do: Store.integrate_new(s, it, left_it, right_it),
        else: Store.integrate(s, it, offset)

    s
  end

  defp gc_item?(itm(content: {:gc})), do: true
  defp gc_item?(_), do: false

  @doc "Applies a delete set. Returns {s, unapplied_ds}."
  def apply_ds(s, ds) do
    # Updates carry the sender's whole delete set; skip what is already deleted here.
    # (Folding the pending deletions now keeps the work for the next reader too.)
    known = Store.ds_from_store(s)
    s = %{s | dsx: {known, []}}

    Enum.reduce(ds, {s, %{}}, fn {client, ranges}, {s, un} ->
      state = Store.get_state(s, client)
      mine = Map.get(known, client, [])

      # the common case in sync: the sender knows exactly our deletions
      ranges =
        if ranges == mine, do: [], else: subtract_ranges(Store.merge_ranges(ranges), mine)

      # deletions inside holes wait until the holes are filled
      holes = Map.get(s.skips, client, [])

      un =
        Enum.reduce(intersect_ranges(ranges, holes), un, fn {k, l}, un ->
          add_range(un, client, k, l)
        end)

      ranges = subtract_ranges(ranges, holes)

      Enum.reduce(ranges, {s, un}, fn {clock, len}, {s, un} ->
        end_clock = clock + len

        if clock < state do
          un = if state < end_clock, do: add_range(un, client, state, end_clock - state), else: un

          s =
            Store.iterate_range(s, client, clock, min(end_clock, state) - clock, fn s, it ->
              if itm(it, :deleted) or itm(it, :content) == {:gc} or itm(it, :parent) == nil,
                do: s,
                else: Store.delete(s, itm(it, :id))
            end)

          {s, un}
        else
          {s, add_range(un, client, clock, len)}
        end
      end)
    end)
  end

  defp intersect_ranges(_rs, []), do: []

  defp intersect_ranges(rs, holes) do
    for {k, l} <- rs, {a, al} <- holes, max(k, a) < min(k + l, a + al) do
      {max(k, a), min(k + l, a + al) - max(k, a)}
    end
  end

  # both lists sorted and non-overlapping; returns the parts of `rs` not covered by `known`
  defp subtract_ranges([], _known), do: []
  defp subtract_ranges(rs, []), do: rs

  defp subtract_ranges([{k, l} | rest] = rs, [{kk, kl} | krest] = known) do
    cond do
      kk + kl <= k -> subtract_ranges(rs, krest)
      k + l <= kk -> [{k, l} | subtract_ranges(rest, known)]
      k < kk -> [{k, kk - k} | subtract_ranges([{kk, k + l - kk} | rest], known)]
      k + l <= kk + kl -> subtract_ranges(rest, known)
      true -> subtract_ranges([{kk + kl, k + l - kk - kl} | rest], krest)
    end
  end

  defp add_range(ds, c, k, l), do: Map.update(ds, c, [{k, l}], &(&1 ++ [{k, l}]))

  # ------------------------------------------------------------------ update utilities (no doc)

  @doc "Merges several updates into one (by integrating them into a scratch store)."
  def merge_updates(updates) do
    decoded = Enum.map(updates, &decode/1)

    structs =
      Enum.reduce(decoded, %{}, fn {cl, _, _}, acc ->
        Map.merge(acc, cl, fn _, a, b -> a ++ b end)
      end)

    ds =
      Enum.reduce(decoded, %{}, fn {_, d, _}, acc ->
        Map.merge(acc, d, fn _, a, b -> a ++ b end)
      end)

    structs = Map.new(structs, fn {c, l} -> {c, dedupe_structs(l)} end)
    encode_decoded(structs, Store.normalize_ds(ds))
  end

  # Removes duplicated / overlapping structs, keeping a clock-ordered sequence. Overlaps are
  # trimmed by slicing the later struct.
  def dedupe_structs(list) do
    list
    |> Enum.reject(&(&1.kind == :skip))
    |> Enum.sort_by(fn %{id: {_, k}, len: len} -> {k, -len} end)
    |> Enum.reduce({[], nil}, fn %{id: {c, k}, len: len} = st, {acc, next} ->
      cond do
        next == nil or k >= next ->
          {[st | acc], k + len}

        k + len <= next ->
          {acc, next}

        true ->
          off = next - k
          {[slice_decoded(st, off, c, k) | acc], k + len}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  def slice_decoded(%{kind: :gc} = st, off, c, k), do: %{st | id: {c, k + off}, len: st.len - off}

  def slice_decoded(%{kind: :item} = st, off, c, k) do
    content =
      case st.content do
        {:deleted} -> {:deleted}
        other -> elem(Content.split(other, off), 1)
      end

    %{st | id: {c, k + off}, len: st.len - off, origin: {c, k + off - 1}, content: content}
  end

  def state_vector_of_decoded(structs_by_client) do
    structs_by_client
    |> Enum.map(fn {c, l} ->
      l = Enum.reject(l, &(&1.kind == :skip)) |> Enum.sort_by(fn %{id: {_, k}} -> k end)

      # state vector of an update only counts structs contiguous from clock 0
      clock =
        Enum.reduce_while(l, nil, fn %{id: {_, k}, len: len}, acc ->
          cond do
            acc == nil and k == 0 -> {:cont, len}
            acc == nil -> {:halt, nil}
            k <= acc -> {:cont, max(acc, k + len)}
            true -> {:halt, acc}
          end
        end)

      {c, clock}
    end)
    |> Enum.reject(fn {_, k} -> k == nil end)
    |> Map.new()
  end

  def diff_update(update, sv) do
    {structs, ds, _} = decode(update)

    structs =
      structs
      |> Enum.map(fn {c, l} ->
        from = Map.get(sv, c, 0)

        l =
          l
          |> Enum.reject(&(&1.kind == :skip))
          |> Enum.flat_map(fn %{id: {_, k}, len: len} = st ->
            cond do
              k + len <= from -> []
              k >= from -> [st]
              true -> [slice_decoded(st, from - k, c, k)]
            end
          end)

        {c, l}
      end)
      |> Map.new()

    encode_decoded(structs, ds)
  end
end
