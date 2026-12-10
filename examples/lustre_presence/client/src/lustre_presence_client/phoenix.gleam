import gleam/dynamic.{type Dynamic}
import gleam/json.{type Json}

pub type Socket

pub type Channel

pub type Push

pub type Subscription

@external(javascript, "./phoenix_ffi.mjs", "newSocket")
pub fn new_socket(url: String) -> Socket

@external(javascript, "./phoenix_ffi.mjs", "connect")
pub fn connect(socket: Socket) -> Nil

@external(javascript, "./phoenix_ffi.mjs", "disconnect")
pub fn disconnect(socket: Socket) -> Nil

@external(javascript, "./phoenix_ffi.mjs", "onOpen")
pub fn on_open(socket: Socket, callback: fn() -> Nil) -> Subscription

@external(javascript, "./phoenix_ffi.mjs", "onClose")
pub fn on_close(socket: Socket, callback: fn() -> Nil) -> Subscription

@external(javascript, "./phoenix_ffi.mjs", "onError")
pub fn on_error(socket: Socket, callback: fn() -> Nil) -> Subscription

@external(javascript, "./phoenix_ffi.mjs", "channel")
pub fn channel(socket: Socket, topic: String, params: Json) -> Channel

@external(javascript, "./phoenix_ffi.mjs", "join")
pub fn join(channel: Channel) -> Push

@external(javascript, "./phoenix_ffi.mjs", "leave")
pub fn leave(channel: Channel) -> Push

@external(javascript, "./phoenix_ffi.mjs", "onMessage")
pub fn on_message(
  channel: Channel,
  event: String,
  callback: fn(Dynamic) -> Nil,
) -> Subscription

@external(javascript, "./phoenix_ffi.mjs", "onChannelClose")
pub fn on_channel_close(channel: Channel, callback: fn() -> Nil) -> Subscription

@external(javascript, "./phoenix_ffi.mjs", "onChannelError")
pub fn on_channel_error(channel: Channel, callback: fn() -> Nil) -> Subscription

@external(javascript, "./phoenix_ffi.mjs", "push")
pub fn push(channel: Channel, event: String, payload: Json) -> Push

@external(javascript, "./phoenix_ffi.mjs", "receiveOk")
pub fn receive_ok(push: Push, callback: fn(Dynamic) -> Nil) -> Nil

@external(javascript, "./phoenix_ffi.mjs", "receiveError")
pub fn receive_error(push: Push, callback: fn(Dynamic) -> Nil) -> Nil

@external(javascript, "./phoenix_ffi.mjs", "receiveTimeout")
pub fn receive_timeout(push: Push, callback: fn() -> Nil) -> Nil

@external(javascript, "./phoenix_ffi.mjs", "unsubscribe")
pub fn unsubscribe(subscription: Subscription) -> Nil

@external(javascript, "./phoenix_ffi.mjs", "onPageHide")
pub fn on_page_hide(callback: fn() -> Nil) -> Subscription
