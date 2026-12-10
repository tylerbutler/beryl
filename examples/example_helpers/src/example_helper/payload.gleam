
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json.{type Json}
import gleam/result

pub fn string_field(
  payload: Dynamic,
  field_name: String,
) -> Result(String, Nil) {
  decode.run(payload, decode.at([field_name], decode.string))
  |> result.replace_error(Nil)
}

pub fn string_or(
  payload: Dynamic,
  field_name: String,
  default: String,
) -> String {
  result.unwrap(string_field(payload, field_name), default)
}

pub fn float_field(payload: Dynamic, field_name: String) -> Result(Float, Nil) {
  let number =
    decode.one_of(decode.float, or: [decode.int |> decode.map(int.to_float)])
  decode.run(payload, decode.at([field_name], number))
  |> result.replace_error(Nil)
}

pub fn json_number_or_zero(payload: Dynamic, field_name: String) -> Json {
  let number =
    decode.one_of(decode.float |> decode.map(json.float), or: [
      decode.int |> decode.map(json.int),
    ])
  decode.run(payload, decode.at([field_name], number))
  |> result.unwrap(json.float(0.0))
}
