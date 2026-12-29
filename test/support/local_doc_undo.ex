defmodule Yex.LocalDocUndo do
  @moduledoc false
  # An undo manager kept in a Yex.LocalDoc, which works as that of Yjs: the tests compare
  # Yex.LocalDoc.UndoHistory, the undo to use, and LocalDoc.revert/3 with it.
  import Yex.LocalDoc, only: [is_shared_type: 1]
  alias Yex.LocalDoc
  alias Yex.Pure.{Ops, Undo}

  def new(%LocalDoc{store: s} = doc, scope, opts \\ %Yex.UndoManager.Options{})
      when is_shared_type(scope) do
    LocalDoc.check_no_transaction!(doc)
    check_options!(opts)
    um = %Yex.UndoManager{reference: make_ref()}
    {s, bid} = Ops.open(s, scope)
    {%{doc | store: Undo.new(s, um, bid, opts.capture_timeout, opts.tracked_origins || [])}, um}
  end

  defp check_options!(%{capture_timeout: timeout, tracked_origins: origins}) do
    unless is_integer(timeout) and timeout >= 0,
      do: raise(ArgumentError, "invalid value for :capture_timeout: #{inspect(timeout)}")

    unless origins == nil or is_list(origins),
      do: raise(ArgumentError, "invalid value for :tracked_origins: #{inspect(origins)}")
  end

  def undo(doc, um), do: pop(doc, um, true)
  def redo(doc, um), do: pop(doc, um, false)

  defp pop(%LocalDoc{store: s} = doc, um, undoing) do
    LocalDoc.check_no_transaction!(doc)
    {changed, s} = Undo.pop(s, um, undoing)
    {%{doc | store: s}, changed}
  end

  def stack_sizes(%LocalDoc{store: s}, um) do
    um = Undo.get(s, Undo.key(um))
    %{undo: length(um.undo), redo: length(um.redo)}
  end

  def stop_capturing(doc, um), do: update(doc, &Undo.stop_capturing(&1, Undo.key(um)))

  def clear(doc, um) do
    LocalDoc.check_no_transaction!(doc)
    update(doc, &Undo.clear(&1, Undo.key(um)))
  end

  def expand_scope(%LocalDoc{store: s} = doc, um, scope) when is_shared_type(scope) do
    LocalDoc.check_no_transaction!(doc)
    {s, bid} = Ops.open(s, scope)
    %{doc | store: Undo.expand_scope(s, Undo.key(um), bid)}
  end

  def include_origin(doc, um, origin),
    do: update(doc, &Undo.include_origin(&1, Undo.key(um), origin))

  def get_meta(%LocalDoc{store: s}, um, item_id) do
    case Undo.find_item(s, Undo.key(um), item_id) do
      nil -> {:error, :not_found}
      item -> {:ok, item.meta}
    end
  end

  def put_meta(%LocalDoc{store: s} = doc, um, item_id, meta) do
    case Undo.find_item(s, Undo.key(um), item_id) do
      nil -> {:error, :not_found}
      _ -> {:ok, update(doc, &Undo.put_meta(&1, Undo.key(um), item_id, meta))}
    end
  end

  defp update(%LocalDoc{store: s} = doc, fun), do: %{doc | store: fun.(s)}
end
