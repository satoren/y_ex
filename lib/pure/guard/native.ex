# Built where Rust is at hand, and recent enough for the crate (see Yex.Pure.Guard, which
# falls back to Polling otherwise).
crate = Path.expand("../../../native/yex_guard", __DIR__)

# `rust-version` of the crate
[_, major, minor] =
  Regex.run(~r/^rust-version = "(\d+)\.(\d+)/m, File.read!(Path.join(crate, "Cargo.toml")))

required = {String.to_integer(major), String.to_integer(minor)}

rust? = fn ->
  with cargo when cargo != nil <- System.find_executable("cargo"),
       # (with rustup there may be a cargo that has no toolchain to run)
       {version, 0} <- System.cmd(cargo, ["--version"], cd: crate, stderr_to_stdout: true),
       [_, major, minor] <- Regex.run(~r/cargo (\d+)\.(\d+)/, version) do
    {String.to_integer(major), String.to_integer(minor)} >= required
  else
    _ -> false
  end
end

native? =
  Application.compile_env(:y_ex, :native_guard, true) and Code.ensure_loaded?(Rustler) and
    rust?.()

if native? do
  defmodule Yex.Pure.Guard.Native do
    @moduledoc false
    # A guard is a native resource whose destructor sends the message (native/yex_guard).
    use Rustler, otp_app: :y_ex, crate: "yex_guard", mode: :release

    @spec new(pid(), term()) :: reference()
    def new(_pid, _message), do: :erlang.nif_error(:nif_not_loaded)
  end
end
