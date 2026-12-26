defmodule Yex.Pure.Update do
  @moduledoc false
  # Yjs update format v1: decoding, encoding and integration.
  import Bitwise
  import Yex.Pure.Item
  alias Yex.Pure.{Lib0, Content, Store}
  @compile {:inline, read_id: 1, gc_item?: 1, dep_missing?: 3, read_parent: 2}
  @compile {:inline, left_of: 2, right_of: 2, put_own_id: 4, info: 4, flag: 2}

  # ------------------------------------------------------------------ decoding

  @doc "Like decode/1 but the update must span all of `bin`."
  def decode_exact(bin) do
    {structs, ds, rest} = decode(bin)
    if rest != <<>>, do: throw("malformed update: trailing bytes")
    {structs, ds, rest}
  end

  @doc "Decodes an update into {structs_by_client, delete_set}. Throws on malformed input."
  def decode(bin) do
    {n, rest} = Lib0.read_var_uint(bin)

    {clients, rest} =
      Enum.reduce(1..n//1, {%{}, rest}, fn _, {acc, r} ->
        {num, r} = Lib0.read_var_uint(r)
        {client, r} = Lib0.read_var_uint(r)
        {clock, r} = Lib0.read_var_uint(r)
        {structs, r, _} = read_structs(r, num, client, clock, [])
        {Map.update(acc, client, structs, &(&1 ++ structs)), r}
      end)

    {ds, rest} = decode_ds(rest)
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
        {name, r} = Lib0.read_var_string(r)
        {{:root, name}, r}

      {_, r} ->
        {id, r} = read_id(r)
        {{:id, id}, r}
    end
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
        {parent_sub, r} = if (info &&& 0xE0) == 0x20, do: Lib0.read_var_string(r), else: {nil, r}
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
        case decode_ds(r) do
          {ds, _rest} when ds == %{} -> {:ok, s}
          {ds, _rest} -> {:ok, general_apply(s, %{}, ds)}
        end

      :fallback ->
        :fallback
    end
  end

  def apply_direct(_s, _bin), do: :fallback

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
    entries =
      ds
      |> Enum.map(fn {c, r} -> {c, Store.merge_ranges(r)} end)
      |> Enum.reject(fn {_, r} -> r == [] end)
      # ascending clients, like yrs (a BTreeMap); Yjs writes them descending
      |> Enum.sort_by(fn {c, _} -> c end)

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
    put_store_ds(encode_structs(s, remote_sv), s)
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

  defp encode_specs(s, specs) do
    Enum.reduce(specs, put_uint(<<>>, length(specs)), fn {c, clock}, acc ->
      case walk_client(s, c, clock) do
        {n, bin} ->
          <<acc |> put_uint(n) |> put_uint(c) |> put_uint(clock)::binary, bin::binary>>

        :hole ->
          entries = Store.client_entries_from(s, c, clock)
          acc = acc |> put_uint(length(entries)) |> put_uint(c) |> put_uint(clock)
          put_entries(entries, acc)
      end
    end)
  end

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
  defp walk_client(%{items: items} = s, c, clock) do
    stop = Map.get(s.sv, c, 0)

    case Store.find_start(s, {c, clock}) do
      {_, k} = id when clock < stop ->
        itm(len: len) = it = :erlang.map_get(id, items)
        first = put_item(<<>>, it, clock - k)
        walk_items(items, c, put_uint(<<>>, c), k + len, stop, first, 1)

      _ ->
        :hole
    end
  end

  defp walk_items(_items, _c, _cb, k, stop, acc, n) when k >= stop, do: {n, acc}

  defp walk_items(items, c, cb, k, stop, acc, n) do
    case items do
      %{{^c, ^k} => itm(len: len) = it} ->
        walk_items(items, c, cb, k + len, stop, put_own_item(acc, it, c, cb), n + 1)

      _ ->
        :hole
    end
  end

  defp put_own_id(acc, nil, _c, _cb), do: acc
  defp put_own_id(acc, {c, k}, c, cb), do: put_uint(<<acc::binary, cb::binary>>, k)
  defp put_own_id(acc, {oc, k}, _c, _cb), do: acc |> put_uint(oc) |> put_uint(k)

  # put_item/3 for a whole item, with the bytes of its own client id at hand: typing makes
  # mostly strings whose origins are of the same client
  defp put_own_item(
         acc,
         itm(origin: o, right_origin: ro, parent_sub: ps, content: {:string, str}),
         c,
         cb
       )
       when o != nil or ro != nil do
    acc = <<acc::binary, info(4, o, ro, ps)>> |> put_own_id(o, c, cb) |> put_own_id(ro, c, cb)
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

  def write_item(_s, itm(id: {c, k}, len: len) = it, offset) do
    {origin, content} =
      if offset > 0,
        do: {{c, k + offset - 1}, elem(split_content(it, offset), 1)},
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
    changed =
      for {c, _} <- touched, k = public_clock(s, c), newer?(before_state, c, k), do: c

    specs =
      changed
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

  def write_decoded(%{kind: :item} = st),
    do: write_fields(st.origin, st.right_origin, st.parent, st.parent_sub, st.content, st.len)

  # ------------------------------------------------------------------ applying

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
    id = {c, k + offset}
    len = len - offset
    it = itm(id: id, len: len, content: {:gc}, deleted: true)
    # like yrs, the range counts as deleted by this transaction (its update carries it)
    s |> Store.add_struct(it) |> Store.add_to_ds(c, k + offset, len)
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

    # the struct is new here (it starts past the state or in a hole) and its neighbours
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

      Enum.reduce(ranges, {s, un}, &delete_range(&2, client, &1, state))
    end)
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
    for {c, l} <- structs_by_client,
        clock = l |> Enum.reject(&(&1.kind == :skip)) |> Enum.sort_by(& &1.id) |> tiled(nil),
        into: %{},
        do: {c, clock}
  end

  # a state vector of an update only counts structs contiguous from clock 0
  defp tiled([%{id: {_, 0}, len: len} | rest], nil), do: tiled(rest, len)

  defp tiled([%{id: {_, k}, len: len} | rest], clock) when clock != nil and k <= clock,
    do: tiled(rest, max(clock, k + len))

  defp tiled(_structs, clock), do: clock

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
