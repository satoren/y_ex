defmodule Yex.Pure.RowIndex do
  @moduledoc false
  # Finds where a new struct goes in a row: a list, or all the entries of one map key.
  #
  # Yjs walks from the struct's origin to the right, past what others put there before
  # (Store.walk/3). An update can make every one of its structs walk past all the others,
  # which is quadratic. This index gives the same place in O(log² n). Store builds one for
  # a row in which an update walked a lot, and keeps it for the time of that update.
  #
  # The walk, for a struct of client `c` with the origin `o` and the right origin `r`, seen
  # as a whole: it reads up to its end, which is the first of
  #
  #   * the struct `r`,
  #   * a struct whose origin is before `o`,
  #   * a sibling (a struct with the same origin) with the same right origin whose client is
  #     not below `c`.
  #
  # The struct goes behind the last sibling before the end with a client below `c`, or
  # directly behind `o` when there is none. From that sibling on, the walk goes past each
  # struct whose origin it has gone past, and past nothing else. So it comes to rest before
  # the first sibling that is "open": no struct from there to the end, other than siblings,
  # has an origin before it. (In rows that users make, that is the next sibling. Made up
  # right origins can put a sibling in the middle of what belongs to another.)
  #
  # A position is a number, kept as a binary: the whole part in 96 bits, then as many digits
  # of the fraction as it takes, without zeros at the end. The order of such binaries is that
  # of the numbers, and there is always room between two of them. Every unit of a struct has
  # one, so that a struct can be split without giving out new ones, and an origin (which is
  # a unit) is compared with a struct as the binaries are. `positions` has {that of the first
  # unit, e} for each struct, where 2^-e is the distance between its units. When something
  # goes in between two neighbours over and over, positions get longer: at @longest bytes
  # all are given out anew.
  #
  # The trees are weight balanced (as in Adams, "Efficient sets"), ordered by position:
  # {size, left, {position, value, id}, right, measure}, or nil. In the tree of the row
  # (kind :row) the value is the position of the origin, in those of siblings (:clients) it
  # is the client. Nothing is ever taken out.

  import Yex.Pure.Item
  alias Yex.Pure.Store

  # where a struct without an origin has it, and one whose origin is not in the row
  # (numbers are below all binaries)
  @no_origin -1
  @foreign -2

  @whole 96
  @start <<>>
  @infinity <<-1::104>>
  @longest 2048

  # (`added` has the number of every struct that came in later, see side/3)
  defstruct positions: %{}, tree: nil, siblings: %{}, twins: %{}, added: %{}

  @doc "The index of the row that begins with `first`, or nil when it has more than `most` structs."
  def build(s, first, most) do
    case row(s.items, first, most, []) do
      nil -> nil
      row -> build_from(s, row)
    end
  end

  defp row(_items, nil, _most, acc), do: Enum.reverse(acc)
  defp row(_items, _id, 0, _acc), do: nil

  defp row(items, id, most, acc) do
    %{^id => itm(right: next) = it} = items
    row(items, next, most - 1, [it | acc])
  end

  defp build_from(s, row) do
    {positions, _} =
      Enum.reduce(row, {%{}, 1}, fn itm(id: id, len: len), {positions, at} ->
        {Map.put(positions, id, {to_position(at, @whole), 0}), at + len}
      end)

    index = %__MODULE__{positions: positions}

    %{
      index
      | tree: tree(:row, Enum.map(row, &element(index, s, &1))),
        siblings: trees(index, row, &itm(&1, :origin)),
        twins: trees(index, row, &{itm(&1, :origin), itm(&1, :right_origin)})
    }
  end

  # a tree of clients for each group of structs
  defp trees(index, row, group) do
    row
    |> Enum.group_by(group, &sibling(index, &1))
    |> Map.new(fn {key, elements} -> {key, tree(:clients, elements)} end)
  end

  defp tree(kind, elements), do: elem(from_sorted(kind, elements, length(elements)), 0)

  defp from_sorted(_kind, rest, 0), do: {nil, rest}

  defp from_sorted(kind, elements, n) do
    half = div(n, 2)
    {l, [e | rest]} = from_sorted(kind, elements, half)
    {r, rest} = from_sorted(kind, rest, n - half - 1)
    {join(kind, l, e, r), rest}
  end

  # ------------------------------------------------------------------ the place

  @doc "The id of the left neighbour of the new struct `it`, whose origin ends `it`'s `left`."
  def left_of(index, s, itm(id: {c, _}, left: left, origin: origin, right_origin: right) = it) do
    from = origin_position(index, s, origin)

    stop =
      first_below(index.tree, from, from)
      |> min(right_position(index, itm(it, :right), from))
      |> min(first_from(index.twins[{origin, right}], c, from))

    case last_below(index.siblings[origin], c, stop) do
      sibling when sibling > from -> rest(index.tree, s, sibling, stop, from)
      _ -> left
    end
  end

  defp right_position(%{positions: positions}, right, from) do
    case positions do
      %{^right => {at, _}} when at > from -> at
      _ -> @infinity
    end
  end

  defp rest(tree, s, sibling, stop, origin) do
    case between(tree, sibling, stop, origin, {@infinity, nil}) do
      {_, nil} -> last_before(tree, stop)
      {_, open} -> itm(Store.item(s, open), :left)
    end
  end

  # ------------------------------------------------------------------ changes

  @doc "Adds the struct `it`, which is in its place in `s`."
  def add(index, s, itm(id: id, len: len, left: left, right: right) = it) do
    low = if left, do: end_position(index, s, left), else: @start
    high = if right, do: elem(Map.fetch!(index.positions, right), 0)

    case room(index, low, high, len, left, right) do
      nil ->
        build(s, first(s.items, it), map_size(index.positions) + 1)

      position ->
        added = Map.put(index.added, id, map_size(index.added) + 1)

        %{index | positions: Map.put(index.positions, id, position), added: added}
        |> insert(s, it)
    end
  end

  @doc "Adds `right`, which was split off a struct of the row."
  def split(index, s, left_id, itm(id: {_, k} = id) = right) do
    {_, left_k} = left_id
    {_, e} = position = Map.fetch!(index.positions, left_id)
    position = {unit(position, k - left_k), e}
    insert(%{index | positions: Map.put(index.positions, id, position)}, s, right)
  end

  defp insert(index, s, it) do
    %{add_sibling(index, it) | tree: put(:row, index.tree, element(index, s, it))}
  end

  defp first(items, itm(id: id, left: nil)) when is_map_key(items, id), do: id
  defp first(items, itm(left: left)), do: first(items, Map.fetch!(items, left))

  defp element(index, s, itm(id: id, origin: origin)) do
    {at, _} = Map.fetch!(index.positions, id)
    from = origin_position(index, s, origin)
    {at, if(from < at, do: from, else: @foreign), id}
  end

  defp sibling(index, itm(id: {c, _} = id)),
    do: {elem(Map.fetch!(index.positions, id), 0), c, id}

  defp add_sibling(index, itm(origin: origin, right_origin: right) = it) do
    add = &put(:clients, &1, sibling(index, it))

    %{
      index
      | siblings: Map.put(index.siblings, origin, add.(index.siblings[origin])),
        twins: Map.put(index.twins, {origin, right}, add.(index.twins[{origin, right}]))
    }
  end

  # ------------------------------------------------------------------ positions

  defp origin_position(_index, _s, nil), do: @no_origin

  defp origin_position(index, s, {_, k} = unit) do
    with {_, start} = id <- Store.find_start(s, unit),
         %{^id => position} <- index.positions do
      unit(position, k - start)
    else
      _ -> @foreign
    end
  end

  defp end_position(index, s, id),
    do: unit(Map.fetch!(index.positions, id), itm(Store.item(s, id), :len) - 1)

  # the position of the unit `k` of a struct
  defp unit({at, _}, 0), do: at

  defp unit({at, e}, k) do
    bits = max(bit_size(at), @whole + bytes(e))
    to_position(to_number(at, bits) + Bitwise.bsl(k, bits - @whole - e), bits)
  end

  # positions as integers with `bits` digits, whole part and fraction
  defp to_number(at, bits),
    do: Bitwise.bsl(:binary.decode_unsigned(at), bits - bit_size(at))

  defp to_position(number, bits), do: trim(<<number::size(bits)>>, div(bits, 8))

  defp trim(at, size) do
    if :binary.at(at, size - 1) == 0,
      do: trim(at, size - 1),
      else: binary_part(at, 0, size)
  end

  # `bits` in whole bytes
  defp bytes(bits), do: div(bits + 7, 8) * 8

  # Where a struct of `len` units goes between two positions; nil when that takes too long
  # a position.
  defp room(_index, low, nil, _len, _left, _right) do
    <<whole::size(@whole), _::bits>> = <<low::binary, 0::size(@whole)>>
    {to_position(whole + 1, @whole), 0}
  end

  defp room(index, low, high, len, left, right) do
    if max(byte_size(low), byte_size(high)) < @longest,
      do: room_in(low, high, len, side(index.added, left, right))
  end

  # Structs often come one next to the other, at one or more places. The one of the two
  # neighbours that came later tells the direction: the new struct goes close to it, which
  # leaves the room to the next one.
  defp side(added, left, right) do
    case {Map.get(added, left, 0), Map.get(added, right, 0)} do
      {same, same} -> :middle
      {l, r} -> if l > r, do: :low, else: :high
    end
  end

  defp room_in(low, high, len, side) do
    bits = max(bit_size(low), bit_size(high))
    room = to_number(high, bits) - to_number(low, bits)

    # digits for a distance between the units of at most 1/16 of the room for all of them
    more = max(bytes(length_of(16 * len) + 1 - length_of(room)), 0)
    bits = bits + more
    room = Bitwise.bsl(room, more)
    low = to_number(low, bits)
    step = length_of(div(room, 16 * len)) - 1

    # the number of steps up to the first unit
    at =
      case side do
        :low -> Bitwise.bsr(low + div(room, 4), step) + 1
        :middle -> Bitwise.bsr(low + div(room, 2), step) + 1
        :high -> Bitwise.bsr(low + room - div(room, 4), step) - len + 1
      end

    {at |> Bitwise.bsl(step) |> to_position(bits), bits - @whole - step}
  end

  # the number of binary digits
  defp length_of(n) do
    <<first, rest::binary>> = :binary.encode_unsigned(n)
    8 * byte_size(rest) + digits(first)
  end

  defp digits(0), do: 0
  defp digits(n), do: 1 + digits(Bitwise.bsr(n, 1))

  # ------------------------------------------------------------------ siblings

  # (A right origin inside the struct of the origin puts a struct before its own origin,
  # where the walk of a sibling does not come by.)

  # the position of the first one behind `from` whose client is not below `c`
  defp first_from(nil, _c, _from), do: @infinity
  defp first_from({_, _, _, _, {_, highest}}, c, _from) when highest < c, do: @infinity
  defp first_from({_, _, {at, _, _}, r, _}, c, from) when at <= from, do: first_from(r, c, from)

  defp first_from({_, l, {at, client, _}, r, _}, c, from) do
    case first_from(l, c, from) do
      @infinity -> if client >= c, do: at, else: first_from(r, c, from)
      found -> found
    end
  end

  # the position of the last one before `stop` whose client is below `c`, -1 for none
  defp last_below(nil, _c, _stop), do: -1
  defp last_below({_, _, _, _, {lowest, _}}, c, _stop) when lowest >= c, do: -1
  defp last_below({_, l, {at, _, _}, _, _}, c, stop) when at >= stop, do: last_below(l, c, stop)

  defp last_below({_, l, {at, client, _}, r, _}, c, stop) do
    case last_below(r, c, stop) do
      -1 -> if client < c, do: at, else: last_below(l, c, stop)
      found -> found
    end
  end

  # ------------------------------------------------------------------ the row

  # the position of the first struct behind `from` whose origin is before `origin`
  defp first_below(nil, _from, _origin), do: @infinity

  defp first_below({_, _, _, _, {lowest, _, _}}, _from, origin) when lowest >= origin,
    do: @infinity

  defp first_below({_, _, {at, _, _}, r, _}, from, origin) when at <= from,
    do: first_below(r, from, origin)

  defp first_below({_, l, {at, value, _}, r, _}, from, origin) do
    case first_below(l, from, origin) do
      @infinity -> if value < origin, do: at, else: first_below(r, from, origin)
      found -> found
    end
  end

  defp last_before(nil, _stop), do: nil
  defp last_before({_, l, {at, _, _}, _, _}, stop) when at >= stop, do: last_before(l, stop)
  defp last_before({_, _, {_, _, id}, r, _}, stop), do: last_before(r, stop) || id

  # Of the structs between two positions, from the last to the first:
  # {the lowest origin that is not `origin`, the first open sibling so far}
  defp between(nil, _low, _high, _origin, acc), do: acc

  defp between({_, _, _, _, m} = node, nil, nil, origin, {ext, open}),
    do: {min(ext, lowest_but(m, origin)), first_open(node, ext, origin) || open}

  defp between({_, l, {at, _, _}, _, _}, low, high, origin, acc) when high != nil and at >= high,
    do: between(l, low, high, origin, acc)

  defp between({_, _, {at, _, _}, r, _}, low, high, origin, acc) when low != nil and at <= low,
    do: between(r, low, high, origin, acc)

  defp between({_, l, {at, value, id}, r, _}, low, high, origin, acc) do
    {ext, open} = between(r, nil, high, origin, acc)

    acc =
      cond do
        value != origin -> {min(ext, value), open}
        ext >= at -> {ext, id}
        true -> {ext, open}
      end

    between(l, low, nil, origin, acc)
  end

  # The first open sibling of a tree, when `ext` is the lowest origin behind it (up to the
  # end, without siblings). `origin` is the lowest in the tree, or there is no sibling in it.
  # The measure has the answer for the left side as the right one leaves it, which only an
  # `ext` below both can change.
  defp first_open({_, l, {at, value, id}, r, {origin, _, open_left}}, ext, origin) do
    behind = lowest_of(r, origin)

    cond do
      ext < at and ext < behind and (value == origin or ext < value) ->
        first_open(l, ext, origin)

      open_left != nil ->
        open_left

      value == origin and min(ext, behind) >= at ->
        id

      true ->
        first_open(r, ext, origin)
    end
  end

  defp first_open(_tree, _ext, _origin), do: nil

  defp lowest_of(nil, _origin), do: @infinity
  defp lowest_of({_, _, _, _, m}, origin), do: lowest_but(m, origin)

  defp lowest_but({origin, second, _}, origin), do: second
  defp lowest_but({lowest, _, _}, _origin), do: lowest

  # {the lowest origin, the second lowest, the first open sibling on the left side}, where
  # siblings are those with the lowest origin
  defp measure(:row, l, {_, value, _}, r) do
    lowest = value |> lowest(l) |> lowest(r)
    own = if value == lowest, do: @infinity, else: value
    behind = min(own, lowest_of(r, lowest))
    {lowest, min(behind, lowest_of(l, lowest)), first_open(l, behind, lowest)}
  end

  # {the lowest client, the highest}
  defp measure(:clients, l, {_, client, _}, r) do
    {low, high} = with nil <- l && elem(l, 4), do: {client, client}
    {low2, high2} = with nil <- r && elem(r, 4), do: {client, client}
    {client |> min(low) |> min(low2), client |> max(high) |> max(high2)}
  end

  defp lowest(value, nil), do: value
  defp lowest(value, {_, _, _, _, {lowest, _, _}}), do: min(value, lowest)

  # ------------------------------------------------------------------ trees

  defp put(kind, nil, e), do: join(kind, nil, e, nil)

  defp put(kind, {_, l, {at, _, _} = root, r, _}, {new, _, _} = e) do
    if new < at,
      do: balance(kind, put(kind, l, e), root, r),
      else: balance(kind, l, root, put(kind, r, e))
  end

  defp join(kind, l, e, r), do: {size(l) + size(r) + 1, l, e, r, measure(kind, l, e, r)}

  defp size(nil), do: 0
  defp size(tree), do: elem(tree, 0)

  defp balance(kind, l, e, r) do
    {a, b} = {size(l), size(r)}

    cond do
      a + b < 2 -> join(kind, l, e, r)
      b > 3 * a -> rotate_left(kind, l, e, r)
      a > 3 * b -> rotate_right(kind, l, e, r)
      true -> join(kind, l, e, r)
    end
  end

  defp rotate_left(kind, l, e, {_, rl, re, rr, _}) do
    if size(rl) < 2 * size(rr) do
      join(kind, join(kind, l, e, rl), re, rr)
    else
      {_, m1, me, m2, _} = rl
      join(kind, join(kind, l, e, m1), me, join(kind, m2, re, rr))
    end
  end

  defp rotate_right(kind, {_, ll, le, lr, _}, e, r) do
    if size(lr) < 2 * size(ll) do
      join(kind, ll, le, join(kind, lr, e, r))
    else
      {_, m1, me, m2, _} = lr
      join(kind, join(kind, ll, le, m1), me, join(kind, m2, e, r))
    end
  end
end
