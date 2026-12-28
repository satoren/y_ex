defmodule Yex.LocalDoc.Subdoc do
  @moduledoc """
  A sub document in a `Yex.LocalDoc`: a document of its own that the parent refers to.

  The parent stores only what is in this struct, not the content. Put one in as a value,
  in an array, a map, an XML attribute or a prelim, and read it back the same way:

      iex> alias Yex.LocalDoc
      iex> pages = LocalDoc.map("pages")
      iex> page = LocalDoc.new(guid: "page-1")
      iex> parent = LocalDoc.new()
      iex> subdoc = %LocalDoc.Subdoc{guid: LocalDoc.guid(page)}
      iex> parent = LocalDoc.Map.set(parent, pages, "first", subdoc)
      iex> LocalDoc.Map.get(parent, pages, "first").guid
      "page-1"
      iex> LocalDoc.subdocs(parent) == [subdoc]
      true

  The content is a `Yex.LocalDoc` that you keep and sync beside the parent, by its guid. A
  peer that finds the sub document in the parent makes an empty document with that guid,
  `LocalDoc.new(guid: subdoc.guid)`, and syncs it with whoever has the content, e.g. with
  the `Yex.LocalSharedDoc` of that name. So there is nothing to load or destroy here:
  start syncing the document when you need it, and drop it when you are done.
  `Yex.LocalDoc.changes/3` shows which ones came into an array or a map.

  Fields:

    * `:guid` - The guid of the sub document. Required.
    * `:auto_load` - Asks every peer to load the content at once, not when it is needed.
      Defaults to `false`.
    * `:skip_gc` - Whether the document keeps the content of what is deleted
      (`gc: false` in Yjs), for `LocalDoc.new/1`. Defaults to `false`.
    * `:collection_id` - An id of the collection the document belongs to. Yjs does not read
      it, yrs does. Defaults to nil.
    * `:meta` - Any plain value to keep with it. yrs drops it when it writes the parent.
      Defaults to nil.
  """

  @enforce_keys [:guid]
  defstruct [:guid, :collection_id, :meta, auto_load: false, skip_gc: false]

  @type t :: %__MODULE__{
          guid: String.t(),
          auto_load: boolean(),
          skip_gc: boolean(),
          collection_id: String.t() | nil,
          meta: term()
        }
end
