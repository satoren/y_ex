defmodule Yex.Pure.Protocol do
  @moduledoc false
  # The y-protocols messages (v1) that Yex.LocalDocServer reads and writes.
  alias Yex.Pure.{Decode, Lib0}

  def sync_step1(state_vector), do: message(<<0, 0>>, state_vector)
  def sync_step2(update), do: message(<<0, 1>>, update)
  def awareness(update), do: message(<<1>>, update)

  defp message(head, bytes), do: IO.iodata_to_binary([head | Lib0.var_buf(bytes)])

  @doc "The bytes after a message's type: `{:ok, bytes}` or `{:error, reason}`."
  def payload(bytes),
    do: Decode.guard(bytes, fn -> {:ok, elem(Lib0.read_var_buf(bytes), 0)} end)
end
