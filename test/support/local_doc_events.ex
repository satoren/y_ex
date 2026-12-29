defmodule Yex.LocalDocEvents do
  @moduledoc false
  # Subscriptions recorded in a Yex.LocalDoc and taken out by the test: the events a
  # document process would deliver, to compare LocalDoc.changes/3 and the rest against.
  alias Yex.LocalDoc
  alias Yex.Pure.Ops

  def observe(doc, type, tag \\ nil), do: subscribe_to(doc, type, :observe, tag)
  def observe_deep(doc, type, tag \\ nil), do: subscribe_to(doc, type, :observe_deep, tag)

  # a root observed is one of its kind from then on, as Yex.Doc.get_text/2 and the like make it
  defp subscribe_to(%LocalDoc{store: s} = doc, type, kind, tag) do
    {s, bid} = Ops.open(s, type)
    subscribe(%{doc | store: s}, %{kind: kind, metadata: tag, doc: nil, target: bid})
  end

  def monitor(doc, kind, tag \\ nil)
      when kind in [:update_v1, :update_v2, :transaction_cleanup, :subdocs],
      do: subscribe(doc, %{kind: kind, metadata: tag})

  def observe_undo(doc, %Yex.UndoManager{} = um, tag \\ nil),
    do: subscribe(doc, %{kind: :undo_manager, um: um.reference, metadata: tag})

  # Records the events of kind `sub.kind` in the store as they happen.
  def subscribe(%LocalDoc{store: s} = doc, sub) do
    id = s.next_sub
    {%{doc | store: %{s | subs: Map.put(s.subs, id, sub), next_sub: id + 1}}, id}
  end

  def unsubscribe(%LocalDoc{store: s} = doc, id),
    do: %{doc | store: %{s | subs: Map.delete(s.subs, id)}}

  def take_events(%LocalDoc{store: s} = doc) do
    events = for {sub, event, origin} <- s.outbox, do: {sub.metadata, event, origin}
    {%{doc | store: %{s | outbox: []}}, Enum.reverse(events)}
  end
end
