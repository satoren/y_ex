defmodule Yex.Pure.UpdateV2 do
  @moduledoc false
  def from_v1(_update), do: raise(Yex.Pure.NotImplementedError, function: "update v2")
end

defmodule Yex.Pure.EventBuffer do
  @moduledoc false
  def push(_buffer, _msg), do: :ok
end

defmodule Yex.Pure.Xml do
  @moduledoc false
  def fill_text(s, _bid, _p), do: s
  def fill_element(s, _bid, _p), do: s
  def fill_fragment(s, _bid, _p), do: s
  def to_string(_s, _bid), do: ""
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
