//// Typed ETS tables, heirs, and ownership transfers for the Erlang runtime.
////
//// Each `Table(key, value)` handle stores the exact opaque ETS table
//// identifier (TID), even when the table also registers a global name. A stale
//// handle cannot access a replacement table created later under the same name.
////
//// Tables start with restricted access during setup until the TID is captured
//// and concurrency flags apply. Requested access and heir configuration then
//// apply in one atomic `ets:setopts` update so external processes cannot write
//// to a table before setup finishes.
////
//// Use `new` and the `with_*` builders to configure a table, `create` to start
//// it, `set_heir` or `give_away` to transfer ownership, and `select_transfers`
//// to receive validated `ETS-TRANSFER` messages in a process selector.
////
//// ## Examples
////
//// Creating a table, writing an entry, and reading it back:
////
//// ```gleam
//// import beryl_heirloom
////
//// let assert Ok(table) =
////   beryl_heirloom.new("session_cache", beryl_heirloom.Set)
////   |> beryl_heirloom.with_access(beryl_heirloom.Protected)
////   |> beryl_heirloom.with_read_concurrency(True)
////   |> beryl_heirloom.create()
////
//// let assert Ok(Nil) = beryl_heirloom.insert(table, "user:1", "alice")
//// let assert Ok(_value) = beryl_heirloom.lookup(table, "user:1")
//// let assert Ok(Nil) = beryl_heirloom.delete(table)
//// ```
////
//// Receiving a transferred table in a process selector:
////
//// ```gleam
//// import beryl_heirloom
//// import gleam/dynamic/decode
//// import gleam/erlang/process
////
//// let selector =
////   process.new_selector()
////   |> beryl_heirloom.select_transfers(decode.string, fn(transfer) { transfer })
////
//// let _received = process.selector_receive(selector, 1000)
//// ```

import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/option.{type Option}
import gleam/result

/// A typed handle to a specific ETS table instance.
///
/// The handle refers to the underlying opaque ETS table identifier rather than
/// a registered table name, so operations fail with `TableDoesNotExist` after
/// the instance is deleted even if a new table reuses the same name.
pub type Table(key, value)

/// Storage semantics for keys and values in an ETS table.
pub type TableType {
  /// Stores at most one entry per key with unordered hash lookup.
  Set
  /// Keep one key/value pair per key in term order; numerically equal keys match.
  OrderedSet
  /// Allows multiple distinct `{key, value}` entries under the same key.
  Bag
  /// Keep multiple key/value pairs for each key, including identical duplicates.
  DuplicateBag
}

/// Process visibility and write permissions for an ETS table.
pub type Access {
  /// Only the owner process can read and write entries.
  Private
  /// Only the owner process can write entries; all local processes can read.
  Protected
  /// All local processes can read and write entries.
  ///
  /// Deleting the table and changing ownership still require the owner process.
  Public
}

/// The process that inherits a table when its owner exits.
pub type Heir(data) {
  /// Deletes the table when the owner process exits.
  NoHeir
  /// Transfer ownership to a live local process when the owner exits.
  Heir(
    /// Live local process that inherits the table on owner exit.
    process: process.Pid,
    /// The gift delivered with the ownership-transfer message.
    data: data,
  )
}

/// A validated ETS table ownership transfer received by the new owner.
pub type Transfer(key, value, data) {
  /// A validated transfer to the receiving process.
  Transfer(
    /// The transferred table instance, now owned by the receiving process.
    table: Table(key, value),
    /// The process that owned the table before the transfer.
    previous_owner: process.Pid,
    /// Decoded heir or gift payload supplied by the previous owner.
    data: data,
  )
}

/// Configuration builder for creating an ETS table.
///
/// The type parameter tracks the heir payload type attached with `with_heir`.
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

/// Errors returned when creating an ETS table fails.
pub type CreateError {
  /// A named table with the requested name already exists on this node.
  TableAlreadyExists
  /// The table name is not valid UTF-8 or exceeds 255 Unicode code points.
  InvalidName
  /// The configured heir is not a live local process or ETS rejected it.
  InvalidHeir
  /// ETS rejected the table options during creation or setup.
  InvalidOptions
}

/// Errors returned by table read, write, query, and delete operations.
pub type TableError {
  /// The referenced table instance no longer exists.
  TableDoesNotExist
  /// The calling process lacks permission for the operation.
  ///
  /// For `delete`, every process other than the current owner receives
  /// `AccessDenied`, even on a `Public` table.
  AccessDenied
}

/// Errors returned by ownership transfer and heir update operations.
pub type OwnershipError {
  /// The referenced table instance no longer exists.
  OwnershipTableDoesNotExist
  /// The calling process does not own the table.
  NotOwner
  /// The requested heir is not a live local process or ETS rejected it.
  InvalidOwnershipHeir
  /// The recipient is not alive, including an exit before the transfer completes.
  RecipientNotAlive
  /// The `give_away` recipient runs on a remote BEAM node.
  RecipientNotLocal
  /// The `give_away` recipient is already the current owner process.
  RecipientIsOwner
}

/// Errors returned when decoding an `ETS-TRANSFER` message in `select_transfers`.
pub type TransferDecodeError {
  /// The selected message did not match the `ETS-TRANSFER` record layout.
  InvalidTransferMessage
  /// The transferred table is missing, untagged by name, spoofed, or not
  /// currently owned by the receiving process.
  InvalidTable
  /// The previous-owner field in the transfer message is not a process ID.
  InvalidPreviousOwner
  /// The supplied decoder rejected the transfer gift; retains its field errors.
  InvalidHeirData(List(decode.DecodeError))
}

/// Creates a table builder with default options.
///
/// Defaults to `Protected` access, unnamed table mode (no atom interned for
/// `name`), `read_concurrency` disabled, `write_concurrency` disabled, and
/// `NoHeir`.
///
/// `name` is validated as a UTF-8 string of at most 255 code points during
/// `create`, even when the table remains unnamed.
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

/// Sets the process access level (`Private`, `Protected`, or `Public`).
pub fn with_access(builder: Builder(data), access: Access) -> Builder(data) {
  Builder(..builder, access: access)
}

/// Registers the table under its configured name in the local ETS registry.
///
/// Named tables intern `name` as an Erlang atom during `create` and fail with
/// `TableAlreadyExists` if another live table uses the same name. The returned
/// `Table` handle still tracks the opaque table identifier.
pub fn with_named_table(builder: Builder(data)) -> Builder(data) {
  Builder(..builder, named_table: True)
}

/// Enables or disables the ETS `read_concurrency` tuning option.
pub fn with_read_concurrency(
  builder: Builder(data),
  enabled: Bool,
) -> Builder(data) {
  Builder(..builder, read_concurrency: enabled)
}

/// Enables or disables the ETS `write_concurrency` tuning option.
pub fn with_write_concurrency(
  builder: Builder(data),
  enabled: Bool,
) -> Builder(data) {
  Builder(..builder, write_concurrency: enabled)
}

/// Configures an heir process and payload to inherit the table if the owner
/// process exits.
///
/// `process` must be a live process on the local node when `create` runs.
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

/// Clears any heir previously attached to the builder.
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

/// Inserts a `{key, value}` entry into the table.
///
/// For `Set` and `OrderedSet` tables, this replaces any existing value stored
/// under `key`. Returns `Error(TableDoesNotExist)` if the table was deleted or
/// `Error(AccessDenied)` if the calling process cannot write to it.
@external(erlang, "beryl_heirloom_ffi", "insert")
pub fn insert(
  table: Table(key, value),
  key: key,
  value: value,
) -> Result(Nil, TableError)

/// Looks up `key` in the table.
///
/// Returns `Ok(None)` when no entry matches `key` and `Ok(Some(value))` for
/// the first matching entry. For `Bag` and `DuplicateBag` tables with multiple
/// values under `key`, only the first entry returned by `ets:lookup/2` is
/// returned.
@external(erlang, "beryl_heirloom_ffi", "lookup")
pub fn lookup(
  table: Table(key, value),
  key: key,
) -> Result(Option(value), TableError)

/// Deletes the table instance.
///
/// Only the current owner process can delete a table. Non-owners receive
/// `Error(AccessDenied)`, even on `Public` tables.
@external(erlang, "beryl_heirloom_ffi", "delete")
pub fn delete(table: Table(key, value)) -> Result(Nil, TableError)

/// Returns `True` if the table instance still exists on the local node.
@external(erlang, "beryl_heirloom_ffi", "exists")
pub fn exists(table: Table(key, value)) -> Bool

/// Returns the process ID of the table's current owner.
@external(erlang, "beryl_heirloom_ffi", "owner")
pub fn owner(table: Table(key, value)) -> Result(process.Pid, TableError)

/// Returns the configured heir process ID, or `Ok(None)` when no heir is set.
@external(erlang, "beryl_heirloom_ffi", "heir")
pub fn heir(table: Table(key, value)) -> Result(Option(process.Pid), TableError)

/// Replaces or sets the table's heir process and transfer payload.
///
/// The caller must own `table`, and `process` must be a live process on the
/// local node.
@external(erlang, "beryl_heirloom_ffi", "set_heir")
pub fn set_heir(
  table: Table(key, value),
  process: process.Pid,
  data: heir_data,
) -> Result(Nil, OwnershipError)

/// Removes any heir configured on the table.
///
/// The caller must own `table`.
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
