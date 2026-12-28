Code.require_file("support/fuzz_support.ex", __DIR__)

defmodule Fuzz.Codecs do
  # The smaller formats: what is read must be written the same way again. The first byte
  # picks the format.
  use Kabeam.Target, instrument: Fuzz.Support.modules()

  import Fuzz.Support
  alias Yex.{LocalAwareness, LocalDoc, LocalSync}
  alias Yex.LocalDoc.{Snapshot, StickyIndex}

  @impl true
  def fuzz(<<pick, data::binary>>) do
    version = if rem(pick, 2) == 0, do: :v1, else: :v2

    case rem(div(pick, 2), 7) do
      0 -> round_trip(data, &LocalSync.decode(&1, version), &LocalSync.encode!(&1, version))
      1 -> sticky(data, version)
      2 -> round_trip(data, &Snapshot.decode(&1, version), &Snapshot.encode(&1, version))
      3 -> sticky_json(data)
      4 -> awareness(data)
      5 -> json_path(data)
      6 -> state_vector_of_other(data, version)
    end
  end

  def fuzz(<<>>), do: :ok

  defp round_trip(data, decode, encode) do
    case decode.(data) do
      {:ok, term} ->
        same!({:ok, term}, decode.(encode.(term)), "decoded again")
        term

      {:error, _} ->
        nil
    end
  end

  defp sticky(data, version) do
    sticky =
      round_trip(data, &StickyIndex.decode(&1, version), &StickyIndex.encode(&1, version))

    if sticky, do: use_sticky(sticky)
  end

  defp sticky_json(data) do
    sticky = round_trip(data, &StickyIndex.from_json/1, &StickyIndex.to_json/1)
    if sticky, do: use_sticky(sticky)
  end

  defp use_sticky(sticky) do
    same!({:ok, sticky}, StickyIndex.from_json(StickyIndex.to_json(sticky)), "sticky JSON")

    case LocalDoc.sticky_index_offset(doc(), sticky) do
      {:ok, %{index: i}} when i >= 0 -> :ok
      :error -> :ok
    end
  end

  defp awareness(data) do
    case LocalAwareness.apply_update(LocalAwareness.new(1), data) do
      {:ok, aw, _changes} ->
        update = LocalAwareness.encode_update(aw)
        {:ok, copy, _} = LocalAwareness.apply_update(LocalAwareness.new(2), update)
        same!(LocalAwareness.get_states(aw), LocalAwareness.get_states(copy), "awareness states")

      {:error, _} ->
        :ok
    end
  end

  # (each `..` and `*` multiplies the matches: a path with many takes forever by design)
  defp json_path(data) do
    if length(:binary.matches(data, ["..", "*"])) <= 4, do: eval_json_path(data)
  end

  defp eval_json_path(data) do
    case LocalDoc.json_path(doc(), data) do
      {:ok, list} when is_list(list) -> :ok
      {:error, {:invalid_json_path, message}} when is_binary(message) -> :ok
    end
  end

  defp state_vector_of_other(data, version) do
    doc = doc()

    case LocalDoc.encode_state_as_update(doc, data, version) do
      {:ok, update} -> apply!(doc, update, version)
      {:error, {:encoding_exception, _}} -> :ok
    end
  end

  defp doc do
    LocalDoc.new(client_id: 1, skip_gc: true)
    |> LocalDoc.Text.insert(LocalDoc.text("t"), 0, "héllo")
    |> LocalDoc.Text.delete(LocalDoc.text("t"), 0, 1)
    |> LocalDoc.Array.insert_list(LocalDoc.array("a"), 0, [1, "x", [1, 2, %{"k" => 1}]])
    |> LocalDoc.Map.set(LocalDoc.map("m"), "k", %{"a" => [1, %{"b" => nil}]})
    |> LocalDoc.Map.set(
      LocalDoc.map("m"),
      "n",
      Yex.ArrayPrelim.from([1, Yex.MapPrelim.from(%{"a" => 1})])
    )
  end
end
