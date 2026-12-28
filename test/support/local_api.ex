defmodule Yex.LocalApi do
  @moduledoc false
  # The interface of `Yex` and `Yex.Doc` over `Yex.LocalDoc`, for the tests: documents kept
  # in the process dictionary, handles that read and change them, and events that arrive as
  # messages. So scenarios written for a mutable document run on the values.
  #
  # `Yex.LocalApi.Text.insert(text, 0, "a")` is `Yex.LocalDoc.Text.insert(doc, type, 0, "a")`,
  # and so on: the types take the functions of their `Yex.LocalDoc` module.
  alias Yex.{LocalDoc, LocalDocEvents}

  defmodule Doc do
    @moduledoc false
    defstruct [:ref]
    alias Yex.{LocalApi, LocalDoc}

    def new(opts \\ []) do
      doc = %__MODULE__{ref: make_ref()}
      LocalApi.put(doc, LocalDoc.new(opts))
      doc
    end

    def offset_kind(doc), do: LocalApi.value(doc).store.offset_kind
    def get_text(doc, name), do: root(doc, LocalDoc.text(name))
    def get_array(doc, name), do: root(doc, LocalDoc.array(name))
    def get_map(doc, name), do: root(doc, LocalDoc.map(name))
    def get_xml_fragment(doc, name), do: root(doc, LocalDoc.xml_fragment(name))

    # (naming a root makes it, as in the other interface)
    defp root(doc, type) do
      LocalApi.put(doc, LocalApi.open(LocalApi.value(doc), type))
      LocalApi.wrap(type, doc)
    end

    def transaction(doc, origin \\ nil, fun) do
      LocalApi.put(doc, LocalDoc.begin_transaction(LocalApi.value(doc), origin))

      try do
        fun.()
      after
        LocalApi.change(doc, &LocalDoc.commit_transaction/1)
      end
    end

    def monitor_update_v1(doc, opts \\ []) do
      LocalApi.subscribe(doc, &LocalDocEvents.monitor(&1, :update_v1, {:update, opts[:metadata]}))
    end

    def json_path(doc, path), do: LocalDoc.json_path(LocalApi.value(doc), path)
  end

  ## The documents

  def value(%Doc{ref: ref}), do: Process.get({__MODULE__, ref})
  def put(%Doc{ref: ref}, %LocalDoc{} = value), do: Process.put({__MODULE__, ref}, value)
  def open(%LocalDoc{store: s} = doc, t), do: %{doc | store: elem(Yex.Pure.Ops.open(s, t), 0)}

  @doc "Changes the document with `fun`, which returns it or `{it, result}`; sends its events."
  def change(doc, fun) do
    {new, result} =
      case fun.(value(doc)) do
        {%LocalDoc{} = new, result} -> {new, wrap(result, doc)}
        %LocalDoc{} = new -> {new, :ok}
      end

    {new, events} = LocalDocEvents.take_events(new)
    put(doc, new)
    for {tag, event, origin} <- events, do: send(self(), message(tag, wrap(event, doc), origin))
    result
  end

  def subscribe(doc, fun) do
    change(doc, fn value -> value |> fun.() |> elem(0) end)
    {:ok, doc}
  end

  defp message({:update, metadata}, event, origin), do: {:update_v1, event, origin, metadata}

  defp message({kind, ref, metadata}, event, origin),
    do: {kind, ref, event, origin, metadata}

  ## The shared types

  types = [:Text, :Array, :Map, :XmlFragment, :XmlElement, :XmlText, :WeakLink]

  for name <- types do
    local = Module.concat(LocalDoc, name)
    api = Module.concat(__MODULE__, name)

    # the functions of the LocalDoc module that take a document, read or write
    {:module, _} = Code.ensure_compiled(local)

    functions =
      for {fun, arity} <- local.__info__(:functions),
          fun not in [:__struct__, :index, :slice],
          arity >= 2,
          do: {fun, Macro.generate_arguments(arity - 2, __MODULE__)}

    defmodule api do
      @moduledoc false
      import Kernel, except: [to_string: 1, length: 1]
      defstruct [:doc, :type]

      for {fun, args} <- functions do
        def unquote(fun)(%__MODULE__{doc: doc, type: type}, unquote_splicing(args)) do
          Yex.LocalApi.run(doc, unquote(local), unquote(fun), type, unquote(args))
        end
      end
    end

    def wrap(%unquote(local){} = type, doc), do: %unquote(api){doc: doc, type: type}
  end

  @events [
    Yex.TextEvent,
    Yex.ArrayEvent,
    Yex.MapEvent,
    Yex.XmlEvent,
    Yex.XmlTextEvent,
    Yex.LocalDoc.WeakLinkEvent
  ]

  # what a call returns or an event holds, with the types in it as handles of `doc`
  def wrap(%event{} = v, doc) when event in @events,
    do: struct!(event, v |> Map.from_struct() |> wrap(doc))

  def wrap(v, _doc) when is_struct(v), do: v
  def wrap(v, doc) when is_map(v), do: Map.new(v, fn {k, x} -> {k, wrap(x, doc)} end)
  def wrap(v, doc) when is_list(v), do: Enum.map(v, &wrap(&1, doc))
  def wrap({:ok, v}, doc), do: {:ok, wrap(v, doc)}
  def wrap(v, _doc), do: v

  def run(doc, module, fun, type, args) do
    case apply(module, fun, [value(doc), type | args]) do
      %LocalDoc{} = new -> change(doc, fn _ -> new end)
      {%LocalDoc{} = new, result} -> change(doc, fn _ -> {new, result} end)
      result -> wrap(result, doc)
    end
  end

  def observe(%{doc: doc, type: type}, opts \\ []),
    do: observe(doc, type, :observe, :observe_event, opts)

  def observe_deep(%{doc: doc, type: type}, opts \\ []),
    do: observe(doc, type, :observe_deep, :observe_deep_event, opts)

  defp observe(doc, type, how, kind, opts) do
    ref = make_ref()
    tag = {kind, ref, opts[:metadata]}
    {:ok, _} = subscribe(doc, &apply(LocalDocEvents, how, [&1, type, tag]))
    ref
  end

  ## What `Yex` does with a document

  def apply_update(doc, update, version \\ :v1) do
    case LocalDoc.apply_update(value(doc), update, version) do
      {:ok, new} -> change(doc, fn _ -> new end)
      error -> error
    end
  end

  def encode_state_vector(doc, version \\ :v1),
    do: LocalDoc.encode_state_vector(value(doc), version)

  def encode_state_as_update(doc, state_vector \\ nil, version \\ :v1),
    do: LocalDoc.encode_state_as_update(value(doc), state_vector, version)

  def encode_state_as_update!(doc, state_vector \\ nil, version \\ :v1),
    do: LocalDoc.encode_state_as_update!(value(doc), state_vector, version)

  def pending_update(doc), do: LocalDoc.pending_update(value(doc))

  ## Sticky indexes and the undo manager

  def sticky_index(%{doc: doc, type: type}, index, assoc),
    do: LocalDoc.sticky_index(value(doc), type, index, assoc)

  def sticky_index_offset(doc, sticky), do: LocalDoc.sticky_index_offset(value(doc), sticky)

  def undo_manager(%{doc: doc, type: type}, opts),
    do: change(doc, &LocalDoc.undo_manager(&1, type, opts))

  @doc "Runs a `LocalDoc.undo_*` function, or undo or redo, on the manager."
  def undo(doc, fun, um, args \\ []) do
    args = Enum.map(args, &with(%{doc: %Doc{}, type: type} <- &1, do: type))

    case apply(LocalDoc, fun, [value(doc), um | args]) do
      %LocalDoc{} = new -> change(doc, fn _ -> new end)
      {%LocalDoc{} = new, result} -> change(doc, fn _ -> {new, result} end)
      result -> result
    end
  end
end
