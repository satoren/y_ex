defmodule Yex.Pure.Snapshot do
  @moduledoc false
  # Snapshots ({state vector, delete set}) in the yjs byte formats, and the store
  # operations that read a document through one.

  alias Yex.Pure.{Lib0, Store, Update, UpdateV2}

  def take(%Store{} = s), do: {s.sv, Store.ds_from_store(s)}

  @doc "Canonical bytes (clients descending, ranges merged)."
  def encode({sv, ds}, version) do
    ds_entries =
      ds
      |> Enum.map(fn {c, r} -> {c, Store.merge_ranges(r)} end)
      |> Enum.reject(fn {_, r} -> r == [] end)
      |> Enum.sort_by(fn {c, _} -> -c end)

    sv_entries = sv |> Enum.filter(fn {_, k} -> k > 0 end) |> Enum.sort_by(fn {c, _} -> -c end)

    IO.iodata_to_binary([
      Lib0.var_uint(length(ds_entries)),
      Enum.map(ds_entries, fn {c, ranges} ->
        [Lib0.var_uint(c), Lib0.var_uint(length(ranges)), write_ranges(ranges, version)]
      end),
      Lib0.var_uint(length(sv_entries)),
      Enum.map(sv_entries, fn {c, k} -> [Lib0.var_uint(c), Lib0.var_uint(k)] end)
    ])
  end

  defp write_ranges(ranges, :v1),
    do: Enum.map(ranges, fn {k, l} -> [Lib0.var_uint(k), Lib0.var_uint(l)] end)

  # (each start relative to the end of the range before)
  defp write_ranges(ranges, :v2) do
    ranges
    |> Enum.map_reduce(0, fn {k, l}, at ->
      {[Lib0.var_uint(k - at), Lib0.var_uint(l - 1)], k + l}
    end)
    |> elem(0)
  end

  @doc "Decodes snapshot bytes. Throws on malformed input."
  def decode(bin, version) do
    {n, rest} = Lib0.read_var_uint(bin)

    {ds, rest} =
      Enum.reduce(1..n//1, {%{}, rest}, fn _, {ds, r} ->
        {client, r} = Lib0.read_client(r)
        {m, r} = Lib0.read_var_uint(r)

        {ranges, r} = read_ranges(r, m, version, 0, [])

        ds =
          if ranges == [],
            do: ds,
            else: Map.update(ds, client, ranges, &(&1 ++ ranges))

        {ds, r}
      end)

    {m, rest} = Lib0.read_var_uint(rest)

    {sv, _rest} =
      Enum.reduce(1..m//1, {%{}, rest}, fn _, {sv, r} ->
        {client, r} = Lib0.read_client(r)
        {clock, r} = Lib0.read_var_uint(r)
        sv = if clock > 0, do: Map.update(sv, client, clock, &max(&1, clock)), else: sv
        {sv, r}
      end)

    {sv, Store.normalize_ds(ds)}
  end

  defp read_ranges(r, 0, _version, _at, acc), do: {acc, r}

  defp read_ranges(r, m, version, at, acc) do
    {a, r} = Lib0.read_var_uint(r)
    {b, r} = Lib0.read_var_uint(r)
    {start, len} = if version == :v2, do: {at + a, b + 1}, else: {a, b}
    acc = if len > 0, do: [{start, len} | acc], else: acc
    # (clock_end throws past the last clock)
    read_ranges(r, m - 1, version, Lib0.clock_end(start, len), acc)
  end

  @doc "Decodes the bytes held in a `Yex.LocalDoc.Snapshot`; ArgumentError when invalid."
  def from_ref(bin) when is_binary(bin) do
    decode(bin, :v1)
  catch
    _, _ -> raise ArgumentError, "argument error"
  end

  def from_ref(_), do: raise(ArgumentError, "argument error")

  @doc "A snapshot to ask `visible?/2` about many ids."
  def lookup(nil), do: nil
  def lookup({sv, ds}), do: {sv, Store.ds_lookup(ds)}

  def visible?({sv, deleted}, {c, k} = id),
    do: Map.get(sv, c, 0) > k and not Store.ds_covers?(deleted, id)

  @doc "Splits the blocks of a (scratch) store at the snapshot's clocks and delete ranges."
  def split_by(s, nil), do: s

  def split_by(s, {sv, ds}) do
    s =
      Enum.reduce(sv, s, fn {c, k}, s ->
        case Store.find_start(s, {c, k}) do
          {_, sk} when sk < k -> elem(Store.clean_start(s, {c, k}), 0)
          _ -> s
        end
      end)

    for {c, ranges} <- ds, {k, l} <- ranges, reduce: s do
      s -> Store.iterate_range(s, c, k, l, fn s, _ -> s end)
    end
  end

  @doc "yjs encodeStateFromSnapshot. Returns the update bytes."
  def encode_state(%Store{} = s, {sv, ds}, version) do
    clients = structs_at(s, sv)

    case version do
      :v1 -> encode_v1(clients, ds)
      :v2 -> UpdateV2.encode_decoded_elixir(clients, ds)
    end
  end

  # `{client, items}`, the highest client first, cut at the clocks of `sv`
  defp structs_at(s, sv) do
    s = %{s | txn: nil}

    clients =
      sv
      |> Enum.filter(fn {c, k} -> k > 0 and is_map_key(s.sv, c) end)
      |> Enum.sort_by(fn {c, _} -> -c end)

    s =
      Enum.reduce(clients, s, fn {c, k}, s ->
        case Store.find_start(s, {c, k}) do
          {_, sk} when sk < k -> elem(Store.clean_start(s, {c, k}), 0)
          _ -> s
        end
      end)

    Enum.map(clients, fn {c, k} ->
      ids = Store.client_structs(s, c) |> Enum.take_while(fn {_, ck} -> ck < k end)
      {c, Enum.map(ids, &Store.item(s, &1))}
    end)
  end

  # (a client's structs start at clock 0)
  defp encode_v1(clients, ds) do
    structs =
      Enum.map(clients, fn {c, items} ->
        [
          Lib0.var_uint(length(items)),
          Lib0.var_uint(c),
          Lib0.var_uint(0),
          Enum.map(items, &Update.write_item(nil, &1, 0))
        ]
      end)

    IO.iodata_to_binary([Lib0.var_uint(length(clients)), structs, Update.encode_ds(ds)])
  end
end
