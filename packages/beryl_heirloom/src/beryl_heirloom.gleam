
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/option.{type Option}
import gleam/result

pub type Table(key, value)

pub type TableType {
  Set
  OrderedSet
  Bag
  DuplicateBag
}

pub type Access {
  Private
  Protected
  Public
}

pub type Heir(data) {
  NoHeir
  Heir(
    process: process.Pid,
    data: data,
  )
}

pub type Transfer(key, value, data) {
  Transfer(
    table: Table(key, value),
    previous_owner: process.Pid,
    data: data,
  )
}

pub opaque type Builder(heir_data) {
  Builder(
    name: String,
    table_type: TableType,
    access: Access,
    named_table: Bool,
    read_concurrency: Bool,
    write_concurrency: Bool,
    heir: Heir(heir_data),
  )
}

pub type CreateError {
  TableAlreadyExists
  InvalidName
  InvalidHeir
  InvalidOptions
}

pub type TableError {
  TableDoesNotExist
  AccessDenied
}

pub type OwnershipError {
  OwnershipTableDoesNotExist
  NotOwner
  InvalidOwnershipHeir
  RecipientNotAlive
  RecipientNotLocal
  RecipientIsOwner
}

pub type TransferDecodeError {
  InvalidTransferMessage
  InvalidTable
  InvalidPreviousOwner
  InvalidHeirData(List(decode.DecodeError))
}

pub fn new(name: String, table_type: TableType) -> Builder(Nil) {
  Builder(
    name: name,
    table_type: table_type,
    access: Protected,
    named_table: False,
    read_concurrency: False,
    write_concurrency: False,
    heir: NoHeir,
  )
}

pub fn with_access(builder: Builder(data), access: Access) -> Builder(data) {
  Builder(..builder, access: access)
}

pub fn with_named_table(builder: Builder(data)) -> Builder(data) {
  Builder(..builder, named_table: True)
}

pub fn with_read_concurrency(
  builder: Builder(data),
  enabled: Bool,
) -> Builder(data) {
  Builder(..builder, read_concurrency: enabled)
}

pub fn with_write_concurrency(
  builder: Builder(data),
  enabled: Bool,
) -> Builder(data) {
  Builder(..builder, write_concurrency: enabled)
}

pub fn with_heir(
  builder: Builder(previous_data),
  process: process.Pid,
  data: heir_data,
) -> Builder(heir_data) {
  Builder(
    name: builder.name,
    table_type: builder.table_type,
    access: builder.access,
    named_table: builder.named_table,
    read_concurrency: builder.read_concurrency,
    write_concurrency: builder.write_concurrency,
    heir: Heir(process:, data:),
  )
}

pub fn without_heir(builder: Builder(previous_data)) -> Builder(Nil) {
  Builder(
    name: builder.name,
    table_type: builder.table_type,
    access: builder.access,
    named_table: builder.named_table,
    read_concurrency: builder.read_concurrency,
    write_concurrency: builder.write_concurrency,
    heir: NoHeir,
  )
}

pub fn create(
  builder: Builder(heir_data),
) -> Result(Table(key, value), CreateError) {
  create_ffi(
    builder.name,
    builder.table_type,
    builder.access,
    builder.named_table,
    builder.read_concurrency,
    builder.write_concurrency,
    builder.heir,
  )
}

@external(erlang, "beryl_heirloom_ffi", "create")
fn create_ffi(
  name: String,
  table_type: TableType,
  access: Access,
  named_table: Bool,
  read_concurrency: Bool,
  write_concurrency: Bool,
  heir: Heir(data),
) -> Result(Table(key, value), CreateError)

@external(erlang, "beryl_heirloom_ffi", "insert")
pub fn insert(
  table: Table(key, value),
  key: key,
  value: value,
) -> Result(Nil, TableError)

@external(erlang, "beryl_heirloom_ffi", "lookup")
pub fn lookup(
  table: Table(key, value),
  key: key,
) -> Result(Option(value), TableError)

@external(erlang, "beryl_heirloom_ffi", "delete")
pub fn delete(table: Table(key, value)) -> Result(Nil, TableError)

@external(erlang, "beryl_heirloom_ffi", "exists")
pub fn exists(table: Table(key, value)) -> Bool

@external(erlang, "beryl_heirloom_ffi", "owner")
pub fn owner(table: Table(key, value)) -> Result(process.Pid, TableError)

@external(erlang, "beryl_heirloom_ffi", "heir")
pub fn heir(table: Table(key, value)) -> Result(Option(process.Pid), TableError)

@external(erlang, "beryl_heirloom_ffi", "set_heir")
pub fn set_heir(
  table: Table(key, value),
  process: process.Pid,
  data: heir_data,
) -> Result(Nil, OwnershipError)

@external(erlang, "beryl_heirloom_ffi", "clear_heir")
pub fn clear_heir(table: Table(key, value)) -> Result(Nil, OwnershipError)

@external(erlang, "beryl_heirloom_ffi", "give_away")
pub fn give_away(
  table: Table(key, value),
  to process: process.Pid,
  data data: gift_data,
) -> Result(Nil, OwnershipError)

pub fn select_transfers(
  selector: process.Selector(message),
  data_decoder: decode.Decoder(data),
  mapping: fn(Result(Transfer(key, value, data), TransferDecodeError)) ->
    message,
) -> process.Selector(message) {
  process.select_record(selector, atom.create("ETS-TRANSFER"), 3, fn(raw) {
    let transfer = case validate_transfer(raw) {
      Error(error) -> Error(error)
      Ok(#(table, previous_owner, raw_data)) ->
        decode.run(raw_data, data_decoder)
        |> result.map(fn(data) {
          Transfer(table: table, previous_owner: previous_owner, data: data)
        })
        |> result.map_error(InvalidHeirData)
    }
    mapping(transfer)
  })
}

@external(erlang, "beryl_heirloom_ffi", "validate_transfer")
fn validate_transfer(
  message: decode.Dynamic,
) -> Result(
  #(Table(key, value), process.Pid, decode.Dynamic),
  TransferDecodeError,
)
