
import gleam/bit_array
import gleam/crypto

pub fn new_secret() -> BitArray {
  crypto.strong_random_bytes(32)
}

pub fn sign_tenant(tenant: String, secret: BitArray) -> String {
  crypto.sign_message(bit_array.from_string(tenant), secret, crypto.Sha256)
}

pub fn verify_tenant(
  token: String,
  expected_tenant: String,
  secret: BitArray,
) -> Result(Nil, Nil) {
  case crypto.verify_signed_message(token, secret) {
    Error(Nil) -> Error(Nil)
    Ok(claimed_bits) ->
      case bit_array.to_string(claimed_bits) {
        Error(Nil) -> Error(Nil)
        Ok(claimed_tenant) ->
          // Constant-time string compare via the underlying bit-arrays so
          // tenant-name length isn't leaked through timing.
          case
            crypto.secure_compare(
              bit_array.from_string(claimed_tenant),
              bit_array.from_string(expected_tenant),
            )
          {
            True -> Ok(Nil)
            False -> Error(Nil)
          }
      }
  }
}
