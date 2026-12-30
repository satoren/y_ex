defmodule Yex.LocalSync do
  @moduledoc """
  ### ⚠️ Experimental

  Like `Yex.LocalDoc`, this module may still change in incompatible ways.

  Reads and writes the messages of y-protocols, which Yjs providers exchange.
  `Yex.LocalDocServer` handles them by itself; this is for a client or a server of your own.

  A client that joins sends what it has (`:sync_step1`), and is answered with what it lacks
  (`:sync_step2`):

      iex> alias Yex.{LocalDoc, LocalSync}
      iex> text = LocalDoc.text("text")
      iex> server = LocalDoc.Text.insert(LocalDoc.new(), text, 0, "Hello")
      iex> client = LocalDoc.new()
      iex> question = LocalSync.encode!({:sync, {:sync_step1, LocalDoc.encode_state_vector(client)}})
      iex> {:ok, {:sync, {:sync_step1, state_vector}}} = LocalSync.decode(question)
      iex> update = LocalDoc.encode_state_as_update!(server, state_vector)
      iex> answer = LocalSync.encode!({:sync, {:sync_step2, update}})
      iex> {:ok, {:sync, {:sync_step2, update}}} = LocalSync.decode(answer)
      iex> {:ok, client} = LocalDoc.apply_update(client, update)
      iex> LocalDoc.Text.to_string(client, text)
      "Hello"

  Later changes go as `{:sync, {:sync_update, update}}`, and `{:awareness, update}` holds
  what `Yex.LocalAwareness.encode_update/2` returns.
  """

  alias Yex.Pure.Protocol

  @type message ::
          {:sync, {:sync_step1 | :sync_step2 | :sync_update, binary()}}
          | {:awareness, binary()}
          | {:auth, denied :: String.t() | nil}
          | :query_awareness
          | {:custom, tag :: non_neg_integer(), binary()}

  @doc """
  Encodes a message. `:v2` frames it in the v2 format of yrs, which the common Yjs
  providers do not use.
  """
  @spec encode(message(), Yex.LocalDoc.version()) :: {:ok, binary()} | {:error, term()}
  def encode(message, version \\ :v1) when version in [:v1, :v2],
    do: Protocol.encode(message, version)

  @doc "Like `encode/2`, returning the bytes or raising `ArgumentError`."
  @spec encode!(message(), Yex.LocalDoc.version()) :: binary()
  def encode!(message, version \\ :v1) do
    case encode(message, version) do
      {:ok, bytes} -> bytes
      {:error, _} -> raise ArgumentError, "not a message: #{inspect(message)}"
    end
  end

  @doc """
  Decodes a message.

      iex> Yex.LocalSync.decode(<<0, 0, 1, 0>>)
      {:ok, {:sync, {:sync_step1, <<0>>}}}
      iex> Yex.LocalSync.decode(<<0, 7, 1, 0>>)
      {:error, "Unexpected tag value: 7"}
  """
  @spec decode(binary(), Yex.LocalDoc.version()) :: {:ok, message()} | {:error, term()}
  def decode(bytes, version \\ :v1) when version in [:v1, :v2],
    do: Protocol.decode(bytes, version)
end
