defmodule Yex.Pure.Decode do
  @moduledoc false
  # Turns what decoding malformed bytes raises or throws into `{:error, reason}`.

  @doc "Runs `fun`, which decodes `bytes` (a list for several). Raises when these are no binaries."
  def guard(bytes, fun) do
    unless is_binary(bytes) or (is_list(bytes) and Enum.all?(bytes, &is_binary/1)),
      do: raise(ArgumentError, "argument error")

    decode(fun)
  end

  defp decode(fun) do
    fun.()
  rescue
    _ in [MatchError, FunctionClauseError, CaseClauseError, ArgumentError] ->
      error(message(:unexpected_value))
  catch
    :throw, {:plain, msg} -> {:error, msg}
    :throw, reason -> error(message(reason))
  end

  def error(msg), do: {:error, {:encoding_exception, msg}}

  def message(:invalid_var_int), do: "failed to decode variable length integer"

  def message({:end_of_buffer, n}),
    do:
      "while trying to read more data (expected: #{n} bytes), an unexpected end of buffer was reached"

  def message(:unexpected_end), do: message({:end_of_buffer, 1})
  def message(:unexpected_end_of_buffer), do: message({:end_of_buffer, 1})
  def message(:unexpected_value), do: "while reading, an unexpected value was found"
  def message({:unsupported_content, _ref}), do: message(:unexpected_value)
  def message(:invalid_utf8), do: "malformed update: invalid UTF-8 sequence"
  def message(:invalid_json), do: "JSON parsing error"
  def message(:trailing_bytes), do: "malformed update: trailing bytes"
  def message(msg) when is_binary(msg), do: msg
  def message(other), do: inspect(other)
end
