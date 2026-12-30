defmodule Yex.LocalAwareness do
  @moduledoc """
  ### ⚠️ Experimental

  Like `Yex.LocalDoc`, this module may still change in incompatible ways.

  The awareness of y-protocols (who is connected, their cursors and the like) as a value,
  like `Yex.LocalDoc` for a document: no process, nothing sent anywhere. Each function
  returns the new awareness; one that applies or removes states also says what changed.

      iex> alias Yex.LocalAwareness
      iex> server = LocalAwareness.new(1)
      iex> client = LocalAwareness.new(2) |> LocalAwareness.set_local_state(%{"name" => "ann"})
      iex> update = LocalAwareness.encode_update(client)
      iex> {:ok, server, change} = LocalAwareness.apply_update(server, update)
      iex> change
      %{change: %{added: [2], updated: [], removed: []}, update: %{added: [2], updated: [], removed: []}}
      iex> LocalAwareness.get_states(server)
      %{2 => %{"name" => "ann"}}

  A summary lists client ids: `change` the states added, changed or removed (nil when none
  did), `update` also those renewed unchanged (nil when nothing arrived that counts), as the
  two kinds of events of `Yex.Awareness`.
  """
  alias Yex.Pure.{Awareness, Decode, Types}

  defstruct [:state]

  @type t :: %__MODULE__{state: map()}
  @type summary :: %{added: [integer()], updated: [integer()], removed: [integer()]}
  @type changes :: %{change: summary() | nil, update: summary() | nil}

  @max_client_id 9_007_199_254_740_991

  @doc "An empty awareness for the client `client_id` (usually the document's)."
  @spec new(non_neg_integer()) :: t()
  def new(client_id) when is_integer(client_id) and client_id in 0..@max_client_id,
    do: %__MODULE__{state: Awareness.new_state(client_id)}

  @spec client_id(t()) :: non_neg_integer()
  def client_id(%__MODULE__{state: st}), do: st.client_id

  @doc "The states by client id, the local one included."
  @spec get_states(t()) :: %{integer() => term()}
  def get_states(%__MODULE__{state: st}), do: Awareness.states(st)

  @spec get_client_ids(t()) :: [integer()]
  def get_client_ids(%__MODULE__{} = aw), do: aw |> get_states() |> Map.keys()

  @spec get_local_state(t()) :: term()
  def get_local_state(%__MODULE__{state: st} = aw), do: Map.get(get_states(aw), st.client_id)

  @doc "Sets the local client's state (a JSON-like map)."
  @spec set_local_state(t(), map()) :: t()
  def set_local_state(%__MODULE__{state: st} = aw, map) when is_map(map),
    do: %{aw | state: Awareness.set_local(st, Awareness.encode_json(Types.to_plain!(map)))}

  @doc "Marks the local client's state as removed, as when it disconnects."
  @spec clean_local_state(t()) :: t()
  def clean_local_state(%__MODULE__{state: st} = aw),
    do: %{aw | state: Awareness.remove_state(st, st.client_id)}

  @doc """
  Applies an awareness update from another client: `{:ok, awareness, changes}`, or
  `{:error, reason}` for one it cannot read.
  """
  @spec apply_update(t(), binary()) :: {:ok, t(), changes()} | {:error, term()}
  def apply_update(%__MODULE__{state: st} = aw, update) do
    with {:ok, entries} <- Decode.guard(update, fn -> {:ok, Awareness.decode_update(update)} end) do
      {st, change, summary} = Awareness.apply_entries(st, entries)
      {:ok, %{aw | state: st}, %{change: change, update: summary}}
    end
  end

  @doc """
  Removes the states of `clients` that are there, e.g. of a connection that closed:
  `{awareness, changes}`, both summaries nil when none was.
  """
  @spec remove_states(t(), [integer()]) :: {t(), changes()}
  def remove_states(%__MODULE__{state: st} = aw, clients) do
    {st, removed} =
      Enum.reduce(clients, {st, []}, fn id, {st, removed} ->
        case st.states do
          %{^id => {clock, ts, data}} when data != nil ->
            {%{st | states: Map.put(st.states, id, {clock + 1, ts, nil})}, [id | removed]}

          _ ->
            {st, removed}
        end
      end)

    case Enum.reverse(removed) do
      [] ->
        {%{aw | state: st}, %{change: nil, update: nil}}

      removed ->
        summary = %{added: [], updated: [], removed: removed}
        {%{aw | state: st}, %{change: summary, update: summary}}
    end
  end

  @doc """
  The awareness update with the states of `clients` (all present by default), for
  `apply_update/2` elsewhere. Raises `ArgumentError` for a client it does not know.
  """
  @spec encode_update(t(), [integer()] | nil) :: binary()
  def encode_update(%__MODULE__{state: st}, clients \\ nil) do
    Awareness.encode_update(st, clients)
  catch
    :throw, {:client_not_found, id} -> raise ArgumentError, "client ID `#{id}` not found"
  end
end
