defmodule Yex.LocalDoc.Update do
  @moduledoc """
  Work on encoded updates without a document. Unless said otherwise an update is in the v1
  format, and `:v2` as the last argument is for updates in the v2 format. State vectors are
  in the v1 format either way, as those of `Yex.LocalDoc.encode_state_vector/2`.

      iex> alias Yex.LocalDoc
      iex> text = LocalDoc.text("text")
      iex> one = LocalDoc.Text.insert(LocalDoc.new(), text, 0, "Hello")
      iex> two = LocalDoc.Text.insert(one, text, 5, " World")
      iex> updates = [LocalDoc.encode_state_as_update!(one), LocalDoc.diff(one, two)]
      iex> {:ok, merged} = LocalDoc.Update.merge(updates)
      iex> {:ok, doc} = LocalDoc.apply_update(LocalDoc.new(), merged)
      iex> LocalDoc.Text.to_string(doc, text)
      "Hello World"

  Functions that read an update return `{:error, {:encoding_exception, message}}` for a
  malformed one.
  """

  alias Yex.LocalDoc
  alias Yex.Pure.{Debug, Decode, Update, UpdateV2}

  @type version :: LocalDoc.version()
  @type result :: {:ok, binary()} | {:error, term()}

  @doc """
  Merges updates into one, which does what applying them all in any order does. Content
  that a later one deletes stays in it: only a document lets go of that.
  """
  @spec merge([binary()], version()) :: result()
  def merge(updates, version \\ :v1) when is_list(updates) and version in [:v1, :v2] do
    Decode.guard(updates, fn ->
      merged = updates |> Enum.map(&decode(&1, version)) |> Update.merge_decoded()
      {:ok, encode(merged, version)}
    end)
  end

  @doc """
  The part of `update` that the holder of `state_vector` lacks. All deletions of `update`
  stay in it.
  """
  @spec diff(binary(), binary(), version()) :: result()
  def diff(update, state_vector, version \\ :v1) when version in [:v1, :v2] do
    Decode.guard([update, state_vector], fn ->
      sv = decode_sv(state_vector)
      {structs, ds} = decode(update, version)
      {:ok, encode({Update.structs_after(structs, sv), ds}, version)}
    end)
  end

  @doc """
  The state vector of a document that has only `update`. A client counts up to the first
  gap in its clocks, and not at all when the update does not begin with its first struct.
  """
  @spec state_vector(binary(), version()) :: result()
  def state_vector(update, version \\ :v1) when version in [:v1, :v2] do
    Decode.guard(update, fn ->
      {structs, _ds} = decode(update, version)
      {:ok, structs |> Update.state_vector_of_decoded() |> Update.encode_sv()}
    end)
  end

  @doc """
  The clocks of each client that `update` has structs of: from the first of them to the end
  (exclusive) of the last. Deletions do not count.

      iex> alias Yex.LocalDoc
      iex> doc = LocalDoc.Text.insert(LocalDoc.new(client_id: 1), LocalDoc.text("t"), 0, "Hello")
      iex> LocalDoc.Update.meta(LocalDoc.encode_state_as_update!(doc))
      {:ok, %{from: %{1 => 0}, to: %{1 => 5}}}
  """
  @spec meta(binary(), version()) ::
          {:ok, %{from: Yex.state_vector(), to: Yex.state_vector()}} | {:error, term()}
  def meta(update, version \\ :v1) when version in [:v1, :v2] do
    Decode.guard(update, fn ->
      {structs, _ds} = decode(update, version)
      {:ok, Update.clock_ranges(structs)}
    end)
  end

  @doc """
  Shows what is in `update` as text, to look at when something goes wrong. The format is
  for people and may change.

      iex> alias Yex.LocalDoc
      iex> text = LocalDoc.text("text")
      iex> doc = LocalDoc.Text.insert(LocalDoc.new(client_id: 1), text, 0, "Hello")
      iex> doc = LocalDoc.Text.insert(doc, text, 1, "?")
      iex> doc = LocalDoc.Text.delete(doc, text, 3, 2)
      iex> {:ok, debug} = LocalDoc.Update.debug(LocalDoc.encode_state_as_update!(doc))
      iex> String.split(debug, "\\n", trim: true)
      [
        ~s(1:0 string "H" in "text"),
        ~s(1:1 string "e" after 1:0),
        ~s(1:2-3 deleted after 1:1),
        ~s(1:4 string "o" after 1:3),
        ~s(1:5 string "?" after 1:0 before 1:1),
        "delete 1:2-3"
      ]

  Each struct is on a line of its own: its id (`client:clock`, or `client:first-last` for
  several clocks), its content, and where it goes: `after` and `before` which ids, or `in`
  which root or id, for a map entry with its `key`. Ranges of deleted ids follow.
  """
  @spec debug(binary(), version()) :: {:ok, String.t()} | {:error, term()}
  def debug(update, version \\ :v1) when version in [:v1, :v2],
    do: Decode.guard(update, fn -> {:ok, update |> decode(version) |> Debug.update()} end)

  @doc "Writes a v1 update in the v2 format."
  @spec to_v2(binary()) :: result()
  def to_v2(update), do: convert(update, :v1, :v2)

  @doc "Writes a v2 update in the v1 format."
  @spec to_v1(binary()) :: result()
  def to_v1(update), do: convert(update, :v2, :v1)

  defp convert(update, from, to),
    do: Decode.guard(update, fn -> {:ok, update |> decode(from) |> encode(to)} end)

  @doc """
  Reads a state vector: the clock of each client.

      iex> Yex.LocalDoc.Update.decode_state_vector(<<1, 7, 5>>)
      {:ok, %{7 => 5}}
  """
  @spec decode_state_vector(binary()) :: {:ok, Yex.state_vector()} | {:error, term()}
  def decode_state_vector(state_vector),
    do: Decode.guard(state_vector, fn -> {:ok, decode_sv(state_vector)} end)

  defp decode_sv(state_vector) do
    case Update.decode_sv(state_vector) do
      {sv, <<>>} -> sv
      _ -> throw("malformed state vector: trailing bytes")
    end
  end

  defp decode(update, :v1) do
    {structs, ds, _rest} = Update.decode_exact(update)
    {structs, ds}
  end

  defp decode(update, :v2) do
    {structs, ds, _rest} = UpdateV2.decode(update)
    {structs, ds}
  end

  defp encode({structs, ds}, :v1), do: Update.encode_decoded(structs, ds)
  defp encode({structs, ds}, :v2), do: UpdateV2.encode_decoded(structs, ds)
end
