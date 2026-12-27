defmodule Yex.LocalDoc.WeakLink do
  @moduledoc """
  A weak link of a `Yex.LocalDoc`: shows a range of a text or array, or a map entry, that
  lives elsewhere. Made by inserting what `quote_range/4` of a text or array, or
  `Yex.LocalDoc.Map.link/3`, returns.
  """

  alias Yex.LocalDoc
  alias Yex.Pure.Ops

  @enforce_keys [:id]
  defstruct [:id]

  @typedoc "Names the type; holds no data."
  @type t :: %__MODULE__{id: Yex.SharedType.branch_id()}

  @doc "The text it quotes."
  @spec to_string(LocalDoc.t(), t()) :: String.t()
  def to_string(%LocalDoc{} = doc, %__MODULE__{} = link), do: Ops.weak_to_string(doc, link)

  @doc "The values it quotes."
  @spec to_list(LocalDoc.t(), t()) :: [LocalDoc.value()]
  def to_list(%LocalDoc{} = doc, %__MODULE__{} = link), do: Ops.weak_unquote(doc, link)

  @doc "The current value of the map entry it points to."
  @spec deref(LocalDoc.t(), t()) :: LocalDoc.value()
  def deref(%LocalDoc{} = doc, %__MODULE__{} = link), do: Ops.weak_deref(doc, link)

  @doc "A prelim to insert the same link elsewhere."
  @spec as_prelim(LocalDoc.t(), t()) :: Yex.WeakPrelim.t()
  def as_prelim(%LocalDoc{} = doc, %__MODULE__{} = link), do: Ops.weak_as_prelim(doc, link)
end
