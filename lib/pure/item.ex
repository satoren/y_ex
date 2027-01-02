defmodule Yex.Pure.Item do
  @moduledoc false
  # A stored struct of the block store, as a record (a tagged tuple) rather than a map:
  # field reads are `elem/2`, and an update copies one small tuple.
  #
  #   {:item, id, len, left, right, origin, right_origin, parent, parent_sub,
  #    content, deleted, redone}
  #
  # A document has very many of them: every field is a word for each.

  require Record

  Record.defrecord(:itm, :item,
    id: nil,
    len: 0,
    left: nil,
    right: nil,
    origin: nil,
    right_origin: nil,
    parent: nil,
    parent_sub: nil,
    content: nil,
    deleted: false,
    redone: nil
  )

  @doc "The `:left` or `:right` neighbour of an item."
  def side(itm(left: l), :left), do: l
  def side(itm(right: r), :right), do: r
end
