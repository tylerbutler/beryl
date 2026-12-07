//// Typed ETS tables, heirs, and ownership transfers.

import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/option.{type Option}
import gleam/result

/// An ETS table whose key and value types are tracked by Gleam.
///
/// ETS does not validate these types at runtime.
pub type Table(key, value)

/// The ETS table type.
pub type TableType {
  /// Keep one key/value pair per key, using exact key equality.
  Set
  /// Keep one key/value pair per key in term order; numerically equal keys match.
  OrderedSet
  /// Keep distinct key/value pairs for each key, without identical duplicates.
  Bag
  /// Keep multiple key/value pairs for each key, including identical duplicates.
  DuplicateBag
}

/// The ETS table access level.
pub type Access {
  /// Only the owner can read or write table contents.
  Private
  /// Any local process can read contents; only the owner can write.
  Protected
  /// Any local process can read or write contents; only the owner can delete the table.
  Public
}

/// The process that inherits a table when its owner exits.
pub type Heir(data) {
  /// Delete the table when its owner exits.
  NoHeir
  /// Transfer ownership to a live local process when the owner exits.
  Heir(
    /// The process to receive ownership.
    process: process.Pid,
    /// The gift delivered with the ownership-transfer message.
    data: data,
  )
}

/// An ETS ownership transfer.
pub type Transfer(key, value, data) {
  /// A validated transfer to the receiving process.
  Transfer(
    /// The exact table instance now owned by the receiving process.
    table: Table(key, value),
    /// The process that owned the table before the transfer.
    previous_owner: process.Pid,
    /// The decoded heir data or explicit `give_away` gift.
    data: data,
  )
}

/// Options used to create a table.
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

/// An error returned while creating a table.
pub type CreateError {
  /// Another table already uses the requested registered name.
  TableAlreadyExists
  /// The name is invalid UTF-8 or exceeds 255 Unicode code points.
  InvalidName
  /// The configured heir is not a live local process or ETS rejected it.
  InvalidHeir
  /// ETS rejected the creation options.
  InvalidOptions
}

/// An error returned while accessing a table.
pub type TableError {
  /// The table instance no longer exists.
  TableDoesNotExist
  /// The caller lacks the access or ownership required by this operation.
  AccessDenied
}

/// An error returned while changing table ownership.
pub type OwnershipError {
  /// The table instance no longer exists.
  OwnershipTableDoesNotExist
  /// The caller does not own the table.
  NotOwner
  /// The requested heir is not a live local process or ETS rejected it.
  InvalidOwnershipHeir
  /// The recipient is not alive, including an exit before the transfer completes.
  RecipientNotAlive
  /// The recipient belongs to another BEAM node.
  RecipientNotLocal
  /// The recipient already owns the table.
  RecipientIsOwner
}

/// An error returned while decoding an `ETS-TRANSFER` message.
pub type TransferDecodeError {
  /// The message does not have the native `ETS-TRANSFER` shape.
  InvalidTransferMessage
  /// The message cannot identify a live table instance owned by the receiver.
  InvalidTable
  /// The previous-owner field is not a process identifier.
  InvalidPreviousOwner
  /// The supplied decoder rejected the transfer gift; retains its field errors.
  InvalidHeirData(List(decode.DecodeError))
}

/// Start a table builder with protected access and no heir.
///
/// Tables are unnamed by default. Creation validates the label without
/// converting it to an atom.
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

/// Set the table access level.
pub fn with_access(builder: Builder(data), access: Access) -> Builder(data) {
  Builder(..builder, access: access)
}

/// Register the table under its configured name.
///
/// Creation converts the name to a permanent VM atom. Use a fixed, finite set
/// of names; do not derive names from requests or job identifiers.
pub fn with_named_table(builder: Builder(data)) -> Builder(data) {
  Builder(..builder, named_table: True)
}

/// Enable or disable ETS read concurrency optimization.
pub fn with_read_concurrency(
  builder: Builder(data),
  enabled: Bool,
) -> Builder(data) {
  Builder(..builder, read_concurrency: enabled)
}

/// Enable or disable ETS write concurrency optimization.
pub fn with_write_concurrency(
  builder: Builder(data),
  enabled: Bool,
) -> Builder(data) {
  Builder(..builder, write_concurrency: enabled)
}

/// Configure a live local process as the table heir.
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

/// Remove the configured heir.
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

/// Create an ETS table owned by the calling process.
///
/// Invalid UTF-8 or names longer than 255 Unicode code points return
/// `InvalidName`, for both named and unnamed tables.
///
/// Unnamed tables use the fixed atom `beryl_heirloom` for native
/// `ets:info(Table, name)` metadata, not the configured label. The returned
/// handle identifies the table instance.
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

/// Insert or replace a key and value.
@external(erlang, "beryl_heirloom_ffi", "insert")
pub fn insert(
  table: Table(key, value),
  key: key,
  value: value,
) -> Result(Nil, TableError)

/// Look up one value for a key.
///
/// Set tables contain at most one value. Bag tables return the first value
/// reported by ETS.
@external(erlang, "beryl_heirloom_ffi", "lookup")
pub fn lookup(
  table: Table(key, value),
  key: key,
) -> Result(Option(value), TableError)

/// Delete a table owned by the calling process.
@external(erlang, "beryl_heirloom_ffi", "delete")
pub fn delete(table: Table(key, value)) -> Result(Nil, TableError)

/// Return whether a table currently exists.
@external(erlang, "beryl_heirloom_ffi", "exists")
pub fn exists(table: Table(key, value)) -> Bool

/// Return the current table owner.
@external(erlang, "beryl_heirloom_ffi", "owner")
pub fn owner(table: Table(key, value)) -> Result(process.Pid, TableError)

/// Return the configured live heir, if present.
@external(erlang, "beryl_heirloom_ffi", "heir")
pub fn heir(table: Table(key, value)) -> Result(Option(process.Pid), TableError)

/// Set the table heir.
///
/// The caller must own the table. The heir must be a live local process.
@external(erlang, "beryl_heirloom_ffi", "set_heir")
pub fn set_heir(
  table: Table(key, value),
  process: process.Pid,
  data: heir_data,
) -> Result(Nil, OwnershipError)

/// Clear the table heir.
///
/// The caller must own the table.
@external(erlang, "beryl_heirloom_ffi", "clear_heir")
pub fn clear_heir(table: Table(key, value)) -> Result(Nil, OwnershipError)

/// Give the table to another live local process.
///
/// The caller must own the table. The recipient observes completion through
/// an `ETS-TRANSFER` message. The configured heir is unchanged.
/// If the recipient exits before ETS transfers ownership, this returns
/// `RecipientNotAlive` and the caller keeps the table.
@external(erlang, "beryl_heirloom_ffi", "give_away")
pub fn give_away(
  table: Table(key, value),
  to process: process.Pid,
  data data: gift_data,
) -> Result(Nil, OwnershipError)

/// Add typed ETS ownership transfers to a process selector.
///
/// Transfers produced by this module carry a private native gift envelope
/// containing the original table identity. The data decoder receives only the
/// original gift. A deleted original table returns `InvalidTable`, even if its
/// name has been reused. The receiving process must still own that exact table
/// when the message is selected, or validation returns `InvalidTable`.
///
/// Untagged native transfers carrying a live TID remain supported. Untagged
/// name-only transfers return `InvalidTable`: a name cannot prove which table
/// instance sent the message. The private envelope tag is reserved.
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
