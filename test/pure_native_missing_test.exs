defmodule Yex.Pure.NativeMissingTest do
  # Yex.LocalDoc on a machine without its Rust library. The other tests all run without it too,
  # with YEX_PURE_NIF=0: this is about what happens when it is not there.
  use ExUnit.Case, async: true

  alias Yex.LocalDoc
  alias Yex.LocalDoc.Text
  alias Yex.Pure.Native

  @text "some text, longer than what Elixir always reads by itself"

  # y_ex in a VM of its own, in a directory that has the modules and, as `library`, what is
  # given as the library
  defp start(dir, library) do
    app = Path.join(dir, "y_ex")
    File.mkdir_p!(Path.join(app, "priv/native"))
    File.cp_r!(Application.app_dir(:y_ex, "ebin"), Path.join(app, "ebin"))

    if library do
      for ext <- ~w(so dll),
          do: File.write!(Path.join(app, "priv/native/yex_pure.#{ext}"), library)
    end

    paths = [
      Path.join(app, "ebin") | for(a <- [:elixir, :logger], do: Application.app_dir(a, "ebin"))
    ]

    {:ok, peer, _node} =
      :peer.start_link(%{
        connection: :standard_io,
        args: Enum.flat_map(paths, &[~c"-pa", String.to_charlist(&1)]),
        env: [{~c"YEX_PURE_NIF", ~c"1"}]
      })

    peer
  end

  for {name, library} <- [{"no library", nil}, {"a library that does not load", "not one"}] do
    @tag :tmp_dir
    test "#{name}: Elixir does everything", %{tmp_dir: dir} do
      peer = start(dir, unquote(library))
      call = &:peer.call(peer, &1, &2, &3, 30_000)

      refute call.(Native, :enabled?, [])

      text = LocalDoc.text("t")
      doc = call.(LocalDoc, :new, [[client_id: 1]])
      doc = call.(Text, :insert, [doc, text, 0, @text])

      for version <- [:v1, :v2] do
        {:ok, update} = call.(LocalDoc, :encode_state_as_update, [doc, nil, version])
        assert {:ok, ^update} = LocalDoc.encode_state_as_update(doc, nil, version)

        {:ok, loaded} = call.(LocalDoc, :apply_update, [LocalDoc.new(), update, version])
        assert call.(Text, :to_string, [loaded, text]) == @text
      end

      assert {:error, _} = call.(LocalDoc, :apply_update, [doc, <<1, 2, 3>>])
    end
  end
end
