rustler::atoms! {
    ok,
    error,
  invalid_json,
    invalid_json_path,
    terminated,
    poison_error,

    encoding_exception,
    update_v1,
    update_v2,
    subdocs,
    transaction_cleanup,
    destroy,

    observe_event,
    observe_deep_event,

    out_of_bounds,
    dirty,

    // root kinds
    map,
    array,
    text,
    xml_fragment,
    xml_element,
    xml_text,
    weak_link,
    // branch ids and resolve errors
    root,
    nested,
    deleted,
    untyped,
    unsupported,
    // numbers of JavaScript that no float of Erlang holds
    inf,
    neg_inf = "-inf",
    nan = "NaN",

// messages types
  sync,
  awareness,
  auth,
  query_awareness,
  custom,
  sync_step1,
  sync_step2,
  sync_update,

  //awareness message types
  awareness_update,
  awareness_change,

  action,
  old_value,
  new_value,
  add,
  update,
  insert,
  delete,
  retain,
  attributes,

  // undo manager stack events
  undo_manager_event,
  added,
  updated,
  popped,
  undo,
  redo,
  kind,
  item,
  origin,
  meta,
  not_found,
  struct_ = "__struct__",
  yex_event_buffer,
  type_ = "type",
}
