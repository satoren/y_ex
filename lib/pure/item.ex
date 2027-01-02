defmodule Yex.Pure.Item do
  @moduledoc false
  # A stored struct of the block store, as a record (a tagged tuple) rather than a map:
  # field reads are `elem/2`, and the native code reads and builds it by position.
  #
  #   {:item, id, len, left, right, origin, right_origin, parent, parent_sub,
  #    content, ulen, deleted, keep, redone}
  #
  # The field order is shared with native/yex_pure (load.rs, encode.rs): keep them in sync.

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
    # UTF-8 byte length of string content, so text walks need not recount it
    ulen: nil,
    deleted: false,
    keep: false,
    redone: nil
  )

  @doc "The `:left` or `:right` neighbour of an item."
  def side(itm(left: l), :left), do: l
  def side(itm(right: r), :right), do: r
end
