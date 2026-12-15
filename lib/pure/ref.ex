defmodule Yex.Pure.Ref do
  @moduledoc false
  # Shared type references are binaries (as with the NIF), encoding the branch id:
  # {:root, name} or {:item, {client, clock}}.
  def encode({:root, name}), do: <<0, name::binary>>
  def encode({:item, {c, k}}), do: <<1, c::64, k::32>>

  def decode(<<0, name::binary>>), do: {:root, name}
  def decode(<<1, c::64, k::32>>), do: {:item, {c, k}}
  def decode(_), do: raise(ArgumentError, "invalid shared type reference")
end
