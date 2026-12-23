defmodule Yex.LocalDoc.Subdoc do
  @moduledoc "A sub document as a `Yex.LocalDoc` sees it: only its guid."

  @enforce_keys [:guid]
  defstruct [:guid]

  @type t :: %__MODULE__{guid: String.t()}
end
