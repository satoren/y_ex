defmodule Yex.Pure.UpdateV2 do
  @moduledoc false
  def from_v1(_update), do: raise(Yex.Pure.NotImplementedError, function: "update v2")
end

defmodule Yex.Pure.Weak do
  @moduledoc false
  def prelim_content(_s, _p), do: raise(Yex.Pure.NotImplementedError, function: "weak links")
  def fill(s, _bid, _p), do: s
end

defmodule Yex.UndefinedRef do
  @moduledoc false
  # A shared type of a kind y_ex has no struct for (yrs UndefinedRef).
  defstruct [:doc]
end
