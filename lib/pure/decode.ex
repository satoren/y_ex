defmodule Yex.Pure.Decode do
  @moduledoc false
  # Turns what decoding malformed bytes raises or throws into `{:error, reason}`.

  def guard(fun) do
    fun.()
  rescue
    e in [MatchError, FunctionClauseError, CaseClauseError, ArgumentError] ->
      error(Exception.message(e))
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
  def message(msg) when is_binary(msg), do: msg
  def message(other), do: inspect(other)
end
