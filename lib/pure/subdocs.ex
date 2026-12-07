defmodule Yex.Pure.Subdocs do
  @moduledoc false
  # Subdocument bookkeeping (ContentDoc). Minimal for now.
  def integrate(s, _id, _guid, _opts), do: s
  def delete(s, _id), do: s
  def after_commit(s, _t), do: s
  def out(_s, _doc, _it), do: nil
  def content(_s, _d), do: raise(Yex.Pure.NotImplementedError, function: "subdocuments")
end
