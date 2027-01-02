defmodule Yex.Pure.Update do
  @moduledoc false
  # Yjs update format v1: decoding, encoding and integration.
  import Bitwise
  import Yex.Pure.Item
  alias Yex.Pure.{Bulk, ClockIndex, Content, Lib0, Native, Store, Txn, Weak}
  @compile {:inline, read_id: 1, gc_item?: 1, missing_id: 2, read_parent: 2}
  @compile {:inline, left_of: 2, right_of: 2, info: 4, flag: 2}
  @compile {:inline, packed: 1, bits: 1, packed_id: 2, put_whole: 3, put_between: 6, put_id: 2}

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
        {client, r} = Lib0.read_client(r)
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

  # a struct with an origin gets its parent (and key) from there
  defp read_parent(r, info) when (info &&& 0xC0) != 0, do: {nil, r}

  defp read_parent(r, _info) do
    case Lib0.read_var_uint(r) do
      {1, r} ->
        {name, r} = Lib0.read_text(r)
        {{:root, name}, r}

      {_, r} ->
        {id, r} = read_id(r)
        {{:id, id}, r}
    end
  end

  # The shape of typing: a string with an origin and/or a right origin. Its numbers are
  # read in one go (see read_uints/3) instead of one {value, rest} at a time.
  defp read_struct(info, r, client, clock) when (info &&& 0x1F) == 4 and (info &&& 0xC0) != 0 do
    {origin, right_origin, slen, r} = read_ids_and_len(info &&& 0xC0, r)
    if slen > byte_size(r), do: throw({:end_of_buffer, slen})

    {str, r} = :erlang.split_binary(r, slen)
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

    {st, r}
  end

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
        {parent, r} = read_parent(r, info)
        {parent_sub, r} = if (info &&& 0xE0) == 0x20, do: Lib0.read_text(r), else: {nil, r}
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

  defp read_ids_and_len(0xC0, r) do
    {[len, rk, rc, k, c], r} = read_uints(r, 5, [])
    {{Lib0.check_client!(c), k}, {Lib0.check_client!(rc), rk}, len, r}
  end

  defp read_ids_and_len(0x80, r) do
    {[len, k, c], r} = read_uints(r, 3, [])
    {{Lib0.check_client!(c), k}, nil, len, r}
  end

  defp read_ids_and_len(0x40, r) do
    {[len, k, c], r} = read_uints(r, 3, [])
    {nil, {Lib0.check_client!(c), k}, len, r}
  end

  @at_once 64

  @doc """
  Applies a v1 update straight from its bytes, a few structs at a time: what is decoded is
  garbage soon, and what is here already takes no room. Returns `{:ok, store}`, or `:fallback`
  when the update needs the general path (`decode/1` then `apply/3`), which must then start
  again from the store given here. Errors throw as in `decode/1`.

  Does what apply/3 does when nothing waits: client by client, the highest first as updates
  have them, and what cannot go in at once is left for the general loop at the end.
  """
  def apply_direct(%Store{pending: nil, pending_ds: nil} = s, <<0, r::binary>>),
    do: {:ok, direct_ds(s, r, [])}

  # what most messages are: one struct
  def apply_direct(%Store{pending: nil, pending_ds: nil} = s, <<1, 1, r::binary>>) do
    {client, r} = Lib0.read_client(r)
    {clock, r} = Lib0.read_var_uint(r)
    state = Store.get_state(s, client)

    case read_new(r, 1, client, clock, state, 1, []) do
      {[], r, 0, _} -> {:ok, direct_ds(s, r, [])}
      {[st], r, 0, _} -> {:ok, direct_struct(s, r, client, state, st)}
      :fallback -> :fallback
    end
  end

  def apply_direct(%Store{pending: nil, pending_ds: nil} = s, <<1, r::binary>>),
    do: direct_one(s, r)

  def apply_direct(%Store{pending: nil, pending_ds: nil} = s, bin) do
    {n, r} = Lib0.read_var_uint(bin)
    direct_clients(s, r, n, @at_once)
  catch
    # what is malformed is told first
    {:plain, :too_many_steps} = reason ->
      bin |> decode() |> Weak.check_update!()
      throw(reason)
  end

  def apply_direct(_s, _bin), do: :fallback

  # a keystroke has no deletions, and goes on after the one before
  defp direct_struct(
         s,
         <<0, _::binary>> = r,
         client,
         state,
         %{kind: :item, id: {_, state}, origin: {client, ok}, len: len} = st
       )
       when ok == state - 1 and len > 0 do
    case Store.extend_received(s, client, state, st.right_origin, st.content) do
      nil -> direct_general(s, r, client, st)
      s -> s
    end
  end

  defp direct_struct(s, r, client, _state, st), do: direct_general(s, r, client, st)

  defp direct_general(s, r, client, st) do
    case direct_loop(s, [st], -1) do
      {s, [], _} -> direct_ds(s, r, [])
      {s, left, _} -> direct_ds(s, r, [{client, left}])
    end
  end

  defp direct_one(%Store{txn: %{steps_left: :infinity}} = s, r),
    do: direct_clients(s, r, 1, @at_once)

  # Of an update that costs too much and is malformed behind that, the cost is told: what is
  # wrong with a struct read ahead does not count before the ones in front of it are in.
  defp direct_one(s, r) do
    case direct_clients(s, r, 1, @at_once) do
      :fallback -> direct_clients(s, r, 1, 1)
      done -> done
    end
  catch
    :throw, {:plain, :too_many_steps} = reason -> throw(reason)
    _, _ -> direct_clients(s, r, 1, 1)
  end

  # `at_once`: how many structs to read before they go in
  defp direct_clients(s, r, n, at_once), do: direct_clients(s, r, n, at_once, :infinity, [])

  # `rest`: what has to wait for others, by client
  defp direct_clients(s, r, 0, _at_once, _last, rest), do: {:ok, direct_ds(s, r, rest)}

  defp direct_clients(s, r, n, at_once, last, rest) do
    {num, r} = Lib0.read_var_uint(r)
    {client, r} = Lib0.read_client(r)
    {clock, r} = Lib0.read_var_uint(r)

    # (`:infinity` is more than any number)
    case if(client < last,
           do: direct_structs(s, r, num, at_once, client, clock, -1),
           else: :fallback
         ) do
      {s, r, []} -> direct_clients(s, r, n - 1, at_once, client, rest)
      {s, r, left} -> direct_clients(s, r, n - 1, at_once, client, [{client, left} | rest])
      :fallback -> :fallback
    end
  end

  defp direct_ds(s, r, rest) do
    case new_ds(s, r) do
      {ds, s} when ds == %{} and rest == [] -> s
      {ds, s} -> general_apply(s, Map.new(rest), ds)
    end
    |> Store.forget_rows()
  end

  # An update's delete set, not read when it is the store's own: a peer in sync sends its
  # whole delete set with every update (see ds_bin/2). Not worth a look for a short one.
  defp new_ds(s, r) when byte_size(r) < 64, do: {elem(decode_ds(r), 0), s}

  defp new_ds(s, r) do
    {known, s} = ds_bin(s)
    {elem(decode_ds(r, known), 0), s}
  end

  # `{store, what follows the structs, those that cannot go in yet}`
  defp direct_structs(s, r, 0, _at_once, _client, _clock, _prev), do: {s, r, []}

  defp direct_structs(s, r, n, at_once, client, clock, prev) do
    case read_new(r, n, client, clock, Store.get_state(s, client), at_once, []) do
      {structs, r, n, clock} ->
        case direct_loop(s, structs, prev) do
          {s, [], prev} -> direct_structs(s, r, n, at_once, client, clock, prev)
          {s, left, _} -> direct_left(s, left, read_new(r, n, client, clock, 0, :infinity, []))
        end

      :fallback ->
        :fallback
    end
  end

  defp direct_left(s, left, {structs, r, 0, _clock}), do: {s, r, left ++ structs}
  defp direct_left(_s, _left, :fallback), do: :fallback

  # read_structs/5 for `room` structs at most, without those that end before `state`: those
  # are here. `{structs, what follows, how many that are, the clock there}`.
  defp read_new(r, n, _client, clock, _state, room, acc) when n == 0 or room == 0,
    do: {:lists.reverse(acc), r, n, clock}

  defp read_new(<<info, r::binary>>, n, client, clock, state, room, acc) do
    {%{len: len} = st, r} = read_struct(info, r, client, clock)
    next = Lib0.clock_end(clock, len)

    cond do
      weak_link?(st) -> :fallback
      next <= state and st.kind != :skip -> read_new(r, n - 1, client, next, state, room, acc)
      room == :infinity -> read_new(r, n - 1, client, next, state, room, [st | acc])
      true -> read_new(r, n - 1, client, next, state, room - 1, [st | acc])
    end
  end

  defp read_new(<<>>, _n, _client, _clock, _state, _room, _acc), do: throw(:unexpected_end)

  # (these are checked before anything goes in, see Weak.check_update!/1)
  defp weak_link?(%{content: {:type, :weak_link, _}}), do: true
  defp weak_link?(_), do: false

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
    {c, r} = Lib0.read_client(r)
    {k, r} = Lib0.read_var_uint(r)
    {{c, k}, r}
  end

  def decode_ds(bin) do
    {n, rest} = Lib0.read_var_uint(bin)
    decode_ds(rest, n, %{})
  end

  defp decode_ds(r, 0, acc), do: {acc, r}

  defp decode_ds(r, n, acc) do
    {client, r} = Lib0.read_client(r)
    {m, r} = Lib0.read_var_uint(r)

    case read_ranges(r, m, []) do
      {[], r} -> decode_ds(r, n - 1, acc)
      {ranges, r} -> decode_ds(r, n - 1, Map.update(acc, client, ranges, &(&1 ++ ranges)))
    end
  end

  # (empty ones are left out)
  defp read_ranges(r, 0, acc), do: {:lists.reverse(acc), r}

  defp read_ranges(r, m, acc) do
    {[l, k], r} = read_uints(r, 2, [])
    _ = Lib0.clock_end(k, l)
    read_ranges(r, m - 1, if(l > 0, do: [{k, l} | acc], else: acc))
  end

  # The delete set at the start of `bin`, or `%{}` when it is the encoded one in `known`.
  defp decode_ds(bin, known) do
    if known != "" and String.starts_with?(bin, known),
      do: {%{}, binary_part(bin, byte_size(known), byte_size(bin) - byte_size(known))},
      else: decode_ds(bin)
  end

  def decode_sv(bin) do
    {n, rest} = Lib0.read_var_uint(bin)
    read_sv(rest, n, [])
  end

  defp read_sv(r, 0, acc), do: {acc |> :lists.reverse() |> :maps.from_list(), r}

  defp read_sv(r, n, acc) do
    {[k, c], r} = read_uints(r, 2, [])
    read_sv(r, n - 1, [{c, k} | acc])
  end

  # ------------------------------------------------------------------ encoding

  def encode_sv(sv) do
    {n, bytes} =
      sv
      |> Map.keys()
      |> Enum.sort(:desc)
      |> Enum.reduce({0, <<>>}, fn c, {n, acc} ->
        case :erlang.map_get(c, sv) do
          k when k > 0 -> {n + 1, put_id(acc, {c, k})}
          _ -> {n, acc}
        end
      end)

    <<put_uint(<<>>, n)::binary, bytes::binary>>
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
  bytes again and again: encode them once, and let decode/2 skip an equal one. It is kept in
  `extra` (`dsb: {dsx, v1 binary | nil, v2 binary | nil}`), as every edit copies the store
  several times and a field of its own would add to that.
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
      # the highest client first, as Yjs writes them
      |> Enum.sort(:desc)

    [
      Lib0.var_uint(length(entries)),
      Enum.map(entries, fn {c, ranges} ->
        [Lib0.var_uint(c), Lib0.var_uint(length(ranges)), put_ranges(<<>>, ranges)]
      end)
    ]
  end

  defp put_ranges(acc, []), do: acc
  defp put_ranges(acc, [{k, l} | rest]), do: acc |> put_id({k, l}) |> put_ranges(rest)

  @doc """
  Encodes all structs newer than `remote_sv` plus the full delete set. What still waits
  for missing structs goes along, as in Yjs, so that a saved or relayed state loses nothing.
  """
  def encode_state_as_update(%Store{pending: nil, pending_ds: nil} = s, remote_sv) do
    structs = encode_structs(s, remote_sv)
    # (Elixir built that by appending: it has room for more, and is not copied)
    <<structs::binary, store_ds_bin(s)::binary>>
  end

  def encode_state_as_update(%Store{} = s, remote_sv) do
    known = encode_state_as_update(%{s | pending: nil, pending_ds: nil}, remote_sv)
    {structs, ds, _} = decode(known)
    {structs, ds} = add_waiting(s, remote_sv, structs, ds)
    encode_decoded(structs, ds)
  end

  @doc """
  Adds what still waits in `s` to the decoded `structs` and `ds`, which are those of its
  integrated state newer than `remote_sv`.
  """
  def add_waiting(s, remote_sv, structs, ds) do
    # (a waiting struct can also cover clocks that the document has: those stay as they are)
    held = Map.merge(s.sv, remote_sv, fn _, a, b -> max(a, b) end)
    waiting = structs_after(s.pending || %{}, held)
    merge_decoded([{structs, ds}, {waiting, s.pending_ds || %{}}])
  end

  @doc "Appends the store's delete set (v1) to `acc`, in one pass over it."
  def put_store_ds(acc, s) do
    entries =
      Store.reduce_ds(s, fn _ -> <<>> end, fn bin, k, l -> put_id(bin, {k, l}) end)

    Enum.reduce(entries, put_uint(acc, length(entries)), fn {c, n, bin}, acc ->
      <<put_id(acc, {c, n})::binary, bin::binary>>
    end)
  end

  # The structs are appended to one binary: BEAM grows a binary that is only appended to in
  # place, which is cheaper than building and flattening an iolist of small pieces.
  def encode_structs(s, remote_sv), do: encode_specs(s, client_specs(s, remote_sv))

  # The NIF first goes over the clock index to find its structs, however few they are:
  # not worth it for the diff of some edits. So a client's structs are written from here
  # as long as they are few, and by the NIF when there turn out to be more.
  @native_structs 16
  # (a small integer: comparing it with an atom at every struct took a tenth longer)
  @no_limit 0xFFFFFFFFFFFF

  defp encode_specs(s, specs) do
    limit = if Native.enabled?(), do: @native_structs, else: @no_limit

    with :many <- encode_walk(s, specs, limit),
         :fallback <- encode_native(s, specs) do
      encode_walk(s, specs, @no_limit)
    else
      {:ok, bin} -> bin
      bin -> bin
    end
  end

  defp encode_native(s, specs),
    do: Native.encode_structs(s.items, s.index, native_specs(s, specs), wanted(s, specs))

  @doc "The Elixir encoder for `encode_structs/2`: the reference for the NIF, and its fallback."
  def encode_structs_elixir(s, specs), do: encode_walk(s, specs, @no_limit)

  # :many when there are more than `limit` structs to send
  defp encode_walk(s, specs, limit),
    do: encode_walk(specs, s, limit, put_uint(<<>>, length(specs)))

  defp encode_walk([], _s, _limit, acc), do: acc

  defp encode_walk([{c, clock} | rest], s, limit, acc) do
    with {n, bin} <- walk_client(s, c, clock, limit) do
      acc = <<acc |> put_uint(n) |> put_id({c, clock})::binary, bin::binary>>
      encode_walk(rest, s, limit - n, acc)
    end
  end

  @doc "`specs` as the NIFs take them: `[{client, from_clock, start_of_the_struct_holding_it}]`."
  def native_specs(s, specs) do
    Enum.map(specs, fn {c, clock} ->
      {_, k} = Store.find_start(s, {c, clock})
      {c, clock, k}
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

  # The client's structs from `clock` on, written as they are found by stepping from one
  # to the next by clock (they tile the clocks). `{count, bytes}`, or :many past `limit`.
  defp walk_client(s, c, clock, limit) do
    {_, k} = id = Store.find_start(s, {c, clock})
    itm(len: len) = it = :erlang.map_get(id, s.items)
    walk_structs(s, c, k + len, Store.get_state(s, c), put_item(<<>>, it, clock - k), 1, limit)
  end

  # the ones that start in `[k, stop)`, after the `n` in `acc`
  defp walk_structs(%{items: items}, c, k, stop, acc, n, limit),
    do: walk_items(items, {c, packed(c), bits(c)}, k, stop, acc, n, limit)

  defp walk_items(_items, _own, k, stop, acc, n, _limit) when k >= stop, do: {n, acc}
  defp walk_items(_items, _own, _k, _stop, _acc, n, limit) when n >= limit, do: :many

  defp walk_items(items, {c, _, _} = own, k, stop, acc, n, limit) do
    itm(len: len) = it = :erlang.map_get({c, k}, items)
    walk_items(items, own, k + len, stop, put_whole(acc, it, own), n + 1, limit)
  end

  # An unsigned varint as one integer of so many bits. Every append to a binary costs the
  # same whatever its size, so what is known of a struct goes in at once.
  defp packed(n) when n < 0x80, do: n
  defp packed(n) when n < 0x4000, do: (n &&& 0x7F) <<< 8 ||| n >>> 7 ||| 0x8000

  defp packed(n) when n < 0x200000,
    do: (n &&& 0x7F) <<< 16 ||| (n &&& 0x3F80) <<< 1 ||| n >>> 14 ||| 0x808000

  defp packed(n) when n < 0x10000000 do
    (n &&& 0x7F) <<< 24 ||| (n &&& 0x3F80) <<< 9 ||| (n &&& 0x1FC000) >>> 6 ||| n >>> 21 |||
      0x80808000
  end

  # (the usual client id)
  defp packed(n) when n < 0x800000000 do
    (n &&& 0x7F) <<< 32 ||| (n &&& 0x3F80) <<< 17 ||| (n &&& 0x1FC000) <<< 2 |||
      (n &&& 0xFE00000) >>> 13 ||| n >>> 28 ||| 0x8080808000
  end

  defp packed(n), do: packed(n >>> 7, (n &&& 0x7F) ||| 0x80)

  defp packed(n, acc) when n < 0x80, do: acc <<< 8 ||| n
  defp packed(n, acc), do: packed(n >>> 7, acc <<< 8 ||| (n &&& 0x7F) ||| 0x80)

  defp bits(n) when n < 0x80, do: 8
  defp bits(n) when n < 0x4000, do: 16
  defp bits(n) when n < 0x200000, do: 24
  defp bits(n) when n < 0x10000000, do: 32
  defp bits(n) when n < 0x800000000, do: 40
  defp bits(n), do: 40 + bits(n >>> 35)

  # A whole struct. The bytes of its own client are at hand: typing makes mostly strings whose
  # origins are of the same client.
  defp put_whole(acc, itm(content: {:string, s}, origin: o, right_origin: ro) = it, own)
       when o != nil or ro != nil,
       do: put_between(acc, 4, it, own, byte_size(s), s)

  defp put_whole(acc, itm(content: {:deleted}, origin: o, right_origin: ro, len: len) = it, own)
       when o != nil or ro != nil,
       do: put_between(acc, 1, it, own, len, <<>>)

  defp put_whole(acc, it, _own), do: put_item(acc, it, 0)

  defp put_between(acc, ref, itm(origin: o, right_origin: ro, parent_sub: ps), own, n, bytes) do
    {oc, ocs, ok, oks} = packed_id(o, own)
    {rc, rcs, rk, rks} = packed_id(ro, own)

    <<acc::binary, info(ref, o, ro, ps), oc::size(ocs), ok::size(oks), rc::size(rcs),
      rk::size(rks), packed(n)::size(bits(n)), bytes::binary>>
  end

  defp packed_id(nil, _own), do: {0, 0, 0, 0}
  defp packed_id({c, k}, {c, cv, cs}), do: {cv, cs, packed(k), bits(k)}
  defp packed_id({c, k}, _own), do: {packed(c), bits(c), packed(k), bits(k)}

  defp put_item(acc, itm(content: {:gc}, len: len), off),
    do: put_uint(<<acc::binary, 0>>, len - off)

  # the common case: a whole item
  defp put_item(
         acc,
         itm(origin: o, right_origin: ro, parent_sub: ps, content: c, len: len) = it,
         0
       ) do
    acc = <<acc::binary, info(Content.ref(c), o, ro, ps)>>
    acc = if o, do: put_id(acc, o), else: acc
    acc = if ro, do: put_id(acc, ro), else: acc
    acc = if o == nil and ro == nil, do: put_parent(acc, itm(it, :parent), ps), else: acc
    put_content(acc, c, len)
  end

  defp put_item(acc, it, off),
    do: <<acc::binary, IO.iodata_to_binary(write_item(nil, it, off))::binary>>

  defp put_parent(acc, {:root, name}, nil), do: put_str(<<acc::binary, 1>>, name)

  defp put_parent(acc, {:root, name}, key),
    do: <<put_str(<<acc::binary, 1>>, name)::binary, put_str(<<>>, key)::binary>>

  # (`:item` or `:id`)
  defp put_parent(acc, {_, {c, k}}, nil),
    do: <<acc::binary, 0, packed(c)::size(bits(c)), packed(k)::size(bits(k))>>

  defp put_parent(acc, {_, {c, k}}, key) do
    n = byte_size(key)

    <<acc::binary, 0, packed(c)::size(bits(c)), packed(k)::size(bits(k)),
      packed(n)::size(bits(n)), key::binary>>
  end

  # parent lost (e.g. through gc), but item still referenced
  defp put_parent(acc, nil, nil), do: <<acc::binary, 1, 0>>
  defp put_parent(acc, nil, key), do: put_str(<<acc::binary, 1, 0>>, key)

  defp put_content(acc, {:deleted}, len), do: put_uint(acc, len)
  defp put_content(acc, {:string, str}, _len), do: put_str(acc, str)

  defp put_content(acc, {:any, values}, len),
    do: Enum.reduce(values, put_uint(acc, len), &put_any(&2, &1))

  defp put_content(acc, c, _len),
    do: <<acc::binary, IO.iodata_to_binary(Content.encode(c))::binary>>

  # Lib0.any/1 at the end of a binary, for the values there are most of
  defp put_any(acc, n) when is_integer(n) and n >= 0 and n < 64, do: <<acc::binary, 125, n>>
  defp put_any(acc, true), do: <<acc::binary, 120>>
  defp put_any(acc, false), do: <<acc::binary, 121>>
  defp put_any(acc, nil), do: <<acc::binary, 126>>

  defp put_any(acc, s) when is_binary(s) do
    n = byte_size(s)
    tag = if Lib0.valid_utf8?(s), do: 119, else: 116
    <<acc::binary, tag, packed(n)::size(bits(n)), s::binary>>
  end

  defp put_any(acc, l) when is_list(l),
    do: Enum.reduce(l, put_uint(<<acc::binary, 117>>, length(l)), &put_any(&2, &1))

  defp put_any(acc, m) when is_map(m) and not is_struct(m) do
    Enum.reduce(m, put_uint(<<acc::binary, 118>>, map_size(m)), fn {k, v}, acc ->
      acc |> put_str(to_string(k)) |> put_any(v)
    end)
  end

  defp put_any(acc, v), do: <<acc::binary, IO.iodata_to_binary(Lib0.any(v))::binary>>

  defp put_id(acc, {c, k}),
    do: <<acc::binary, packed(c)::size(bits(c)), packed(k)::size(bits(k))>>

  defp put_str(acc, str) do
    n = byte_size(str)
    <<acc::binary, packed(n)::size(bits(n)), str::binary>>
  end

  @doc false
  def put_uint(acc, n), do: <<acc::binary, packed(n)::size(bits(n))>>

  @doc "The clients a peer at `remote_sv` needs, in output order: `[{client, from_clock}]`."
  def client_specs(s, remote_sv) do
    s.sv
    |> Enum.filter(fn {c, k} -> newer?(remote_sv, c, k) end)
    |> Enum.sort(:desc)
    |> Enum.map(fn {c, _} -> {c, Map.get(remote_sv, c, 0)} end)
  end

  defp newer?(sv, c, k), do: k > Map.get(sv, c, 0)

  @doc "Encodes one stored item with offset."
  def write_item(_s, itm(content: {:gc}, len: len), offset),
    do: [<<0>>, Lib0.var_uint(len - offset)]

  def write_item(_s, itm(id: {c, k}, len: len) = it, offset) do
    {origin, content} =
      if offset > 0,
        do: {{c, k + offset - 1}, Content.tail(itm(it, :content), offset, len)},
        else: {itm(it, :origin), itm(it, :content)}

    ps = itm(it, :parent_sub)
    write_fields(origin, itm(it, :right_origin), itm(it, :parent), ps, content, len - offset)
  end

  defp write_fields(origin, right_origin, parent, parent_sub, content, len) do
    [
      info(Content.ref(content), origin, right_origin, parent_sub),
      if(origin, do: write_id(origin), else: []),
      if(right_origin, do: write_id(right_origin), else: []),
      if(origin || right_origin, do: [], else: write_parent(parent, parent_sub)),
      case content do
        {:deleted} -> Lib0.var_uint(len)
        other -> Content.encode(other)
      end
    ]
  end

  @doc false
  # the first byte of a struct: the kind of content and which fields follow
  def info(ref, origin, right_origin, parent_sub) do
    (ref &&& 0x1F) ||| flag(origin, 0x80) ||| flag(right_origin, 0x40) ||| flag(parent_sub, 0x20)
  end

  defp flag(nil, _bit), do: 0
  defp flag(_field, bit), do: bit

  defp write_parent(parent, nil), do: write_parent(parent)
  defp write_parent(parent, key), do: [write_parent(parent), Lib0.var_string(key)]

  defp write_parent({:root, name}), do: [Lib0.var_uint(1), Lib0.var_string(name)]
  defp write_parent({_, id}), do: [Lib0.var_uint(0), write_id(id)]
  # parent lost (e.g. through gc), but item still referenced
  defp write_parent(nil), do: [Lib0.var_uint(1), Lib0.var_string("")]

  def write_id({c, k}), do: [Lib0.var_uint(c), Lib0.var_uint(k)]

  @doc "Update produced by a transaction."
  def encode_txn_update(s, before_state, ds, touched \\ nil)

  def encode_txn_update(s, before_state, ds, nil),
    do: IO.iodata_to_binary([encode_structs(s, before_state), encode_ds(ds)])

  # only the clients the transaction touched can have structs past `before_state`: a server
  # document holds many clients, and a keystroke touches one
  def encode_txn_update(s, before_state, ds, touched)
      when map_size(touched) == 1 and map_size(ds) <= 1 do
    [c] = Map.keys(touched)
    before = Map.get(before_state, c, 0)

    case s.sv do
      %{^c => state} when state > before ->
        {_, k} = id = Store.find_start(s, {c, before})
        itm(len: len) = it = :erlang.map_get(id, s.items)

        s
        |> put_txn_structs(c, before, state, it, before - k, k + len)
        |> put_txn_ds(ds)

      _ ->
        put_txn_ds(<<0>>, ds)
    end
  end

  def encode_txn_update(s, before_state, ds, touched),
    do: encode_txn_specs(s, before_state, ds, touched)

  # the usual: a client added a struct, or went on with one
  defp put_txn_structs(_s, c, before, state, it, offset, state),
    do:
      put_one(
        <<257::16, packed(c)::size(bits(c)), packed(before)::size(bits(before))>>,
        it,
        offset
      )

  defp put_txn_structs(s, c, before, state, it, offset, k) do
    first = put_one(<<>>, it, offset)
    {n, bytes} = walk_structs(s, c, k, state, first, 1, @no_limit)

    <<1, packed(n)::size(bits(n)), packed(c)::size(bits(c)), packed(before)::size(bits(before)),
      bytes::binary>>
  end

  # (normalized: the ranges as they are to be written)
  defp put_txn_ds(acc, ds) when ds == %{}, do: <<acc::binary, 0>>

  defp put_txn_ds(acc, ds) do
    [{c, ranges}] = Map.to_list(ds)
    n = length(ranges)
    acc = <<acc::binary, 1, packed(c)::size(bits(c)), packed(n)::size(bits(n))>>
    put_ranges(acc, ranges)
  end

  # a struct from `offset` on
  defp put_one(acc, it, 0), do: put_item(acc, it, 0)

  defp put_one(acc, itm(id: {c, k}, len: len, right_origin: ro, content: content) = it, offset)
       when elem(content, 0) in [:string, :any, :any_chunks] do
    {rc, rcs, rk, rks} = packed_id(ro, nil)
    ok = k + offset - 1

    acc =
      <<acc::binary, info(Content.ref(content), c, ro, itm(it, :parent_sub)),
        packed(c)::size(bits(c)), packed(ok)::size(bits(ok)), rc::size(rcs), rk::size(rks)>>

    put_content(acc, Content.tail(content, offset, len), len - offset)
  end

  defp put_one(acc, it, offset), do: put_item(acc, it, offset)

  defp encode_txn_specs(s, before_state, ds, touched) do
    changed =
      for {c, _} <- touched, newer?(before_state, c, Store.get_state(s, c)), do: c

    specs =
      changed
      |> Enum.sort(:desc)
      |> Enum.map(fn c -> {c, Map.get(before_state, c, 0)} end)

    IO.iodata_to_binary([encode_specs(s, specs), encode_ds(ds)])
  end

  # Encodes decoded (not integrated) structs, e.g. pending ones.
  def encode_decoded(structs_by_client, ds) do
    clients =
      structs_by_client
      |> tile()
      |> Enum.reject(fn {_, l} -> l == [] end)
      |> Enum.sort_by(fn {c, _} -> -c end)

    IO.iodata_to_binary([
      Lib0.var_uint(length(clients)),
      Enum.map(clients, fn {c, structs} ->
        [%{id: {_, k0}} | _] = structs

        [
          Lib0.var_uint(length(structs)),
          Lib0.var_uint(c),
          Lib0.var_uint(k0),
          Enum.map(structs, &write_decoded/1)
        ]
      end),
      encode_ds(ds)
    ])
  end

  @doc """
  The structs of each client as an update holds them, each starting where the one before
  ends: in clock order, without overlaps, and with a skip wherever clocks are missing.
  """
  def tile(structs_by_client),
    do: Map.new(structs_by_client, fn {c, l} -> {c, l |> dedupe_structs() |> fill_gaps()} end)

  defp fill_gaps([%{id: {c, k}, len: len} = st | [%{id: {_, next}} | _] = rest])
       when k + len < next,
       do: [st, %{kind: :skip, id: {c, k + len}, len: next - k - len} | fill_gaps(rest)]

  defp fill_gaps([st | rest]), do: [st | fill_gaps(rest)]
  defp fill_gaps([]), do: []

  def write_decoded(%{kind: :gc, len: len}), do: [<<0>>, Lib0.var_uint(len)]
  def write_decoded(%{kind: :skip, len: len}), do: [<<10>>, Lib0.var_uint(len)]

  def write_decoded(%{kind: :item} = st),
    do: write_fields(st.origin, st.right_origin, st.parent, st.parent_sub, st.content, st.len)

  # ------------------------------------------------------------------ applying

  @doc """
  Applies update `bin` (v1, or v2 with `version` :v2) to a store with no structs and no open
  transaction in one native pass: the same store as `Txn.begin |> apply |> Txn.commit` would
  give, when nothing in that commit is observable (no subscriptions, undo managers or sub
  documents). Returns `{:ok, store}` or `:fallback`.
  """
  def load_into_empty(%Store{} = s, bin, version \\ :v1) do
    with true <- Native.enabled?() and loadable?(s),
         {:ok, {items, index, sv, branches, dsx}} <- load(s, bin, version) do
      index = Map.new(index, fn {c, buckets} -> {c, ClockIndex.from_buckets(buckets)} end)

      s = %{
        s
        | items: items,
          index: index,
          sv: sv,
          branches: branches,
          dsx: {dsx, []},
          marks: %{}
      }

      {:ok, Txn.cleanup_loaded(s)}
    else
      _ -> :fallback
    end
  end

  defp load(s, bin, version) do
    roots = for {{:root, name}, b} <- s.branches, do: {name, b.kind, b.tag}
    load = if version == :v2, do: &Native.load_v2/4, else: &Native.load_v1/4
    with_heap_for(bin, version, fn -> load.(bin, roots, s.offset_kind == :utf16, s.skip_gc) end)
  end

  # The loaded store is one big term (about 3 words per v1 byte, 6 per v2 byte).
  # Growing the heap to fit it ahead saves the series of collections that would
  # otherwise copy it again and again as the heap grows step by step. The estimate can be far
  # too high (one long binary takes a few words), so a process with a limit on its heap, which
  # would be killed for it, goes without.
  @max_heap_hint 32_000_000
  defp with_heap_for(bin, version, fun) do
    case Process.info(self(), :max_heap_size) do
      {:max_heap_size, %{size: 0}} -> with_big_heap(bin, version, fun)
      _ -> fun.()
    end
  end

  defp with_big_heap(bin, version, fun) do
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
      s.subs == %{} and not is_map_key(s.extra, :undo) and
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
  # The common case of a sync message: nothing waits, and every struct can go
  # in as it comes. One pass, client by client, the highest first; whatever cannot (a missing dependency,
  # a gap, structs out of order) is left with the rest of its client's list to the
  # general loop below, which then sees the same state its own first pass would.
  def apply(%Store{} = s, structs_by_client, ds),
    do: s |> take_in(structs_by_client, ds) |> Store.forget_rows()

  defp take_in(%Store{pending: nil, pending_ds: nil} = s, structs_by_client, ds) do
    {s, rest} =
      structs_by_client
      |> Map.keys()
      |> Enum.sort(:desc)
      |> Enum.reduce({s, []}, fn c, {s, rest} ->
        case direct_loop(s, Map.fetch!(structs_by_client, c), -1) do
          {s, [], _} -> {s, rest}
          {s, left, _} -> {s, [{c, left} | rest]}
        end
      end)

    cond do
      rest != [] -> general_apply(s, Map.new(rest), ds)
      ds == %{} -> s
      true -> general_apply(s, %{}, ds)
    end
  end

  defp take_in(%Store{} = s, structs_by_client, ds), do: general_apply(s, structs_by_client, ds)

  # `prev`: the clock of the struct before. Also gives that of the last one.
  defp direct_loop(s, q, prev) do
    case Bulk.take(s, q) do
      {s, q, last} -> direct_next(s, q, last)
      nil -> direct_next(s, q, prev)
    end
  end

  defp direct_next(s, [], prev), do: {s, [], prev}

  defp direct_next(s, [%{kind: kind, id: {client, clock}, len: len} = st | rest] = q, prev)
       when kind != :skip and clock > prev do
    state = Store.get_state(s, client)

    cond do
      clock + len <= state -> direct_loop(s, rest, clock)
      clock > state -> {s, q, prev}
      missing(s, st) != nil -> {s, q, prev}
      true -> direct_loop(integrate_struct(s, st, state - clock), rest, clock)
    end
  end

  defp direct_next(s, q, prev), do: {s, q, prev}

  # (deletions only)
  defp general_apply(%Store{pending: nil, pending_ds: nil} = s, structs_by_client, ds)
       when structs_by_client == %{} do
    case apply_ds(s, ds) do
      {s, unapplied} when unapplied == %{} -> s
      {s, unapplied} -> %{s | pending_ds: unapplied}
    end
  end

  defp general_apply(%Store{} = s, structs_by_client, ds) do
    queues = Map.new(structs_by_client, fn {c, l} -> {c, in_order(l)} end)

    # Pending structs are kept in clock order, so the new ones usually go in front or
    # behind them whole: re-sorting everything on each update made a stream of updates
    # arriving in reverse quadratic.
    queues =
      case s.pending do
        nil -> queues
        pend -> join_structs(pend, queues)
      end

    {s, rest} = integrate_all(s, queues)
    rest = rest |> Enum.reject(fn {_, l} -> l == [] end) |> Map.new()
    s = %{s | pending: if(rest == %{}, do: nil, else: rest)}

    # delete sets: retry pending ones together with the new one
    all_ds =
      case s.pending_ds do
        nil -> ds
        pds -> join_ds(pds, ds)
      end

    {s, unapplied} = apply_ds(s, all_ds)
    %{s | pending_ds: if(unapplied == %{}, do: nil, else: unapplied)}
  end

  @doc "What waits after `b` came in too, both as an apply left them: `{structs, ds}`."
  def join_waiting({structs_a, ds_a}, {structs_b, ds_b}),
    do: {join_structs(structs_a, structs_b), join_ds(ds_a, ds_b)}

  defp join_structs(a, b), do: Map.merge(a, b, fn _, a, b -> join_in_order(a, b) end)
  defp join_ds(a, b), do: Map.merge(a, b, fn _, a, b -> Store.merge_ranges(a ++ b) end)

  @doc "Whether an apply would take some of what waits: the first struct of a client, or a deletion."
  def ready?(s, structs, ds) do
    Enum.any?(structs, fn
      {client, [%{id: {_, clock}} = st | _]} ->
        clock <= Store.get_state(s, client) and missing(s, st) == nil

      {_client, []} ->
        false
    end) or
      Enum.any?(ds, fn {client, ranges} ->
        state = Store.get_state(s, client)
        Enum.any?(ranges, fn {clock, _} -> clock < state end)
      end)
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
        fn %{id: {_, x}}, %{id: {_, y}} -> x <= y end |> :lists.merge(a, b) |> drop_repeated()
    end
  end

  # a client that syncs again sends what already waits once more
  defp drop_repeated([%{id: id, len: len} = st, %{id: id, len: len} | rest]),
    do: drop_repeated([st | rest])

  defp drop_repeated([st | rest]), do: [st | drop_repeated(rest)]
  defp drop_repeated([]), do: []

  defp last_clock(a) do
    %{id: {_, k}} = List.last(a)
    k
  end

  # decoded updates are normally already in clock order with no skips
  defp sorted_no_skip?([], _), do: true
  defp sorted_no_skip?([%{kind: :skip} | _], _), do: false
  defp sorted_no_skip?([%{id: {_, k}} | t], prev) when k > prev, do: sorted_no_skip?(t, k)
  defp sorted_no_skip?(_, _), do: false

  # Takes in what can go in, the highest client first. A client whose next struct builds on
  # one that is not here yet waits for that one, and goes on once it is in: going through all
  # clients again instead would be quadratic when each builds on the one after it.
  defp integrate_all(s, queues),
    do: integrate_all(s, queues, queues |> Map.keys() |> Enum.sort(:desc), %{})

  defp integrate_all(s, queues, [], _waiting), do: {s, queues}

  defp integrate_all(s, queues, [client | clients], waiting) do
    before = Store.get_state(s, client)
    {s, queue, missing} = process_queue(s, Map.fetch!(queues, client))
    queues = Map.put(queues, client, queue)
    waiting = wait_for(waiting, missing, client)

    case Store.get_state(s, client) do
      ^before ->
        integrate_all(s, queues, clients, waiting)

      state ->
        {clients, waiting} = wake(waiting, client, state, clients)
        integrate_all(s, queues, clients, waiting)
    end
  end

  # waiting: the client that others wait for => {the clock they need, who waits}
  defp wait_for(waiting, nil, _client), do: waiting

  defp wait_for(waiting, {dep, clock}, client) do
    set = Map.get_lazy(waiting, dep, &:gb_sets.new/0)
    Map.put(waiting, dep, :gb_sets.add({clock, client}, set))
  end

  defp wake(waiting, dep, state, clients) do
    case waiting do
      %{^dep => set} ->
        {clients, set} = take_ready(set, state, clients)
        {clients, Map.put(waiting, dep, set)}

      _ ->
        {clients, waiting}
    end
  end

  defp take_ready(set, state, clients) do
    if :gb_sets.is_empty(set) do
      {clients, set}
    else
      case :gb_sets.take_smallest(set) do
        {{clock, client}, set} when clock < state -> take_ready(set, state, [client | clients])
        _ -> {clients, set}
      end
    end
  end

  # What is left of a client's structs, and the id that the first of them waits for. After
  # a gap in the client's own structs that is nil: nothing in this update fills it.
  defp process_queue(s, q) do
    case Bulk.take(s, q) do
      {s, q, _last} -> process_next(s, q)
      nil -> process_next(s, q)
    end
  end

  defp process_next(s, []), do: {s, [], nil}

  defp process_next(s, [st | rest] = q) do
    {client, clock} = st.id
    state = Store.get_state(s, client)

    cond do
      clock + st.len <= state ->
        process_queue(s, rest)

      clock > state ->
        {s, q, nil}

      true ->
        case missing(s, st) do
          nil -> s |> integrate_struct(st, state - clock) |> process_queue(rest)
          id -> {s, q, id}
        end
    end
  end

  # the first id that the struct builds on and that is not here yet
  defp missing(_s, %{kind: :gc}), do: nil

  defp missing(%{sv: sv}, %{origin: o, right_origin: ro, parent: p}) do
    missing_id(sv, o) || missing_id(sv, ro) ||
      case p do
        {:id, pid} -> missing_id(sv, pid)
        _ -> nil
      end
  end

  defp missing_id(sv, {c, k} = id) do
    case sv do
      %{^c => state} when k < state -> nil
      _ -> id
    end
  end

  defp missing_id(_sv, _), do: nil

  defp integrate_struct(s, %{kind: :gc, id: {c, k}, len: len}, offset) do
    id = {c, k + offset}
    len = len - offset
    it = itm(id: id, len: len, content: {:gc}, deleted: true)
    Store.add_struct(s, it)
  end

  defp integrate_struct(s, st, offset) do
    {s, left, left_it} = left_of(s, st.origin)
    {s, right, right_it, split?} = right_of(s, st.right_origin)

    # a split at the right origin may have changed the left item too
    left_it = if split? and left, do: Store.item(s, left), else: left_it
    near = left_it || right_it

    {s, parent, parent_sub} =
      if gc_item?(near) or gc_item?(right_it),
        do: {s, nil, nil},
        else: struct_parent(s, st.parent, st.parent_sub, near)

    it =
      itm(
        id: st.id,
        len: st.len,
        left: left,
        right: right,
        # clean_end left the origin as the last unit of `left`
        origin: left && st.origin,
        right_origin: right,
        parent: parent,
        parent_sub: parent_sub,
        content: st.content,
        ulen: Store.string_bytes(st.content)
      )

    # the struct is new here (it starts past the state) and its neighbours
    # are at hand
    {s, _} =
      if offset == 0,
        do: Store.integrate_new(s, it, left_it, right_it),
        else: Store.integrate(s, it, offset)

    s
  end

  defp left_of(s, nil), do: {s, nil, nil}
  defp left_of(s, origin), do: Store.clean_end_item(s, origin)

  defp right_of(s, nil), do: {s, nil, nil, false}
  defp right_of(s, right_origin), do: Store.clean_start_item(s, right_origin)

  # (`near`: a neighbour, whose parent it shares when it brings none)
  defp struct_parent(s, nil, _key, nil), do: {s, nil, nil}

  defp struct_parent(s, nil, _key, near),
    do: {s, itm(near, :parent), itm(near, :parent_sub)}

  defp struct_parent(s, {:root, name}, key, _near) do
    {s, bid} = Store.get_or_create_root(s, name, :undefined)
    {s, bid, key}
  end

  defp struct_parent(s, {:id, pid}, key, _near) do
    with itm(content: {:type, _, _}, id: start) <- Store.get_item(s, pid),
         true <- is_map_key(s.branches, {:item, start}) do
      {s, {:item, start}, key}
    else
      _ -> {s, nil, nil}
    end
  end

  defp gc_item?(itm(content: {:gc})), do: true
  defp gc_item?(_), do: false

  @doc "Applies a delete set. Returns {s, unapplied_ds}."
  def apply_ds(s, ds) do
    {s, todo} = new_deletions(s, ds)

    # (the highest client first, the order updates have them in)
    todo
    |> Enum.sort(:desc)
    |> Enum.reduce({s, %{}}, fn {client, ranges}, acc ->
      state = Store.get_state(s, client)
      Enum.reduce(ranges, acc, &delete_range(&2, client, &1, state))
    end)
  end

  # An update carries what its transaction deleted, or the sender's whole delete set.
  # A few ranges are looked up struct by struct: comparing with the store's delete set
  # costs a pass over all of it.
  @few_ranges 16
  @few_structs 64

  # What of `ds` is not deleted here yet: {s, ranges by client}.
  defp new_deletions(s, ds) do
    few =
      if Enum.reduce(ds, 0, fn {_, rs}, n -> n + length(rs) end) <= @few_ranges,
        do: look_up_deletions(s, ds)

    if few, do: {s, few}, else: compare_deletions(s, ds)
  end

  # nil when the ranges cover many structs
  defp look_up_deletions(s, ds) do
    {todo, left} =
      Enum.map_reduce(ds, @few_structs, fn {client, ranges}, left ->
        {acc, left} =
          ranges |> Store.merge_ranges() |> Enum.reduce({[], left}, &undeleted(s, client, &1, &2))

        {{client, Enum.reverse(acc)}, left}
      end)

    if left > 0, do: todo
  end

  # adds the parts of the range that are not deleted to `acc`, the last one first
  defp undeleted(_s, _client, {_clock, len}, {acc, left}) when len <= 0 or left <= 0,
    do: {acc, left}

  defp undeleted(s, client, {clock, len}, {acc, left}) do
    case Store.get_item(s, {client, clock}) do
      # past the client's state
      nil ->
        {add_undeleted(acc, clock, len), left - 1}

      itm(id: {_, start}, len: ilen, deleted: deleted) ->
        n = min(start + ilen - clock, len)
        acc = if deleted, do: acc, else: add_undeleted(acc, clock, n)
        undeleted(s, client, {clock + n, len - n}, {acc, left - 1})
    end
  end

  defp add_undeleted([{k, l} | acc], clock, len) when k + l == clock, do: [{k, l + len} | acc]
  defp add_undeleted(acc, clock, len), do: [{clock, len} | acc]

  defp compare_deletions(s, ds) do
    # (Folding the pending deletions now keeps the work for the next reader too.)
    known = Store.ds_from_store(s)

    todo =
      for {client, ranges} <- ds do
        mine = Map.get(known, client, [])

        # the common case in sync: the sender knows exactly our deletions
        {client,
         if(ranges == mine, do: [], else: subtract_ranges(Store.merge_ranges(ranges), mine))}
      end

    {%{s | dsx: {known, []}}, todo}
  end

  # deletes what is known of the range; the rest waits in `un`
  defp delete_range({s, un}, client, {clock, len}, state) when clock >= state,
    do: {s, add_range(un, client, clock, len)}

  defp delete_range({s, un}, client, {clock, len}, state) do
    stop = clock + len
    un = if state < stop, do: add_range(un, client, state, stop - state), else: un
    {Store.iterate_range(s, client, clock, min(stop, state) - clock, &delete_struct/2), un}
  end

  defp delete_struct(s, it) do
    if itm(it, :deleted) or itm(it, :content) == {:gc} or itm(it, :parent) == nil,
      do: s,
      else: Store.delete(s, itm(it, :id))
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

  # ------------------------------------------------------------------ decoded structs

  @doc "Several `{structs, delete set}` as one."
  def merge_decoded(decoded) do
    # (from the last on: `++` copies its left side, the few of one update)
    {structs, ds} =
      List.foldr(decoded, {%{}, %{}}, fn {cl, d}, {structs, ds} ->
        {Map.merge(cl, structs, fn _, a, b -> a ++ b end),
         Map.merge(d, ds, fn _, a, b -> a ++ b end)}
      end)

    structs = Map.new(structs, fn {c, l} -> {c, dedupe_structs(l)} end)
    {structs, Store.normalize_ds(ds)}
  end

  # Removes duplicated / overlapping structs, keeping a clock-ordered sequence. Overlaps are
  # trimmed by slicing the later struct.
  defp dedupe_structs(list) do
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

  defp slice_decoded(%{kind: :gc} = st, off, c, k),
    do: %{st | id: {c, k + off}, len: st.len - off}

  defp slice_decoded(%{kind: :item} = st, off, c, k) do
    content =
      case st.content do
        {:deleted} -> {:deleted}
        other -> elem(Content.split(other, off), 1)
      end

    %{st | id: {c, k + off}, len: st.len - off, origin: {c, k + off - 1}, content: content}
  end

  @doc "The clocks up to which the structs of each client leave no gap."
  def state_vector_of_decoded(structs_by_client) do
    for {c, l} <- structs_by_client,
        clock = l |> Enum.reject(&(&1.kind == :skip)) |> Enum.sort_by(& &1.id) |> tiled(nil),
        into: %{},
        do: {c, clock}
  end

  defp tiled([%{id: {_, 0}, len: len} | rest], nil), do: tiled(rest, len)

  defp tiled([%{id: {_, k}, len: len} | rest], clock) when clock != nil and k <= clock,
    do: tiled(rest, max(clock, k + len))

  defp tiled(_structs, clock), do: clock

  @doc "Where the structs of each client start and end: `%{from: clocks, to: clocks}`."
  def clock_ranges(structs_by_client) do
    ranges =
      for {c, l} <- structs_by_client, l = Enum.reject(l, &(&1.kind == :skip)), l != [] do
        {c, l |> Enum.map(&elem(&1.id, 1)) |> Enum.min(),
         l |> Enum.map(&(elem(&1.id, 1) + &1.len)) |> Enum.max()}
      end

    %{
      from: Map.new(ranges, fn {c, f, _} -> {c, f} end),
      to: Map.new(ranges, fn {c, _, t} -> {c, t} end)
    }
  end

  @doc "The parts of decoded structs that `sv` does not have yet."
  def structs_after(structs_by_client, sv) do
    Map.new(structs_by_client, fn {c, l} ->
      from = Map.get(sv, c, 0)
      {c, l |> Enum.reject(&(&1.kind == :skip)) |> Enum.flat_map(&struct_after(&1, from))}
    end)
  end

  defp struct_after(%{id: {c, k}, len: len} = st, from) do
    cond do
      k + len <= from -> []
      k >= from -> [st]
      true -> [slice_decoded(st, from - k, c, k)]
    end
  end
end
