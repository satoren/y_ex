# TODO: Feature Gaps vs yffi

## High Priority

- [x] Add update-binary debug APIs (yupdate_debug_v1 / yupdate_debug_v2)
- [x] Add APIs to retrieve pending update/pending delete set (ytransaction_pending_update / ytransaction_pending_ds / ypending_update_destroy / ydelete_set_destroy)
- [x] Add snapshot and time-travel APIs (ytransaction_snapshot / ytransaction_encode_state_from_snapshot_v1 / ytransaction_encode_state_from_snapshot_v2)
- [x] Add UndoManager observability and stack-metrics APIs (yundo_manager_observe_added / yundo_manager_observe_popped / yundo_manager_undo_stack_len / yundo_manager_redo_stack_len) as `Yex.UndoManager.observe/2`, `undo_stack_size/1`, `redo_stack_size/1`
- [x] Add Doc control APIs (ytransaction_force_gc / ydoc_load / ydoc_clear) as `Yex.Doc.force_gc/1`, `load/1`, `destroy/1`
- [ ] Add read-only transaction APIs (ydoc_read_transaction / ytransaction_writeable)

## Medium Priority

- [x] Add JSONPath query APIs (ytransaction_json_path / yjson_path_iter_next / yjson_path_iter_destroy)
- [x] Add branch identification/re-resolution/liveness APIs (ybranch_id / ybranch_get / ybranch_alive / ybranch_json / ytype_get / ytype_kind) as `Yex.SharedType.branch_id/1`, `resolve/2`, `alive?/1`
- [x] Add StickyIndex serialization APIs (ysticky_index_encode / ysticky_index_decode / ysticky_index_to_json / ysticky_index_from_json / ysticky_index_assoc)
- [x] Add low-level XML traversal APIs (yxmlelem_tree_walker / yxmlelem_tree_walker_next / yxmlelem_tree_walker_destroy) as `Yex.XmlElement.tree_walker/2`, `Yex.XmlFragment.tree_walker/2`
- [x] Add XML attribute-iterator APIs (yxmlelem_attr_iter / yxmltext_attr_iter / yxmlattr_iter_next / yxmlattr_destroy) as `get_attributes/1` of `Yex.XmlElement` and `Yex.XmlText`
- [x] Add direct XmlText attribute APIs (yxmltext_insert_attr / yxmltext_remove_attr / yxmltext_get_attr) as `Yex.XmlText.insert_attribute/3`, `remove_attribute/2`, `get_attribute/2`
- [x] Add embed-specific APIs for Text/XmlText (ytext_insert_embed / yxmltext_insert_embed)
- [x] Add detailed WeakLink read APIs (yweak_read / yweak_xml_string) as `Yex.WeakLink.deref/1`, `to_list/1`, `to_string/1`

## Low Priority

- [x] Add low-level iterator APIs for Array/Map (yarray_iter* / ymap_iter*) as the `Enumerable` implementations and `to_list/1` of `Yex.Array` and `Yex.Map`
- [x] Add supporting APIs (ytext_chunks / ychunks_destroy / ydoc_observe_after_transaction) as `Yex.Text.to_delta/1` and `Yex.Doc.monitor_transaction_cleanup/2`

## Not applicable

- Direct C-ABI APIs for YInput/YOutput (yinput_* / youtput_read_* / youtput_destroy): Elixir terms are converted to and from these values by the NIF, so there is nothing to expose.
