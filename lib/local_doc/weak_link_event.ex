defmodule Yex.LocalDoc.WeakLinkEvent do
  @moduledoc """
  What `Yex.LocalDoc.changes/3` and `changes_deep/3` give when what a weak link refers to
  changed: the entry of a map, or something in the quoted range of a text or array.
  """
  defstruct [:path, :target]

  @type t :: %__MODULE__{
          path: [number() | String.t()],
          target: Yex.LocalDoc.WeakLink.t()
        }
end
