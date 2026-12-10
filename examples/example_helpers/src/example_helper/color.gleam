
import gleam/int
import gleam/list
import gleam/string

pub fn pastel_for(seed: String) -> String {
  let hue = charcode_sum(seed) % 360
  "hsl(" <> int.to_string(hue) <> ", 70%, 65%)"
}

fn charcode_sum(value: String) -> Int {
  value
  |> string.to_utf_codepoints
  |> list.fold(0, fn(accumulator, codepoint) {
    accumulator + string.utf_codepoint_to_int(codepoint)
  })
}
