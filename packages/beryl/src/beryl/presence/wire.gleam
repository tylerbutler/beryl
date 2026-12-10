//// Phoenix wire JSON encoders for presence state snapshots and diffs.
////
//// Formats presence entries as `{"<key>": {"metas": [...]}}`, matching the
//// payload shape expected by Phoenix Presence JavaScript and native clients
//// for `presence_state` and `presence_diff` events.

import beryl/presence.{type Diff, type PresenceEntry}
import gleam/dict.{type Dict}
import gleam/json
import gleam/list
import gleam/result

/// Encodes the joins and leaves for `topic` in `diff` as a Phoenix
/// `presence_diff` JSON object:
/// `{"joins": {key: {"metas": [...]}}, "leaves": {key: {"metas": [...]}}}`.
pub fn encode_diff(diff: Diff, topic: String) -> json.Json {
  json.object([
    #("joins", encode_entries(presence.diff_joins(diff, topic))),
    #("leaves", encode_entries(presence.diff_leaves(diff, topic))),
  ])
}

/// Encodes a list of `PresenceEntry` values as a Phoenix `presence_state` JSON
/// object: `{key: {"metas": [...]}}`.
///
/// Entries sharing a `key` are grouped into that key's `"metas"` array in
/// input order.
pub fn encode_state(entries: List(PresenceEntry)) -> json.Json {
  encode_entries(entries)
}

fn encode_entries(entries: List(PresenceEntry)) -> json.Json {
  entries
  |> group_metas_by_key
  |> dict.to_list
  |> list.map(fn(entry) {
    let #(key, metas) = entry
    #(
      key,
      json.object([
        #("metas", json.preprocessed_array(list.reverse(metas))),
      ]),
    )
  })
  |> json.object
}

fn group_metas_by_key(
  entries: List(PresenceEntry),
) -> Dict(String, List(json.Json)) {
  list.fold(entries, dict.new(), fn(grouped, entry) {
    let existing =
      dict.get(grouped, entry.key)
      |> result.unwrap([])
    dict.insert(grouped, entry.key, [entry.metadata, ..existing])
  })
}
