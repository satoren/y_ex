defmodule Yex.Nif do
  @moduledoc false
  # Do not use directly

  version = Mix.Project.config()[:version]

  force_build =
    if System.get_env("RUSTLER_PRECOMPILATION_YEX_BUILD") != nil do
      [force_build: System.get_env("RUSTLER_PRECOMPILATION_YEX_BUILD") in ["1", "true"]]
    else
      []
    end

  use RustlerPrecompiled,
      [
        otp_app: :y_ex,
        crate: "yex",
        base_url: "https://github.com/satoren/y_ex/releases/download/v#{version}",
        version: version,
        # Set explicitly so the release does not depend on the rustler_precompiled default
        # (2.15 and 2.16 before 0.7.0). Keep in sync with the release workflow's matrix.
        # 2.15 loads on OTP 22 and later.
        nif_versions: ["2.15"]
      ] ++ force_build

  # Inputs above this take the DirtyCpu twins. Dirty CPU schedulers are a fixed pool
  # (one per normal scheduler by default) and a call holds a slot for its whole
  # duration, so keeping small updates off it stops them queueing behind large
  # applies. 16_384 is the largest power of two below the smallest map update whose
  # normal-scheduler median passes 1 ms (26.8 KB). See benchmark/dirty_cutoff.exs.
  def dirty_cutoff(), do: 16_384

  # The encoders and to_json readers cost what the document costs, which Elixir cannot
  # measure before the call. Their normal NIFs check the doc's item count (the sum of its
  # state vector, O(clients)) under their own read transaction and return :dirty without
  # doing the work above these limits; callers then use the DirtyCpu twin. The encode
  # limit is the largest power of two below the smallest item count whose normal-scheduler
  # median passes 1 ms (20_000), and the JSON limit follows the same rule for map_to_json
  # (2_000). Arrays are about 20x cheaper per item and share the JSON limit to keep one
  # rule. See benchmark/dirty_encoders.exs.
  def dirty_encode_items(), do: 16_384
  def dirty_json_items(), do: 1_024

  # The XML children readers return :dirty without reading above this many children; callers
  # then use the DirtyCpu twin. The largest power of two below the smallest child count whose
  # normal-scheduler median passes 1 ms (4_000).
  def dirty_xml_children(), do: 2_048

  # map_clear deletes every entry and nested item, and its auto-commit builds one
  # observer event entry per removed key, so it also costs what the document costs. Its
  # normal NIF returns :dirty above this many doc items. With observe and observe_deep
  # attached, the smallest item count whose normal-scheduler median passes 1 ms is about
  # 500 (about 2_250 with no observers). See benchmark/dirty_map_clear.exs.
  def dirty_clear_items(), do: 256

  def doc_new(), do: :erlang.nif_error(:nif_not_loaded)
  def doc_with_options(_option), do: :erlang.nif_error(:nif_not_loaded)
  def doc_get_or_insert_text(_doc, _cur_txn, _name), do: :erlang.nif_error(:nif_not_loaded)
  def doc_get_or_insert_array(_doc, _cur_txn, _name), do: :erlang.nif_error(:nif_not_loaded)
  def doc_get_or_insert_map(_doc, _cur_txn, _name), do: :erlang.nif_error(:nif_not_loaded)

  def doc_get_or_insert_xml_fragment(_doc, _cur_txn, _name),
    do: :erlang.nif_error(:nif_not_loaded)

  def doc_root_refs(_doc, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)

  def doc_monitor_update_v1(_doc, _cur_txn, _pid, _metadata),
    do: :erlang.nif_error(:nif_not_loaded)

  def doc_monitor_update_v1_sink(_doc, _cur_txn, _sink),
    do: :erlang.nif_error(:nif_not_loaded)

  def doc_monitor_update_v2(_doc, _cur_txn, _pid, _metadata),
    do: :erlang.nif_error(:nif_not_loaded)

  def doc_monitor_subdocs(_doc, _cur_txn, _pid, _metadata),
    do: :erlang.nif_error(:nif_not_loaded)

  def doc_monitor_transaction_cleanup(_doc, _cur_txn, _pid, _metadata),
    do: :erlang.nif_error(:nif_not_loaded)

  def doc_monitor_destroy(_doc, _cur_txn, _pid, _metadata),
    do: :erlang.nif_error(:nif_not_loaded)

  def doc_subdocs(_doc, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)

  def doc_client_id(_doc),
    do: :erlang.nif_error(:nif_not_loaded)

  def doc_guid(_doc),
    do: :erlang.nif_error(:nif_not_loaded)

  def doc_collection_id(_doc),
    do: :erlang.nif_error(:nif_not_loaded)

  def doc_skip_gc(_doc),
    do: :erlang.nif_error(:nif_not_loaded)

  def doc_auto_load(_doc),
    do: :erlang.nif_error(:nif_not_loaded)

  def doc_should_load(_doc),
    do: :erlang.nif_error(:nif_not_loaded)

  def doc_offset_kind(_doc),
    do: :erlang.nif_error(:nif_not_loaded)

  def doc_force_gc(_doc, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)
  def doc_load(_doc), do: :erlang.nif_error(:nif_not_loaded)
  def doc_destroy(_doc), do: :erlang.nif_error(:nif_not_loaded)

  def sub_unsubscribe(_sub, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)

  def doc_begin_transaction(_doc, _origin), do: :erlang.nif_error(:nif_not_loaded)
  def commit_transaction(_txn, _origin), do: :erlang.nif_error(:nif_not_loaded)

  def text_insert(_text, _cur_txn, _index, _content), do: :erlang.nif_error(:nif_not_loaded)

  def text_insert_with_attributes(_text, _cur_txn, _index, _content, _attr),
    do: :erlang.nif_error(:nif_not_loaded)

  def text_insert_embed(_text, _cur_txn, _index, _embed),
    do: :erlang.nif_error(:nif_not_loaded)

  def text_insert_embed_with_attributes(_text, _cur_txn, _index, _embed, _attr),
    do: :erlang.nif_error(:nif_not_loaded)

  def text_quote(_text, _cur_txn, _index, _len), do: :erlang.nif_error(:nif_not_loaded)

  def text_apply_delta(_text, _cur_txn, _delta),
    do: :erlang.nif_error(:nif_not_loaded)

  def text_to_delta(_text, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)

  def text_to_delta_with_snapshots(_text, _cur_txn, _snapshot, _prev_snapshot),
    do: :erlang.nif_error(:nif_not_loaded)

  def text_delete(_text, _cur_txn, _index, _len), do: :erlang.nif_error(:nif_not_loaded)
  def text_format(_text, _cur_txn, _index, _len, _attr), do: :erlang.nif_error(:nif_not_loaded)
  def text_to_string(_text, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)
  def text_length(_text, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)

  def array_insert(_array, _cur_txn, _index, _value), do: :erlang.nif_error(:nif_not_loaded)
  def array_insert_list(_array, _cur_txn, _index, _values), do: :erlang.nif_error(:nif_not_loaded)

  def array_insert_and_get(_array, _cur_txn, _index, _value),
    do: :erlang.nif_error(:nif_not_loaded)

  def array_length(_array, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)
  def array_to_list(_array, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)

  def array_slice(_array, _cur_txn, _start_index, _amount, _step),
    do: :erlang.nif_error(:nif_not_loaded)

  def array_get(_array, _cur_txn, _index), do: :erlang.nif_error(:nif_not_loaded)

  def array_delete_range(_array, _cur_txn, _index, _length),
    do: :erlang.nif_error(:nif_not_loaded)

  def array_quote(_array, _cur_txn, _index, _len), do: :erlang.nif_error(:nif_not_loaded)

  def array_to_json(_array, _cur_txn, _item_limit), do: :erlang.nif_error(:nif_not_loaded)
  def array_to_json_dirty(_array, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)

  def map_set(_map, _cur_txn, _key, _value), do: :erlang.nif_error(:nif_not_loaded)
  def map_size(_map, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)
  def map_get(_map, _cur_txn, _key), do: :erlang.nif_error(:nif_not_loaded)
  def map_contains_key(_map, _cur_txn, _key), do: :erlang.nif_error(:nif_not_loaded)
  def map_delete(_map, _cur_txn, _key), do: :erlang.nif_error(:nif_not_loaded)
  def map_clear(_map, _cur_txn, _item_limit), do: :erlang.nif_error(:nif_not_loaded)
  def map_clear_dirty(_map, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)
  def map_to_map(_map, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)
  def map_keys(_map, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)
  def map_values(_map, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)
  def map_to_json(_map, _cur_txn, _item_limit), do: :erlang.nif_error(:nif_not_loaded)
  def map_to_json_dirty(_map, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)
  def map_link(_map, _cur_txn, _key), do: :erlang.nif_error(:nif_not_loaded)

  def xml_fragment_insert(_xml_fragment, _cur_txn, _index, _content),
    do: :erlang.nif_error(:nif_not_loaded)

  def xml_fragment_insert_and_get(_xml_fragment, _cur_txn, _index, _content),
    do: :erlang.nif_error(:nif_not_loaded)

  def xml_fragment_delete_range(_xml_fragment, _cur_txn, _index, _length),
    do: :erlang.nif_error(:nif_not_loaded)

  def xml_fragment_get(_xml_fragment, _cur_txn, _index), do: :erlang.nif_error(:nif_not_loaded)
  def xml_fragment_to_string(_xml_fragment, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)
  def xml_fragment_length(_xml_fragment, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)

  def xml_fragment_tree_walker(_xml_fragment, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)
  def xml_element_tree_walker(_xml_element, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)

  def xml_fragment_children(_xml_fragment, _cur_txn, _child_limit),
    do: :erlang.nif_error(:nif_not_loaded)

  def xml_fragment_children_dirty(_xml_fragment, _cur_txn),
    do: :erlang.nif_error(:nif_not_loaded)

  def xml_element_children(_xml_element, _cur_txn, _child_limit),
    do: :erlang.nif_error(:nif_not_loaded)

  def xml_element_children_dirty(_xml_element, _cur_txn),
    do: :erlang.nif_error(:nif_not_loaded)

  def xml_fragment_child_index(_xml_fragment, _cur_txn, _node),
    do: :erlang.nif_error(:nif_not_loaded)

  def xml_element_child_index(_xml_element, _cur_txn, _node),
    do: :erlang.nif_error(:nif_not_loaded)

  def xml_fragment_query_selector(_xml_fragment, _cur_txn, _tag, _first_only),
    do: :erlang.nif_error(:nif_not_loaded)

  def xml_element_query_selector(_xml_element, _cur_txn, _tag, _first_only),
    do: :erlang.nif_error(:nif_not_loaded)

  def xml_text_insert_attribute(_xml_text, _cur_txn, _key, _value),
    do: :erlang.nif_error(:nif_not_loaded)

  def xml_text_remove_attribute(_xml_text, _cur_txn, _key),
    do: :erlang.nif_error(:nif_not_loaded)

  def xml_text_get_attribute(_xml_text, _cur_txn, _key), do: :erlang.nif_error(:nif_not_loaded)
  def xml_text_get_attributes(_xml_text, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)

  def xml_fragment_parent(_xml_fragment, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)

  def xml_element_insert(_xml_element, _cur_txn, _index, _content),
    do: :erlang.nif_error(:nif_not_loaded)

  def xml_element_insert_and_get(_xml_element, _cur_txn, _index, _content),
    do: :erlang.nif_error(:nif_not_loaded)

  def xml_element_delete_range(_xml_element, _cur_txn, _index, _length),
    do: :erlang.nif_error(:nif_not_loaded)

  def xml_element_get(_xml_element, _cur_txn, _index), do: :erlang.nif_error(:nif_not_loaded)
  def xml_element_length(_xml_element, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)

  def xml_element_insert_attribute(_xml_element, _cur_txn, _key, _value),
    do: :erlang.nif_error(:nif_not_loaded)

  def xml_element_remove_attribute(_xml_element, _cur_txn, _key),
    do: :erlang.nif_error(:nif_not_loaded)

  def xml_element_get_attribute(_xml_element, _cur_txn, _key),
    do: :erlang.nif_error(:nif_not_loaded)

  def xml_element_get_tag(_xml_element, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)
  def xml_element_get_attributes(_xml_element, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)
  def xml_element_next_sibling(_xml_element, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)
  def xml_element_prev_sibling(_xml_element, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)
  def xml_element_to_string(_xml_element, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)

  def xml_element_parent(_xml_element, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)

  def xml_text_insert(_xml_text, _cur_txn, _index, _content),
    do: :erlang.nif_error(:nif_not_loaded)

  def xml_text_insert_with_attributes(_xml_text, _cur_txn, _index, _content, _attr),
    do: :erlang.nif_error(:nif_not_loaded)

  def xml_text_insert_embed(_xml_text, _cur_txn, _index, _embed),
    do: :erlang.nif_error(:nif_not_loaded)

  def xml_text_insert_embed_with_attributes(_xml_text, _cur_txn, _index, _embed, _attr),
    do: :erlang.nif_error(:nif_not_loaded)

  def xml_text_delete(_xml_text, _cur_txn, _index, _length),
    do: :erlang.nif_error(:nif_not_loaded)

  def xml_text_format(_xml_text, _cur_txn, _index, _length, _attr),
    do: :erlang.nif_error(:nif_not_loaded)

  def xml_text_apply_delta(_xml_text, _cur_txn, _delta), do: :erlang.nif_error(:nif_not_loaded)
  def xml_text_length(_xml_text, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)

  def xml_text_next_sibling(_xml_text, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)
  def xml_text_prev_sibling(_xml_text, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)
  def xml_text_to_delta(_xml_text, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)

  def xml_text_to_delta_with_snapshots(_xml_text, _cur_txn, _snapshot, _prev_snapshot),
    do: :erlang.nif_error(:nif_not_loaded)

  def xml_text_to_string(_xml_text, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)

  def xml_text_parent(_xml_text, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)
  def xml_text_quote(_xml_text, _cur_txn, _index, _len), do: :erlang.nif_error(:nif_not_loaded)

  def shared_type_observe(_map, _cur_txn, _pid, _ref, _metadata),
    do: :erlang.nif_error(:nif_not_loaded)

  def shared_type_observe_deep(_map, _cur_txn, _pid, _ref, _metadata),
    do: :erlang.nif_error(:nif_not_loaded)

  def shared_type_branch_id(_shared_type), do: :erlang.nif_error(:nif_not_loaded)
  def shared_type_alive(_shared_type, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)

  def shared_type_resolve(_doc, _cur_txn, _branch_id),
    do: :erlang.nif_error(:nif_not_loaded)

  def sticky_index_new(_shared_type, _cur_txn, _index, _assoc),
    do: :erlang.nif_error(:nif_not_loaded)

  def sticky_index_get_offset(_sticky_index, _cur_txn),
    do: :erlang.nif_error(:nif_not_loaded)

  def sticky_index_encode(sticky_index),
    do: sticky_index_encode_v1(sticky_index)

  def sticky_index_decode(doc, binary),
    do: sticky_index_decode_v1(doc, binary)

  def sticky_index_to_json(_sticky_index),
    do: :erlang.nif_error(:nif_not_loaded)

  def sticky_index_from_json(_json, _doc),
    do: :erlang.nif_error(:nif_not_loaded)

  def sticky_index_assoc(_sticky_index),
    do: :erlang.nif_error(:nif_not_loaded)

  def sticky_index_encode_v1(_sticky_index),
    do: :erlang.nif_error(:nif_not_loaded)

  def sticky_index_decode_v1(_doc, _binary),
    do: :erlang.nif_error(:nif_not_loaded)

  def sticky_index_encode_v2(_sticky_index),
    do: :erlang.nif_error(:nif_not_loaded)

  def sticky_index_decode_v2(_doc, _binary),
    do: :erlang.nif_error(:nif_not_loaded)

  def encode_state_vector_v1(_doc, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)

  def encode_state_as_update_v1(_doc, _cur_txn, _diff, _item_limit),
    do: :erlang.nif_error(:nif_not_loaded)

  def encode_state_as_update_v1_dirty(_doc, _cur_txn, _diff),
    do: :erlang.nif_error(:nif_not_loaded)

  def encode_diff_and_state_vector_v1(_doc, _cur_txn, _remote_sv, _item_limit),
    do: :erlang.nif_error(:nif_not_loaded)

  def encode_diff_and_state_vector_v1_dirty(_doc, _cur_txn, _remote_sv),
    do: :erlang.nif_error(:nif_not_loaded)

  def apply_update_v1(_doc, _cur_txn, _update), do: :erlang.nif_error(:nif_not_loaded)
  def apply_update_v1_dirty(_doc, _cur_txn, _update), do: :erlang.nif_error(:nif_not_loaded)
  def merge_updates_v1(_updates), do: :erlang.nif_error(:nif_not_loaded)
  def merge_updates_v1_dirty(_updates), do: :erlang.nif_error(:nif_not_loaded)
  def update_debug_v1(_update), do: :erlang.nif_error(:nif_not_loaded)

  def encode_state_vector_v2(_doc, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)

  def encode_state_as_update_v2(_doc, _cur_txn, _diff, _item_limit),
    do: :erlang.nif_error(:nif_not_loaded)

  def encode_state_as_update_v2_dirty(_doc, _cur_txn, _diff),
    do: :erlang.nif_error(:nif_not_loaded)

  def apply_update_v2(_doc, _cur_txn, _update), do: :erlang.nif_error(:nif_not_loaded)
  def apply_update_v2_dirty(_doc, _cur_txn, _update), do: :erlang.nif_error(:nif_not_loaded)
  def merge_updates_v2(_updates), do: :erlang.nif_error(:nif_not_loaded)
  def merge_updates_v2_dirty(_updates), do: :erlang.nif_error(:nif_not_loaded)
  def update_debug_v2(_update), do: :erlang.nif_error(:nif_not_loaded)

  def diff_update_v1(_update, _sv), do: :erlang.nif_error(:nif_not_loaded)
  def diff_update_v1_dirty(_update, _sv), do: :erlang.nif_error(:nif_not_loaded)
  def diff_update_v2(_update, _sv), do: :erlang.nif_error(:nif_not_loaded)
  def diff_update_v2_dirty(_update, _sv), do: :erlang.nif_error(:nif_not_loaded)
  def encode_state_vector_from_update_v1(_update), do: :erlang.nif_error(:nif_not_loaded)

  def encode_state_vector_from_update_v1_dirty(_update),
    do: :erlang.nif_error(:nif_not_loaded)

  def encode_state_vector_from_update_v2(_update), do: :erlang.nif_error(:nif_not_loaded)

  def encode_state_vector_from_update_v2_dirty(_update),
    do: :erlang.nif_error(:nif_not_loaded)

  def convert_update_format_v1_to_v2(_update), do: :erlang.nif_error(:nif_not_loaded)
  def convert_update_format_v1_to_v2_dirty(_update), do: :erlang.nif_error(:nif_not_loaded)
  def convert_update_format_v2_to_v1(_update), do: :erlang.nif_error(:nif_not_loaded)
  def convert_update_format_v2_to_v1_dirty(_update), do: :erlang.nif_error(:nif_not_loaded)
  def parse_update_meta_v1(_update), do: :erlang.nif_error(:nif_not_loaded)
  def parse_update_meta_v1_dirty(_update), do: :erlang.nif_error(:nif_not_loaded)
  def parse_update_meta_v2(_update), do: :erlang.nif_error(:nif_not_loaded)
  def parse_update_meta_v2_dirty(_update), do: :erlang.nif_error(:nif_not_loaded)
  def decode_state_vector(_state_vector), do: :erlang.nif_error(:nif_not_loaded)
  def decode_state_vector_dirty(_state_vector), do: :erlang.nif_error(:nif_not_loaded)

  def get_pending_update_v1(_doc, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)
  def get_pending_ds_v1(_doc, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)
  def prune_pending_v1(_doc, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)
  def transaction_snapshot(_doc, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)

  def transaction_encode_state_from_snapshot_v1(_doc, _cur_txn, _snapshot),
    do: :erlang.nif_error(:nif_not_loaded)

  def transaction_encode_state_from_snapshot_v2(_doc, _cur_txn, _snapshot),
    do: :erlang.nif_error(:nif_not_loaded)

  def snapshot_decode_v1(_bytes), do: :erlang.nif_error(:nif_not_loaded)
  def snapshot_decode_v2(_bytes), do: :erlang.nif_error(:nif_not_loaded)
  def snapshot_encode_v1(_reference), do: :erlang.nif_error(:nif_not_loaded)
  def snapshot_encode_v2(_reference), do: :erlang.nif_error(:nif_not_loaded)

  def transaction_json_path_all(_doc, _cur_txn, _path),
    do: :erlang.nif_error(:nif_not_loaded)

  def sync_message_decode_v1(_message), do: :erlang.nif_error(:nif_not_loaded)
  def sync_message_encode_v1(_message), do: :erlang.nif_error(:nif_not_loaded)
  def sync_messages_encode_v1(_messages), do: :erlang.nif_error(:nif_not_loaded)

  def sync_step1_replies_encode_v1(_diff, _state_vector, _awareness_update),
    do: :erlang.nif_error(:nif_not_loaded)

  def awareness_message_encode_v1(_update), do: :erlang.nif_error(:nif_not_loaded)

  def encode_sync_step1_response_v1(_doc, _current_txn, _sv_payload, _awareness, _item_limit),
    do: :erlang.nif_error(:nif_not_loaded)

  def encode_sync_step1_response_v1_dirty(_doc, _current_txn, _sv_payload, _awareness),
    do: :erlang.nif_error(:nif_not_loaded)

  def encode_awareness_reply_v1(_awareness), do: :erlang.nif_error(:nif_not_loaded)

  def apply_sync_update_payload_v1(_doc, _cur_txn, _payload),
    do: :erlang.nif_error(:nif_not_loaded)

  def apply_sync_update_payload_v1_dirty(_doc, _cur_txn, _payload),
    do: :erlang.nif_error(:nif_not_loaded)

  def sync_message_decode_v2(_message), do: :erlang.nif_error(:nif_not_loaded)
  def sync_message_encode_v2(_message), do: :erlang.nif_error(:nif_not_loaded)

  def awareness_new(_doc), do: :erlang.nif_error(:nif_not_loaded)
  def awareness_client_id(_awareness), do: :erlang.nif_error(:nif_not_loaded)
  def awareness_get_client_ids(_awareness), do: :erlang.nif_error(:nif_not_loaded)
  def awareness_get_states(_awareness), do: :erlang.nif_error(:nif_not_loaded)

  def awareness_get_local_state(_awareness), do: :erlang.nif_error(:nif_not_loaded)
  def awareness_set_local_state(_awareness, _map), do: :erlang.nif_error(:nif_not_loaded)
  def awareness_clean_local_state(_awareness), do: :erlang.nif_error(:nif_not_loaded)

  def awareness_monitor_update(_awareness, _pid, _metadata),
    do: :erlang.nif_error(:nif_not_loaded)

  def awareness_monitor_change(_awareness, _pid, _metadata),
    do: :erlang.nif_error(:nif_not_loaded)

  def awareness_monitor_sink(_awareness, _sink, _update, _change),
    do: :erlang.nif_error(:nif_not_loaded)

  def event_sink_new(), do: :erlang.nif_error(:nif_not_loaded)
  def event_sink_take(_sink), do: :erlang.nif_error(:nif_not_loaded)

  def awareness_encode_update_v1(_awareness, _clients), do: :erlang.nif_error(:nif_not_loaded)

  def awareness_apply_update_v1(_awareness, _update, _origin),
    do: :erlang.nif_error(:nif_not_loaded)

  def awareness_remove_states(_awareness, _clients), do: :erlang.nif_error(:nif_not_loaded)

  def undo_manager_new(_doc, _scope), do: :erlang.nif_error(:nif_not_loaded)

  def undo_manager_new_with_options(_doc, _scope, _options),
    do: :erlang.nif_error(:nif_not_loaded)

  def undo_manager_include_origin(_undo_manager, _origin), do: :erlang.nif_error(:nif_not_loaded)
  def undo_manager_undo(_undo_manager), do: :erlang.nif_error(:nif_not_loaded)
  def undo_manager_redo(_undo_manager), do: :erlang.nif_error(:nif_not_loaded)
  def undo_manager_can_undo(_undo_manager), do: :erlang.nif_error(:nif_not_loaded)
  def undo_manager_can_redo(_undo_manager), do: :erlang.nif_error(:nif_not_loaded)
  def undo_manager_expand_scope(_undo_manager, _scope), do: :erlang.nif_error(:nif_not_loaded)
  def undo_manager_exclude_origin(_undo_manager, _origin), do: :erlang.nif_error(:nif_not_loaded)
  def undo_manager_stop_capturing(_undo_manager), do: :erlang.nif_error(:nif_not_loaded)
  def undo_manager_clear(_undo_manager), do: :erlang.nif_error(:nif_not_loaded)

  def undo_manager_observe(_undo_manager, _pid, _ref, _metadata),
    do: :erlang.nif_error(:nif_not_loaded)

  def undo_manager_undo_stack_size(_undo_manager), do: :erlang.nif_error(:nif_not_loaded)
  def undo_manager_redo_stack_size(_undo_manager), do: :erlang.nif_error(:nif_not_loaded)
  def undo_manager_get_meta(_undo_manager, _item), do: :erlang.nif_error(:nif_not_loaded)
  def undo_manager_put_meta(_undo_manager, _item, _meta), do: :erlang.nif_error(:nif_not_loaded)

  def weak_string(_weak, _cur_txn), do: :erlang.nif_error(:nif_not_loaded)

  def weak_unquote(_weak, _cur_txn),
    do: :erlang.nif_error(:nif_not_loaded)

  def weak_deref(_weak, _cur_txn),
    do: :erlang.nif_error(:nif_not_loaded)

  def weak_as_prelim(_weak, _cur_txn),
    do: :erlang.nif_error(:nif_not_loaded)

  def normalize_number(_number),
    do: :erlang.nif_error(:nif_not_loaded)
end
