defmodule Yex.LocalDoc.UndoHistory do
  @moduledoc """
  Undo and redo for a `Yex.LocalDoc`, kept outside the document as a value of its own.

  The history holds only what it is given: `record/3` takes the document before and after
  an edit to undo later, so edits never recorded (other users' updates, the server's own
  changes) are never undone, whatever came in between. Each user can have a history of
  their own on the same document.

      iex> alias Yex.LocalDoc
      iex> alias Yex.LocalDoc.UndoHistory
      iex> text = LocalDoc.text("text")
      iex> history = UndoHistory.new(scope: [text])
      iex> doc = LocalDoc.Text.insert(LocalDoc.new(), text, 0, "hello")
      iex> edited = LocalDoc.Text.insert(doc, text, 5, " world")
      iex> history = UndoHistory.record(history, doc, edited)
      iex> # someone else's edit, not recorded
      iex> doc = LocalDoc.Text.insert(edited, text, 0, ">")
      iex> {:ok, doc, history} = UndoHistory.undo(history, doc)
      iex> LocalDoc.Text.to_string(doc, text)
      ">hello"
      iex> {:ok, doc, _history} = UndoHistory.redo(history, doc)
      iex> LocalDoc.Text.to_string(doc, text)
      ">hello world"

  Records made within `capture_timeout` milliseconds of the previous one join its item,
  so a run of keystrokes is undone at once; `stop_capturing/1` starts a new item. A record
  clears the redo stack. An item keeps the content its edits deleted, which the document
  itself lets go at commit.

  Options of `new/1`: `:scope`, the shared types whose changes are undone (all of the
  document when not given), and `:capture_timeout` (500 by default).
  """
  alias Yex.LocalDoc
  alias Yex.Pure.{Ops, Revert}

  defstruct scope: nil, capture_timeout: 500, undo: [], redo: [], last_change: 0

  @type t :: %__MODULE__{}

  @doc "An empty history."
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    scope =
      case Keyword.get(opts, :scope) do
        nil -> nil
        types -> MapSet.new(types, &Ops.id_of/1)
      end

    %__MODULE__{scope: scope, capture_timeout: Keyword.get(opts, :capture_timeout, 500)}
  end

  @doc """
  Records the edit that made `new` from `old` (an earlier state of it), to be undone
  later. Nothing is recorded when the edit changed nothing in the scope.
  """
  @spec record(t(), LocalDoc.t(), LocalDoc.t()) :: t()
  def record(%__MODULE__{} = h, %LocalDoc{store: old}, %LocalDoc{store: new} = doc) do
    LocalDoc.check_no_transaction!(doc)

    case Revert.capture(old, new, h.scope) do
      nil ->
        h

      change ->
        now = System.os_time(:millisecond)

        undo =
          case h.undo do
            [top | rest] when h.last_change > 0 and now - h.last_change < h.capture_timeout ->
              [Map.put(Revert.merge(top, change), :meta, top.meta) | rest]

            stack ->
              [Map.put(change, :meta, nil) | stack]
          end

        %{h | undo: undo, redo: [], last_change: now}
    end
  end

  @doc """
  Undoes the last item in `doc` (in a transaction with `origin`):
  `{:ok, doc, history}`, or `{:empty, history}` when there was nothing left to undo.
  """
  @spec undo(t(), LocalDoc.t(), term()) :: {:ok, LocalDoc.t(), t()} | {:empty, t()}
  def undo(%__MODULE__{} = h, %LocalDoc{} = doc, origin \\ nil), do: pop(h, doc, origin, :undo)

  @doc "Redoes the last undone item, like `undo/3`."
  @spec redo(t(), LocalDoc.t(), term()) :: {:ok, LocalDoc.t(), t()} | {:empty, t()}
  def redo(%__MODULE__{} = h, %LocalDoc{} = doc, origin \\ nil), do: pop(h, doc, origin, :redo)

  defp pop(h, doc, origin, from) do
    LocalDoc.check_no_transaction!(doc)
    to = if from == :undo, do: :redo, else: :undo

    case Map.fetch!(h, from) do
      [] ->
        {:empty, h}

      [item | rest] ->
        before = doc.store

        case Revert.undo_item(before, item, origin, h.scope, rest, Map.fetch!(h, to)) do
          {true, s} ->
            # what this did goes on the other stack, to be undone in turn
            others = push(Revert.capture(before, s), item.meta, Map.fetch!(h, to))
            h = %{h | from => rest, to => others, last_change: 0}
            {:ok, %{doc | store: s}, h}

          {false, _} ->
            pop(%{h | from => rest}, doc, origin, from)
        end
    end
  end

  defp push(nil, _meta, stack), do: stack
  defp push(change, meta, stack), do: [Map.put(change, :meta, meta) | stack]

  @doc "Makes the next record start a new item."
  @spec stop_capturing(t()) :: t()
  def stop_capturing(%__MODULE__{} = h), do: %{h | last_change: 0}

  @doc "Empties both stacks."
  @spec clear(t()) :: t()
  def clear(%__MODULE__{} = h), do: %{h | undo: [], redo: [], last_change: 0}

  @doc "How many items can be undone and redone."
  @spec sizes(t()) :: %{undo: non_neg_integer(), redo: non_neg_integer()}
  def sizes(%__MODULE__{undo: u, redo: r}), do: %{undo: length(u), redo: length(r)}

  @doc """
  Stores a term with the next item to undo (`:undo`) or redo (`:redo`), e.g. the cursor
  to put back with it. It moves with the item between the stacks.
  """
  @spec put_meta(t(), :undo | :redo, term()) :: {:ok, t()} | :empty
  def put_meta(%__MODULE__{} = h, stack, meta) when stack in [:undo, :redo] do
    case Map.fetch!(h, stack) do
      [] -> :empty
      [top | rest] -> {:ok, Map.put(h, stack, [%{top | meta: meta} | rest])}
    end
  end

  @doc "The term stored with the next item to undo or redo, nil when none."
  @spec get_meta(t(), :undo | :redo) :: term()
  def get_meta(%__MODULE__{} = h, stack) when stack in [:undo, :redo] do
    case Map.fetch!(h, stack) do
      [] -> nil
      [top | _] -> top.meta
    end
  end
end
