defmodule Yex.Pure.Protocol do
  @moduledoc false
  # The y-protocols messages. Yex.LocalSync has the public functions; Yex.LocalDocServer
  # reads and writes the few it handles without the terms in between.
  alias Yex.Pure.{Decode, Lib0, UpdateV2}

  def sync_step1(state_vector), do: message(<<0, 0>>, state_vector)
  def sync_step2(update), do: message(<<0, 1>>, update)
  def sync_update(update), do: message(<<0, 2>>, update)
  def awareness(update), do: message(<<1>>, update)

  defp message(head, bytes), do: IO.iodata_to_binary([head | Lib0.var_buf(bytes)])

  @doc "The bytes after a message's type: `{:ok, bytes}` or `{:error, reason}`."
  def payload(bytes),
    do: Decode.guard(bytes, fn -> {:ok, elem(Lib0.read_var_buf(bytes), 0)} end)

  # ------------------------------------------------------------------ messages as terms

  # (v2 keeps strings in a column of their own)
  def encode({:auth, reason}, :v2) when is_binary(reason),
    do: {:ok, UpdateV2.frame([2, 0], [reason])}

  def encode(message, version) do
    with {:ok, bytes} <- write(message),
         do: {:ok, if(version == :v2, do: UpdateV2.frame(bytes), else: bytes)}
  end

  defp write({:sync, {:sync_step1, bytes}}) when is_binary(bytes), do: {:ok, sync_step1(bytes)}
  defp write({:sync, {:sync_step2, bytes}}) when is_binary(bytes), do: {:ok, sync_step2(bytes)}

  defp write({:sync, {:sync_update, bytes}}) when is_binary(bytes), do: {:ok, sync_update(bytes)}
  defp write({:awareness, bytes}) when is_binary(bytes), do: {:ok, awareness(bytes)}
  defp write({:auth, nil}), do: {:ok, <<2, 1>>}

  defp write({:auth, reason}) when is_binary(reason),
    do: {:ok, IO.iodata_to_binary([2, 0, Lib0.var_string(reason)])}

  defp write(:query_awareness), do: {:ok, <<3>>}

  defp write({:custom, tag, bytes}) when is_integer(tag) and tag >= 0 and is_binary(bytes),
    do: {:ok, message(Lib0.var_uint(tag), bytes)}

  defp write(_message), do: {:error, "Unexpected structure"}

  def decode(bytes, :v1), do: Decode.guard(bytes, fn -> {:ok, read(bytes, nil)} end)

  def decode(bytes, :v2) do
    Decode.guard(bytes, fn ->
      {rest, strings} = UpdateV2.unframe(bytes)
      {:ok, read(rest, strings)}
    end)
  end

  defp read(bytes, strings) do
    case Lib0.read_var_uint(bytes) do
      {0, rest} -> {:sync, read_sync(rest)}
      {1, rest} -> {:awareness, buffer(rest)}
      {2, rest} -> {:auth, read_auth(rest, strings)}
      {3, _rest} -> :query_awareness
      {tag, rest} -> {:custom, tag, buffer(rest)}
    end
  end

  defp read_sync(bytes) do
    case Lib0.read_var_uint(bytes) do
      {0, rest} -> {:sync_step1, buffer(rest)}
      {1, rest} -> {:sync_step2, buffer(rest)}
      {2, rest} -> {:sync_update, buffer(rest)}
      {tag, _rest} -> throw({:plain, "Unexpected tag value: #{tag}"})
    end
  end

  # nil: permitted, otherwise why not
  defp read_auth(bytes, strings) do
    case Lib0.read_var_uint(bytes) do
      {0, rest} when strings == nil -> elem(Lib0.read_text(rest), 0)
      {0, _rest} -> elem(UpdateV2.next_string(strings), 0)
      _ -> nil
    end
  end

  defp buffer(bytes), do: elem(Lib0.read_var_buf(bytes), 0)
end
