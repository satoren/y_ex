defmodule Yex.Pure.Heap do
  @moduledoc false
  # A large update makes the heap of the process grow from little to the size of the
  # document. Each step on the way is a garbage collection that copies all there is so far:
  # half of the time that loading a document takes. With room for it from the start there are
  # a few, and the heap ends no larger than it did.

  @large 32 * 1024
  # words for a byte of an update: about what the structs in it take
  @words_per_byte 2
  @most_words 4 * 1024 * 1024

  @doc "Runs `fun`, which applies `update`, with room on the heap for a large one."
  def with_room(update, fun) when is_binary(update) and byte_size(update) >= @large do
    words = min(byte_size(update) * @words_per_byte, @most_words)

    if grows?(words) do
      old = Process.flag(:min_heap_size, words)

      try do
        fun.()
      after
        Process.flag(:min_heap_size, old)
      end
    else
      fun.()
    end
  end

  def with_room(_update, fun), do: fun.()

  # (not when the user set a limit for the heap: that is for them to divide up)
  defp grows?(words) do
    {:garbage_collection, info} = Process.info(self(), :garbage_collection)
    info[:min_heap_size] < words and unlimited?(info[:max_heap_size])
  end

  defp unlimited?(%{size: size}), do: size == 0
  defp unlimited?(size), do: size in [nil, 0]
end
