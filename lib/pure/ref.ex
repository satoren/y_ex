defmodule Yex.Pure.Ref do
  @moduledoc false
  # The store's branch ids, {:root, name} and {:item, {client, clock}}, and the public ones.

  @doc "The id a `t:Yex.SharedType.branch_id/0` stands for; raises when it is malformed."
  def from_branch_id!({:root, name}) when is_binary(name) do
    if String.valid?(name),
      do: {:root, name},
      else: raise(ArgumentError, "invalid root name")
  end

  def from_branch_id!({:nested, c, k})
      when is_integer(c) and c >= 0 and c <= 9_007_199_254_740_991 and is_integer(k) and
             k >= 0 and k < 4_294_967_296,
      do: {:item, {c, k}}

  def from_branch_id!(_), do: raise(ArgumentError, "malformed branch id")

  def to_branch_id({:root, name}), do: {:root, name}
  def to_branch_id({:item, {c, k}}), do: {:nested, c, k}
end
