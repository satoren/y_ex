defmodule Yex.WeakLink do
  @moduledoc """
  ### ⚠️ Experimental

  A weak link to a value in a shared map.

  **Type Safety Note:** WeakLink does not store runtime type information.
  Callers must use the correct method based on the original source type:
  - `to_string/1` for Text/XMLText quotes
  - `to_list/1` for Array quotes
  - `deref/1` for Map links

  Calling the wrong method gives an empty or meaningless result.

  `Yex.SharedType.observe/2` tells of changes to what the link refers to, with a
  `Yex.WeakLinkEvent`.
  """

  alias Yex.Doc
  require Yex.Doc
  import Yex.Doc, only: [cur_txn: 1]

  defstruct [
    :doc,
    :reference
  ]

  @doc """
  Converts the (Text/XMLText) weak link to its string representation.
  """
  @type t :: %__MODULE__{
          doc: Yex.Doc.t(),
          reference: term()
        }

  @spec to_string(Yex.WeakLink.t()) :: String.t()
  def to_string(%Yex.WeakLink{doc: doc} = weak) do
    Doc.run_in_worker_process doc do
      Yex.Nif.weak_string(weak, cur_txn(weak))
    end
  end

  @doc """
  Converts the (Array) weak link to a list of its elements.
  """
  @spec to_list(t()) :: list()
  def to_list(%Yex.WeakLink{doc: doc} = weak) do
    Doc.run_in_worker_process doc do
      Yex.Nif.weak_unquote(weak, cur_txn(weak))
    end
  end

  @doc """
  Dereferences the (Map) weak link to obtain the actual value it points to.
  """
  @spec deref(t()) :: any()
  def deref(%Yex.WeakLink{doc: doc} = weak) do
    Doc.run_in_worker_process doc do
      Yex.Nif.weak_deref(weak, cur_txn(weak))
    end
  end

  @doc """
  Converts the weak link to its preliminary representation.
  """
  @spec as_prelim(t()) :: Yex.WeakPrelim.t()
  def as_prelim(%Yex.WeakLink{doc: doc} = weak) do
    Doc.run_in_worker_process(doc,
      do: Yex.Nif.weak_as_prelim(weak, cur_txn(weak))
    )
  end

  defimpl Yex.Output do
    def as_prelim(weak_link) do
      Yex.WeakLink.as_prelim(weak_link)
    end
  end
end

defmodule Yex.WeakPrelim do
  @moduledoc """
  ### ⚠️ Experimental

  A preliminary weak link to a value.

  It refers to the document it was made in, by the ids in `reference`, which is opaque.
  """

  defstruct [
    :reference
  ]

  @type t :: %__MODULE__{
          reference: term()
        }
end
