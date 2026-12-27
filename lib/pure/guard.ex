defmodule Yex.Pure.Guard do
  @moduledoc false
  # Notices when a handle is garbage collected. The handles of the former NIF were
  # resources: a document went with the last term that referred to it, in whatever process
  # or table that was. An Elixir term cannot tell, so a handle carries a guard, which sends
  # a message to the process behind it when its last copy is gone.
  #
  # Native does this at once, but takes Rust to build. Without a recent Rust, or with
  # `config :y_ex, native_guard: false`, it is Polling, which notices within about a second.

  @impl_module (case Code.ensure_compiled(Yex.Pure.Guard.Native) do
                  {:module, native} -> native
                  {:error, _} -> Yex.Pure.Guard.Polling
                end)

  @type t :: term()

  @doc "A term of which the last copy going away sends `message` to `pid`."
  @spec new(pid(), term()) :: t()
  defdelegate new(pid, message), to: @impl_module

  @doc "`new/2` for the calling process, which has just started and has no guard yet."
  @spec first(term()) :: t()
  if @impl_module == Yex.Pure.Guard.Polling do
    defdelegate first(message), to: @impl_module
  else
    def first(message), do: new(self(), message)
  end

  @doc "What `Yex.Pure.Supervisor` runs for the guards."
  if @impl_module == Yex.Pure.Guard.Polling do
    def children, do: [@impl_module]
  else
    def children, do: []
  end

  @doc "The module that does the work."
  def implementation, do: @impl_module
end
