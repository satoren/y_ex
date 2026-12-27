# Built where Rust is at hand (see Yex.Pure.Guard, which falls back to Polling otherwise).
native? =
  Application.compile_env(:y_ex, :native_guard, true) and Code.ensure_loaded?(Rustler) and
    System.find_executable("cargo") != nil

if native? do
  defmodule Yex.Pure.Guard.Native do
    @moduledoc false
    # A guard is a native resource whose destructor sends the message (native/yex_guard).
    use Rustler, otp_app: :y_ex, crate: "yex_guard", mode: :release

    @spec new(pid(), term()) :: reference()
    def new(_pid, _message), do: :erlang.nif_error(:nif_not_loaded)
  end
end
