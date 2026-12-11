import envoy
import load_test/ewe_server
import load_test/mist_server

pub fn main() -> Nil {
  case envoy.get("SERVER") {
    Error(_) | Ok("ewe") -> ewe_server.main()
    Ok(_) -> mist_server.main()
  }
}
