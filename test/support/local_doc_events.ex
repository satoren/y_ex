defmodule Yex.LocalDocEvents do
  @moduledoc false
  # Subscriptions recorded in a Yex.LocalDoc and taken out by the test: the events a
  # document process would deliver, to compare LocalDoc.changes/3 and the rest against.
  alias Yex.LocalDoc
  alias Yex.Pure.Ops

  def observe(doc, type, tag \\ nil),
    do: doc |> open(type) |> Ops.subscribe(type, %{kind: :observe, metadata: tag, doc: nil})

  def observe_deep(doc, type, tag \\ nil),
    do: doc |> open(type) |> Ops.subscribe(type, %{kind: :observe_deep, metadata: tag, doc: nil})

  # a root observed is one of its kind from then on, as Yex.Doc.get_text/2 and the like make it
  defp open(%LocalDoc{store: s} = doc, type), do: %{doc | store: elem(Ops.open(s, type), 0)}

  def monitor(doc, kind, tag \\ nil)
      when kind in [:update_v1, :update_v2, :transaction_cleanup, :subdocs],
      do: LocalDoc.subscribe(doc, %{kind: kind, metadata: tag})

  def observe_undo(doc, %Yex.UndoManager{} = um, tag \\ nil),
    do: LocalDoc.subscribe(doc, %{kind: :undo_manager, um: um.reference, metadata: tag})

  def unsubscribe(%LocalDoc{store: s} = doc, id),
    do: %{doc | store: %{s | subs: Map.delete(s.subs, id)}}

  def take_events(%LocalDoc{store: s} = doc) do
    events = for {sub, event, origin} <- s.outbox, do: {sub.metadata, event, origin}
    {%{doc | store: %{s | outbox: []}}, Enum.reverse(events)}
  end
end
