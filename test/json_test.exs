defmodule Yex.Pure.JsonTest do
  use ExUnit.Case, async: true
  alias Yex.Pure.Json

  @valid ~w({} [] 0 1 -1 1.5 1e3 null true false "" "a" "\\n" "\\ud83d" [1,2] [[],{}] {"a":1}
            {"a":{"b":[1,null,"c"]},"d":true} {"é":"ü"} 123456789012345678 1234567890123456789012)

  test "valid?/1 agrees with parse/1, also about broken pieces of JSON" do
    assert Enum.all?(@valid, &Json.valid?/1)
    assert Json.valid?(~s( { "a" : [ 1 , 2 ] } ))

    pieces =
      for json <- @valid,
          at <- 0..byte_size(json),
          len <- [0, 1, 2],
          at + len <= byte_size(json) do
        # a piece left out, or written twice
        {a, rest} = :erlang.split_binary(json, at)
        {b, c} = :erlang.split_binary(rest, len)
        [a <> c, a <> b <> b <> c, a <> <<0xFF>> <> c, a <> "," <> c]
      end

    # one JSON in another
    nested = for a <- @valid, b <- @valid, do: ["[#{a},#{b}]", "{#{a}:#{b}}", "#{a}#{b}"]

    for json <- List.flatten([pieces, nested]),
        do: assert(Json.valid?(json) == (Json.parse(json) != :error), "about #{inspect(json)}")
  end
end
