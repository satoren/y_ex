defmodule Fuzz.Native do
  # The NIFs give what the Elixir code gives, for an update from anyone: the loader for empty
  # documents and the decoders. The first byte holds the options. What the NIFs leave to
  # Elixir is right by definition.
  use Kabeam.Target, instrument: Fuzz.Support.modules()

  import Bitwise
  import Fuzz.Support
  import Yex.Pure.Item
  alias Yex.Pure.{ClockIndex, Content, Decode, Native, Store, Txn, Update, UpdateV2}

  @impl true
  def fuzz(<<flags, update::binary>>) do
    version = if (flags &&& 1) == 0, do: :v1, else: :v2
    offset_kind = if (flags &&& 4) == 0, do: :bytes, else: :utf16
    empty = struct(Store, client_id: 9, offset_kind: offset_kind, skip_gc: (flags &&& 8) != 0)

    {native, elixir} =
      if version == :v1,
        do: {&Native.decode_v1/1, &Update.decode_elixir/1},
        else: {&Native.decode_v2/1, &UpdateV2.decode_elixir/1}

    expected = Decode.guard(update, fn -> {:ok, elixir.(update)} end)

    with {:ok, _} = decoded <- native.(update),
         do: same!(expected, decoded, "decoded update")

    with {:ok, loaded} <- Update.load_into_empty(empty, update, version) do
      {:ok, {structs, ds, _}} = expected
      same!(view(applied(empty, structs, ds)), view(loaded), "loaded store")
    end

    :ok
  end

  def fuzz(<<>>), do: :ok

  defp applied(s, structs, ds) do
    s = Txn.begin(s, nil, make_ref())

    %{s | txn: %{s.txn | local: false}}
    |> Update.apply(structs, ds)
    |> Txn.commit()
  end

  defp view(s) do
    index = Map.new(s.index, fn {client, index} -> {client, ClockIndex.to_list(index)} end)

    items = Map.new(s.items, fn {id, it} -> {id, plain(it)} end)

    s
    |> Map.take([:sv, :branches, :pending, :pending_ds])
    |> Map.merge(%{
      items: items,
      index: index,
      ds: Store.ds_from_store(s)
    })
  end

  # What says the same in two ways: values can be in one list or in chunks, and nothing reads
  # the length of what is collected.
  defp plain(itm(content: {:gc}) = it), do: itm(it, ulen: nil)

  defp plain(itm(content: {kind, _, _} = c) = it) when kind in [:any_chunks, :json_chunks],
    do: itm(it, content: {if(kind == :any_chunks, do: :any, else: :json), Content.values(c)})

  defp plain(it), do: it
end
