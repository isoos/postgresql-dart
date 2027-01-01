# Changelog

## 3.9.1

- Fix closing a connection or a pool without TLS after a socket reset: it threw the `SocketException`, or never completed when the connection was opened in another error zone.
- Fix `close(force: true)` never completing over TLS while a write is stuck because the server doesn't read it.
- Throw `ArgumentError` instead of silently truncating out-of-range `int2`/`int4` parameters.
- Fix the statement after `run` (or `Pool.run`) getting the rows of one its callback left running (not awaited, or after `.timeout()`).

## 3.9.0

**Behavior changes:**

- arrays always decode as nullable item type (`List<T?>`), instead of a type depending on whether they hold a `NULL`. Use `as List<int?>` instead of `as List<int>`.
- New `ConnectionClosedException` for closed or lost connections.

**Other changes:**

- Support for the `inet`, `cidr`, `macaddr` and `macaddr8` types (and their arrays) with the new `Inet`, `Cidr` and `MacAddress` classes.
- Fix the pool keeping expired connections open until `maxConnectionCount` was reached.
- A periodic check now also closes connections that expire while idle in an unused pool.

## 3.8.0

- Fix a `date` (or `date[]`) parameter before 2000 with a time of day being stored a day late.
- Fix a negative `numeric` value between -1 and 0 being decoded (on text protocol) without its leading zero (`-.5` instead of `-0.5`).
- Fix a `numeric` parameter in exponent notation failing to encode, including a `double` that prints that way (such as `1e-7` or `1e+21`).
- Decode binary `oid` and `regclass` values as unsigned integers instead of `UndecodedBytes`.
- Fix a simple query with several statements: returns the `Result` of the last statement, with its own `affectedRows`.
- Add `Session.executeAll` to run a query with several statements and get a `Result` for each of them.
- Fix an untyped `double.nan`, `double.infinity` or `double.negativeInfinity` parameter being rejected by the server.
- Fix `infinity` in a `date[]`, `timestamp[]`, `timestamptz[]` or date/timestamp range returning a wrong date or throwing (closing the connection). It now decodes as `UndecodedBytes`, like a single `infinity`.
- Decode binary `numeric[]` as a `List` of exact decimal strings (it was `UndecodedBytes`), and add `Type.numericArray` (`_numeric`) for binding numeric arrays.
- Add `ConnectionSettings.tlsUpgrader` (experimental): a callback that performs the TLS handshake on the channel of the raw socket bytes, e.g. with a native TLS implementation. It is also used for cancel requests.

## 3.7.2

- Faster SCRAM-SHA-256 authentication: the salted password is derived once per connection, with a single `Hmac` object for all iterations.
- Pool: honor a resolved (per-call) `connectTimeout` when acquiring a connection.
- Pool: a new connection's handshake gets the full `connectTimeout` rather than the leftover wait budget.

## 3.7.1

- Fix a leaked socket when the server accepts TLS but never completes the handshake: the TLS upgrade now runs over a `RawSocket` that the driver closes at the `connectTimeout` deadline.
- Fix the server's error being lost when it closes the connection between statements (e.g. `idle_in_transaction_session_timeout` or `pg_terminate_backend`): later calls on that connection now throw that `ServerException` instead of a generic `PgException` (`Connection is closing down`, `connection is not open`).
- Fix pool connection acquisition when `connectTimeout` is exhausted: fail fast instead of disposing a healthy idle connection or opening a new connection with a negative timeout.
- Pool connections are reset less often: whether the session changed is now told from the command tag the server answers with.

## 3.7.0

**Behavior changes:**

- `Pool.execute` throws a `PgException` if the statement leaves a transaction open (e.g. `BEGIN`).
  Any connection returned with an open transaction will be closed instead of reusing it.
- `Connection.run` and `Pool.run` throw a `PgException` if the callback leaves a transaction open; the pool closes that connection.
- `Connection.run` requires an idle connection and holds it like `runTx`: outside calls wait, use of the `Connection` inside the callback throws.
- Outside calls made during a `runTx` now wait instead of throwing.
- `Connection.runTx` reports a call made from inside a `run` or `runTx` callback as a failed `Future` instead of throwing synchronously, like `run`.
- `Connection.runTx` also consults the server-reported transaction status: a transaction in a failed state is rolled back and a `PgException` is thrown.
- `Connection.runTx` requires an idle connection: if a transaction (open or failed) was already started directly on the `Connection` (e.g. `BEGIN`), it throws a `PgException` and leaves that transaction alone.
- The `queryTimeout` setting also covers the wait for the connection: a statement still queued behind a running operation when it expires fails with a `PgException` and is never sent, without affecting the running operation.
- Pool operations now may keep the connection after the callback throws a non-`PgException`, as long as the connection is still open and idle.

**Other changes:**

- Fix a pool race where a caller waiting for a connection could fail with a `StateError` while another caller's connection was being reset on return.
- `Connection.transactionStatus` exposing the transaction state reported by the server.
- Acquiring a pool connection no longer captures a stack trace up front: it is built only when the acquire times out or fails.
- Fix `runTx` refusing a call from work its callback started, once that `runTx` has returned (a 3.5.17 regression, also through a `Pool`). Such a call now waits for the connection like any other. A call made before it returns still fails fast.

## 3.6.0

**Behavior changes:**

- `Sql.named` / `Sql.indexed` now keep SQL comments instead of stripping them. Comments that vary per call make each query text distinct. An unterminated block comment is now reported by the server instead of being silently dropped.
- Extended-query portals are now closed in the execute/sync exchange, avoiding a separate cleanup exchange inside transactions and cleanup errors after queued queries commit or roll back.
- TCP keep-alive is now on by default (OS timings, not for Unix sockets). Configure with `ConnectionSettings.keepAlive` / `PoolSettings.keepAlive` or the URL parameters.
- Pool connections whose session state may have changed are reset with `DISCARD ALL` before reuse.

**Other changes:**

- Add `PoolSettings.idleCheckAfter`: pool connections idle for at least this long are checked with a `SELECT 1` before reuse, and replaced if dead. Disabled by default.
- Fix comments joining adjacent tokens (`SELECT a/*c*/FROM t` was sent as `SELECT aFROM t`) and handle nested block comments.
- Enable TCP_NODELAY on TCP connections before PostgreSQL startup and TLS negotiation when supported.

## 3.5.20

- Fix the package no longer compiling to JavaScript (a 3.5.18 regression).

## 3.5.19

- Add `SessionSettings.ignoreStackTraces` to skip `StackTrace.current` capture on statement execution.
- Fix empty arrays decoding as `List<Object?>` instead of a list of their element type (a 3.5.18 regression).
- Fix a query's timeout cancel request cancelling the next statement that reused the same connection.
- Fix the pool closing a healthy connection after an ordinary (non-fatal) query error instead of reusing it.
- Avoid an extra async hop per server message and per synchronously-encoded query parameter.
- Decode `numeric` values in linear time instead of quadratic for high-precision numbers.

## 3.5.18

- Fix the statement after a failed one sometimes returning no rows.
- Fix `timestamp`/`timestamptz`/`date` `infinity`/`-infinity` decoding: threw, or (binary `date`) silently returned the wrong finite date, instead of degrading gracefully.
- Fix binary multi-dimensional array decode/encode: 2+ dimensional arrays were misread, or couldn't be encoded at all.
- Fix a double-complete crash (and the cleanup it skipped) when a statement's normal completion raced a concurrent connection close.
- Fix a second `Channels[channel]` listener hanging forever instead of erroring when the in-flight `LISTEN` it joined fails; fix a related crash in unsubscribe.
- Fix `runTx` leaving `_activeTransaction` set forever if neither COMMIT nor ROLLBACK ran.
- Fix an unexpected-message error being dropped or overwritten instead of reported to the caller.

## 3.5.17

- Fix `runTx` throwing instead of waiting when called while another transaction is active on the same connection. Only a call from within the transaction's own callback fails fast now.

## 3.5.16

- Fix `DateRange` truncating pre-1970 bounds with a time component to the wrong day.
- Fix the pool reusing an idle connection without checking whether `close()` was already called, and `Statement.dispose()` throwing if called twice.
- Fix `runTx` deadlocking instead of failing fast when called again from within its own callback, and an SSL handshake that times out but succeeds later leaking its socket.
- SASL: compare the SCRAM server signature in constant time, and reject a server that doesn't offer `SCRAM-SHA-256`.
- Fix a malformed message frame with a length `< 4` crashing the parser instead of failing gracefully, and remove a broken, unused `bytesToMessageParser`.
- Fix dollar-quoted strings with a self-overlapping tag sometimes missing their real closing delimiter, and a non-digit name after an indexed-mode marker silently producing malformed SQL instead of an error.
- Fix `tsvector`/`tsquery` throwing instead of degrading gracefully when decoded in text format.
- Use named `TypeOid` constants instead of raw literals in binary array encoders.

## 3.5.15

- Fix the hard-timeout fallback deadlocking the connection.
- Fix the `Sql.indexed` operator-tokenizing bug silently dropping the `:type` annotation.
- Fix `port` query parameter being ignored for comma-separated hosts in connection strings.
- Fix MD5 authentication hashing credentials as UTF-16 instead of UTF-8, breaking non-ASCII passwords.
- Fix list parameters silently mis-encoding `null` elements, and range decoding crashing on an unrecognized flag byte instead of failing gracefully.
- Fix `RelationMessage.typeModifier` and `FieldDescription.typeSize` decoding as unsigned instead of signed, and `TruncateMessage` (now `.options`) being unable to represent combined `CASCADE`/`RESTART IDENTITY` flags.
- Fix a socket leak when the SSL handshake fails (timeout, bad certificate, or the server doesn't support SSL).
- Fix dollar-quoted strings with a lettered tag (e.g. `$body$...$body$`) not being recognized in `Sql.indexed` queries.
- Fix `runTx` discarding the original exception when the rollback it triggers also fails, and add timeouts to the internal commit/rollback and to `cancelPendingStatement()` so a hung server can't deadlock the connection.
- Fix `Pool.close()` potentially missing a connection that was still being created, the pool's `connectTimeout` budget being applied twice, `Pool.prepare()` keeping a broken connection in circulation after a failure, and per-call `onOpen` closures silently defeating connection reuse.
- Fix text-format BC dates/timestamps encoding one year off and being unable to decode at all (`DateTime.parse` doesn't understand Postgres's `BC` suffix).
- Fix a pool connection leak: a connect attempt that timed out kept running in the background, and its socket was never closed if it succeeded afterwards.
- Fix text-format list/array parameters not supporting `DateTime` elements (e.g. an untyped `List<DateTime>` bind parameter), throwing `Could not infer array type` instead of encoding a Postgres array literal.
- Fix `Pool.close()` potentially returning before a connect attempt that timed out (but was still resolving in the background) had actually finished closing.

## 3.5.14

- Fix an opaque `Bad state: StreamSink is closed` crash when the socket closes in the narrow window between connecting and sending the first message (e.g. `StartupMessage`, a bound statement, or a simple query); this now surfaces as a catchable `PgException`.
- Fix `connect()` leaking the socket and its listener when startup (or `onOpen`) fails instead of closing the partially-opened connection.
- Fix `connect()` failures (e.g. wrong password, SSL/auth errors) reporting a stack trace made up of internal frames only; the caller's stack is now attached so the trace points back to the code that called `connect()`/`Connection.open()`.
- Fix the same internal-frames-only stack trace issue for a failed `LISTEN` (`Channels[channel]`): the trace now points back to the code that subscribed to the channel.
- Fix a background `UNLISTEN` (sent when the last listener on a channel cancels) throwing when it raced a concurrent `close()`; this is now treated as a no-op instead of failing whatever cancelled the subscription.
- Fix a one-shot query being split across two transactions: parsing had its own `Sync`-terminated exchange, so a transaction-mode pooler could hand the connection to another client between the parse and the bind (`26000`/`42P05`). Parse, bind and execute now travel in one exchange under the unnamed statement.
- A failed one-shot query no longer sends a redundant `Close` for the unnamed statement it never named; failure and success now cost the same single exchange.
- Fix `port` connection-string query parameter being ignored whenever a host was already present in the URI (e.g. `postgresql://host/db?port=9876`).
- Fix pooled connections being reused across requests with different `typeRegistry` or `securityContext` settings.
- Fix `Channels.notify()` permanently failing after one transient error; a failed attempt to prepare the notify statement is no longer cached.
- Fix a malformed numeric field in a server error message, or a malformed SCRAM iteration count, crashing the connection instead of surfacing as a `PgException`.
- Remove an unconditional `print()` warning for the deprecated `read` type-substitution alias.
- Reduce date/timestamp binary encode and decode overhead by reusing the cached Y2K epoch instead of constructing a new `DateTime` on every call.
- Fix logical replication tuple values arriving undecoded (raw bytes) with `typeOid` always `null`; the live decode path now resolves types and decodes binary columns.
- Fix binary range decoding inferring a bound's byte length from the rest of the buffer instead of validating the explicit length prefix Postgres sends.
- `TypeRegistry.decode()` now returns `FutureOr<Object?>` instead of `Future<Object?>`, avoiding a `Future` allocation per column for the common synchronous codec case; this removes real overhead from the row-decoding hot path.
- Fix `connectTimeout`/`queryTimeout: Duration.zero` (or negative) meaning "wait forever" instead of failing fast; such values are now rejected at settings construction, matching the connection-string parser's existing validation.
- Connecting without a password now fails immediately with a clear `PgException` instead of silently authenticating with an empty one; also fixes a pending-operation error (e.g. this one) escaping as an unhandled exception instead of a catchable connection failure.

## 3.5.13

- Fix socket/listener leaks in `cancelAll()` and `cancelPendingStatement()`, and add a hard timeout fallback so a stuck query can't hang forever even if cancellation fails.
- Fix `Pool.prepare()` hanging when a connection can't be acquired, `Pool.close()` returning before in-use connections finish closing, and pooled connects ignoring time already spent waiting for a slot.
- Fix pooled connections not inheriting `securityContext` from pool-level settings.
- Fix connection-string parsing of bracketed IPv6 hosts, and accept the standard libpq `sslmode=prefer/allow` and `replication=on/off/yes/no/1/0` values.
- Fix `TypedValue(Type.unspecified, ...)` silently discarding a parameter type known from a `:type` annotation or prepared statement.
- Fix `Sql.indexed` mis-tokenizing the `@>`, `<@`, `@?`, `@@` operators as auto-incrementing variables.
- Fix `Severity` parsing to prefer PostgreSQL's non-localized error-severity field.
- Fix logical replication tuple decoding: unknown column type bytes no longer crash the stream, and binary-format columns are no longer mis-decoded as text.
- Fix off-by-one in `DatabaseInfo` column lookup causing a `RangeError` instead of returning `null`.
- Fix `LSN.operator-` performing addition instead of subtraction.
- Fix `Range.flag` misclassifying a valid single-point inclusive range (e.g. `[x,x]`) as empty.
- Fix `numeric` `Infinity`/`-Infinity` values silently decoding as `0`.

## 3.5.12

- Fix `runTx` silently rolling back after `ROLLBACK TO SAVEPOINT` recovery: clear stale `_transactionException` when PostgreSQL confirms a healthy transaction state.
- Fix connection permanently blocked when `BEGIN` fails inside `runTx` (stale `_activeTransaction` state).
- Fix connection left in undefined PostgreSQL state when `ROLLBACK` fails after a transaction error.
- Fix untyped `Uint8List` parameters being encoded as an integer array literal: they are now encoded as a `bytea` hex literal.

## 3.5.11

- Adding `JsonbListView` with `isSqlNull(int index)` method to check if a JSONB array has SQL or JSON null value.
- Fix double-timezone encoding bug.
- Fix statement scope bug.

## 3.5.10

- Supporting `BYTEA[]` built-in type.
- Fix TypedValue parameter propagation.

## 3.5.9

- Supporting multiple hosts in connection strings via comma-separated hosts or multiple `host` query parameters.
- Unix socket connections via `host` query parameter (automatically detected when path contains `/`).
- Supporting `user`/`username`, `password`, `database`, and `port` as query parameters in connection strings (override URL components).

## 3.5.8

- Upgraded SDK constraints and lints.
- New SASL authenticator (reduce dependencies that haven't been updated for a while).
- Supporting more URL-based connection-string parameters (mostly for pool).
- Optimized `StackTrace` capture [#432](https://github.com/isoos/postgresql-dart/pull/432) by [gmpassos](https://github.com/gmpassos).

## 3.5.7.

- Supporting URL-based connection-string specification in `Connection.openFromUrl` and `Pool.withUrl`. (Note: feature and supported settings is considered experimental.)

## 3.5.6

- Accept `null` values as part of the binary List encodings.

## 3.5.5

- Better exception message when SSL is not supported.
- Fix: typo in type specification (`read` -> `real`, also keeping `read` for compatibility).

## 3.5.4

**Warning**: This version fixes the inconsistency of `3.5.3` by:
- `UniqueViolationException` and  `ForeignKeyViolationException` extends `ServerException` instead of `PgException`, and
- they no longer have public constructor (please open an issue if this is something you'd rely on).
- The exception from cancelling the statement is also extends `ServerException` instead of `PgException`.

## 3.5.3

- New typed exceptions: `UniqueViolationException`, `ForeignKeyViolationException`. [#416](https://github.com/isoos/postgresql-dart/pull/416) by [hurrba](https://github.com/hurrba)
- Fix: don't reuse pool connections that are closed/closing. [#417](https://github.com/isoos/postgresql-dart/pull/417) by [davidmartos96](https://github.com/davidmartos96)

## 3.5.2

- Fix: `Pool` connection timeout does not rely on `package:pool`'s timeout, instead uses a separate `Timer`.

## 3.5.1

- Fix: `ARRAY_AGG` (and other arrays) may return `[null]`.

## 3.5.0

- Better exception stacktraces (in some cases) using `package:stack_trace`.
- With that dependency, upgraded minimum SDK to `3.4`.

## 3.4.8

- Fix: Don't ignore de pool resource `close` call when using foce. [#406](https://github.com/isoos/postgresql-dart/pull/406) by [davidmartos96](https://github.com/davidmartos96).

## 3.4.7

- Implemented `Pool.close(force: true)` (using [davidmartos96](https://github.com/davidmartos96)'s [#397](https://github.com/isoos/postgresql-dart/pull/397) as baseline).

## 3.4.6

- Fix: do not close connection after an empty statement.
- Fix: `close(force: true)` does not cause uncaught exception.

## 3.4.5

- `close(force: true)` to indicate intent to force-close pending queries and resources. [#396](https://github.com/isoos/postgresql-dart/pull/396) by [davidmartos96](https://github.com/davidmartos96)
- Fix: multiple message processing overlap bug when SSL mode was `disabled`.

## 3.4.4

- Fix: explicit closing of prepared statement portals in transactions to release table locks. [#393](https://github.com/isoos/postgresql-dart/pull/393)

## 3.4.3

- Fix: prevent hanging state by forwarding protocol-level parsing errors into the message stream.

## 3.4.2

- Fix: When a transaction is rolled back, do not expose the exception on rollback, rather the original exception from the transaction.

## 3.4.1

- Do not allow exceptions escape when closing broken connection. [#384](https://github.com/isoos/postgresql-dart/pull/384) by [pulyaevskiy](https://github.com/pulyaevskiy).

## 3.4.0

- `Connection.info` (through `ConnectionInfo` class) exposes read-only connection-level information,
  e.g. acessing access server-provided parameter status values.
- Support for binary `pgoutput` replication by [wolframm](https://github.com/Wolframm-Activities-OU).
- **Allowing custom type codecs**:
  - `Codec` interface is used for encoding/decoding value by type OIDs or Dart values.
  - `Codec.encode` and `Codec.decode` gets a reference to `CodecContext` which provides
     access to `encoding`, observed runtime parameters and the `TypeRegistry`.
  - `EncoderFn` value converter for generic Dart object -> Postgres-encoded bytes
    (for values where type is not specified).
  - `DatabaseInfo` tracks information about relations and oids (currently limited to `RelationMessage` caching).
- **Timeout-related behaviour changes**, may be breaking in some cases:
  - Preparing/executing a stamement on the main connection while in a `runTx` callback will throw an exception.
  - Setting `timeout` will try to actively cancel the current statement using a new connection.
  - `ServerException` may be transformed into `_PgQueryCancelledException` which is both `PgException` and `TimeoutException` (but no longer `ServerException`).
- **API deprecations**:
  - Deprecated `TupleDataColumn.data`, use `.value` instead (for binary protocol messages).
  - Deprecated some logical replication message parsing method.
  - Removed `@internal`-annotated methods from the public API of `ServerException` and `Severity`.

## 3.3.0

**Removed legacy v2 APIs.** These APIs were meant to be removed in `3.1.0`, but
were kept for a bit longer, as they didn't have any drawback to be around.
However, a planned redesign of the type customization would require to touch the
v2 codebase and it is not worth the effort to keep it much longer.

## 3.2.1

- Added or fixed decoders support for `QueryMode.simple`:
  `double`, `real`, `timestampWithTimezone`, `timestampWithoutTimezone`,
  `date`, `numeric`, `json`, `jsonb` [#338](https://github.com/isoos/postgresql-dart/pull/338) by [pst9354](https://github.com/pst9354).

## 3.2.0

- Support for `tsvector` and `tsquery` types.
- `ResultRow.isSqlNull(int)` returns true if the column's value was SQL `NULL`.
- `TypedValue.isSqlNull` indicates SQL `NULL` (vs. JSON `null`).

## 3.1.2

- `ConnectionSettings.onOpen` callback to initialize a new connection and set
  connection-level variables.

## 3.1.1

- Use ':' (colon) for substitution and cast operator together [#309](https://github.com/isoos/postgresql-dart/pull/309) by [xvrh](https://github.com/xvrh).

## 3.1.0

Added the following PostgreSQL builtin types:
- Geometric types `line`, `lseg`, `path`, `polygon`, `box`, `circle`
- Range types `int4range`, `int8range`, `daterange`, `tsrange`, `tstzrange`
- Time type `time`
- Array types `_int2`, `_date`, `_time`, `_timestamp`, `_timestamptz`, `_uuid`

Huge thanks for [#294](https://github.com/isoos/postgresql-dart/pull/294) by [wolframm](https://github.com/Wolframm-Activities-OU).

## 3.0.8

- Properly react to connection losses by reporting the database connection as
  closed.

## 3.0.7

- Allow cleartext passwords when secure connection is used. ([#283](https://github.com/isoos/postgresql-dart/pull/283) by [simolus3](https://github.com/simolus3))

## 3.0.6

- Allow passing a `SecurityContext` when opening postgres connections.

## 3.0.5

- Support for type `char`/`character`/`bpchar`.

## 3.0.4

- Fix: SSL connection problem handler.

## 3.0.3

- Using const for ConnectionSettings, SessionSettings and PoolSettings classes. ([#267](https://github.com/isoos/postgresql-dart/pull/267) by [Gerrel](https://github.com/Gerrel))
- Parsing of `Sql.indexed` and `Sql.named` happens when the `Connection` starts
  to interpret it. Errors with unknown type names are thrown in this later step.

## 3.0.2

- Fix: Dispose disconnected pool `Connection`s. ([#260](https://github.com/isoos/postgresql-dart/pull/260) by [nehzata](https://github.com/nehzata)).
- Deprecated `ParseMessage` constructor's `types` argument, use `typeOids` instead.
  (As most users don't access this directly, it will be removed in `3.1.0`).

## 3.0.1

- Fix: do not allow `execute` after closing the `Connection`.
- `Session.runTx()` supports rolling back the transaction through `TxSession.rollback()`
  (otherwise any exception has the same effect, but callers need to catch it).
- Supporting more type aliases, including `serial4`, `serial8`, `integer`...
- Deprecated all of v2 API, legacy fallback will be removed in next minor version (`3.1.0`).

## 3.0.0

New features:

- New API (better names and consistency).
- New SQL parsing and configurable query substitutions.
- Integrated connection pooling.
- A somewhat-compatible legacy API support to help migrations (will be removed in `3.1.0`).

### BREAKING CHANGES

The package had a partial rewrite affecting public client API and internal
behaviour, keeping most of the wire protocol handling from the old version.

**Users of this package must rewrite and test their application when upgrading.**

Notable breaking behaviour changes:

  - Simple query protocol allows sending queries to the server without
    awaiting on the result. The new implementation queues these request
    on the client instead.
  - Table name OIDs are not fetched or cached, this information from the
    result schema is absent, also causing `mappedResultsQuery` to be
    removed from the new API.
  - Queries are not cached implicitly, explicit prepared statements can be
    used instead.
  - `interval` values are returned as `Interval` type instead of `Duration`.
  - A newly added `UndecodedBytes` instances are returned when the package does
    not know or has not implemented the appropriate type decoding yet.
    Previously these values were auto-encoded to `String` and if that failed
    the `Uint8List` were used.
  - Types, fields and parameter names may have been renamed to be more
    consistent or more aligned with the Dart naming guides.

### Legacy compatibility layer

`package:postgres/legacy.dart` provides a somewhat backwards-compatible API
via the `PostgreSQLConnection.withV3()` constructor. Many features, including
the ones mentioned above are missing and/or throw `UnimplementedError` when called.

### Migration

  - You may use the legacy compatibility layer to check if your code relies on
    any of the above mentioned feature, rewrite if needed.
  - Start using the new API, incrementally, when possible.
  - For most queries, you may use `Sql.named('SELECT ...')` to keep the default
    name- and `Map`-based query `@variable`` substitution, or you may use the
    raw `$1` version (with 1-based indexes).
  - Always write tests.

If you have any issues with migration or with the new behavior, please open an
issue on the package's GitHub issue tracker or discussions.

### Thanks

The rewrite happened because of many contributions (including code, comments or
criticism) on the new direction and design. I'd like to call out especially to
[simolus3](https://github.com/simolus3) and [osaxma](https://github.com/osaxma),
who helped to push forward.

## 3.0.0-beta.2

*see the latest 3.0.0 (pre)release*

## 3.0.0-beta.1

*see the latest 3.0.0 (pre)release*

## 3.0.0-alpha.1

*see the latest 3.0.0 (pre)release*

## 2.6.3

- Allow `encoding` to be specified for connections. The setting will be used for all connection-related string conversions.
- Allow generic `List` type as substitution values in binary encoding (as long as the inner type matches).
- Refactor: replaced `UTF8BackedString` with generic encoding (not complete).
- Breaking change in `package:postgres/messages.dart`: default constructors made internal, parsing is done with more efficient reader.

## 2.6.2

- Improved (experimental) v3 implementation.
  [#98](https://github.com/isoos/postgresql-dart/pull/98) and
  [#102](https://github.com/isoos/postgresql-dart/pull/102) by [simolus3](https://github.com/simolus3).

## 2.6.1

- Added support for bigInt (int8) arrays. [#41](https://github.com/isoos/postgresql-dart/pull/88) by [schultek](https://github.com/schultek).

## 2.6.0

- Updated to `package:lints`.
- Adding lowerCase values to `AuthenticationScheme`.
- Add new `package:postgres/postgres_v3_experimental.dart` library as a preview.
  It exposes the postgres client under a new API that will replace the current
  one in version `3.0.0` of this package.
  At the moment, the new library is experimental and not fully implemented. Until the
  actual `3.0.0` release, the new APIs might change without a breaking version.

## 2.5.2

- Connecting without a password for non-trusted users throws an exception instead of timing out [#68](https://github.com/isoos/postgresql-dart/pull/68) by [osaxma](https://github.com/osaxma).

## 2.5.1

- Use `substitutionValues` with `useSimpleQueryProtocol` [#62](https://github.com/isoos/postgresql-dart/pull/62) by [osaxma](https://github.com/osaxma)

## 2.5.0

- Added Support for Streaming Replication Protocol which included the following changes:
  - Replication Mode Messages Handling. [#58](https://github.com/isoos/postgresql-dart/pull/58) by [osaxma](https://github.com/osaxma)
  - Add new message types for replication. [#57](https://github.com/isoos/postgresql-dart/pull/57) by [osaxma](https://github.com/osaxma)
  - Add connection configuration for Streaming Replication Protocol. [#56](https://github.com/isoos/postgresql-dart/pull/56) by [osaxma](https://github.com/osaxma)
  - Raise the min sdk version to support enhanced enums. [#55](https://github.com/isoos/postgresql-dart/pull/55) by [osaxma](https://github.com/osaxma)
  - Add LSN type and time conversion to and from ms-since-Y2K. [#53](https://github.com/isoos/postgresql-dart/pull/53) by [osaxma](https://github.com/osaxma)
  - Fix affected rows parsing in CommandCompleteMessage. [#52](https://github.com/isoos/postgresql-dart/pull/52) by [osaxma](https://github.com/osaxma)
  - Introduced new APIs to `PostgreSQLConnection`: `addMessage` to send client messages, `messages` stream to listen to server messages & `useSimpleQueryProtocol` option in `query` method. [#51](https://github.com/isoos/postgresql-dart/pull/51) by [osaxma](https://github.com/osaxma)

## 2.4.6

- Fix crash when manually issuing a transaction statement like `BEGIN` without
  using the high-level transaction APIs. [#47](https://github.com/isoos/postgresql-dart/pull/47) by [simolus3](https://github.com/simolus3).

## 2.4.5

- Added support for boolean arrays. [#41](https://github.com/isoos/postgresql-dart/pull/41) by [slightfoot](https://github.com/slightfoot).

## 2.4.4

- Added support for varchar arrays. [#39](https://github.com/isoos/postgresql-dart/pull/39) by [paschalisp](https://github.com/paschalisp).

## 2.4.3

- Support for clear text passwords using a boolean parameter in connection as 'allowClearTextPassword' to activate / deactivate the feature. [#20](https://github.com/isoos/postgresql-dart/pull/20).

## 2.4.2

- Include original stacktrace when query fails.
  ([#15](https://github.com/isoos/postgresql-dart/pull/15) by [davidmartos96](https://github.com/davidmartos96))

## 2.4.1+2

- Fix error when sending json data with `execute()` [#11](https://github.com/isoos/postgresql-dart/pull/11)

## 2.4.1+1

- Fix error when passing `allowReuse: null` into `query()` [#8](https://github.com/isoos/postgresql-dart/pull/8)

## 2.4.1

- Support for type `interval`, [#10](https://github.com/isoos/postgresql-dart/pull/10).

## 2.4.0

- Support for type `numeric` / `decimal` ([#7](https://github.com/isoos/postgresql-dart/pull/7), [#9](https://github.com/isoos/postgresql-dart/pull/9)).
- Support SASL / SCRAM-SHA-256 Authentication, [#6](https://github.com/isoos/postgresql-dart/pull/6).

## 2.3.2

- Expose `ColumnDescription.typeId`.

## 2.3.1

- Added support for types `varchar`, `point`, `integerArray`, `doubleArray`, `textArray` and `jsonArray`.
  (Thanks to [schultek](https://github.com/schultek), [#3](https://github.com/isoos/postgresql-dart/pull/3))

## 2.3.0

- Finalized null-safe release.

## 2.3.0-null-safety.2

- Fixing query API optional parameters.

## 2.3.0-null-safety.1

- Updated public API to always return non-nullable results.
- **BREAKING CHANGE**: unknown mapped table name is no longer `null`, it is empty string (`''`).

## 2.3.0-null-safety.0

- Migrate to null safety. (Thanks to [j4qfrost](https://github.com/j4qfrost), [#153](https://github.com/stablekernel/postgresql-dart/pull/153)).
- Documentation fix (by [saward](https://github.com/saward)).

## 2.2.0

- Supporting Unix socket connections. (Thanks to [grillbiff](https://github.com/grillbiff),
  [#124](https://github.com/stablekernel/postgresql-dart/pull/124))
- Preparation for custom type converters.
- Added rowsAffected to PostgreSQLResult. (Thanks to [arturaz](https://github.com/arturaz),
  [#143](https://github.com/stablekernel/postgresql-dart/pull/143))

## 2.1.1

- Fix `RuneIterator.current` use, which no longer returns `null` in 2.8 SDK.

## 2.1.0

- Missing substitution value no longer throws `FormatException`.
  [More details in the GitHub issue.](https://github.com/stablekernel/postgresql-dart/issues/57)

## 2.0.0

- Fixed startup packet length when username is null (#111).
- Finalized dev release.

## 2.0.0-dev1.0

- Restricted field access on [PostgreSQLConnection].
- Connection-level default query timeout.
- Option to specify timeout for the transaction's `"COMMIT"` query.
- Optimized byte buffer parsing and construction with `package:buffer`.
- Hardened codebase with `package:pedantic` and additional lints.
- Updated codebase to Dart 2.2.
- `PostgreSQLResult` and `PostgreSQLResultRow` as the return value of a query.
  - Returned lists are protected with `UnmodifiableListView`.
  - Exposing column metadata through `ColumnDescription`.
  - row-level `toTableColumnMap` and `toColumnMap`
- `PostgreSQLConnection` and `_TransactionProxy` share the OID cache.
- default value for `query(allowReuse = true)` is set only in the implementation method.

**Breaking behaviour**

- Table OIDs are always resolved to table names (and not only with mapped queries).

## 1.0.2
- Add connection queue size

## 1.0.1

- Prevent the table name resolution of OIDs <= 0.

## 1.0.0

- Adds support for Dart 2

## 0.9.9

- Add full support for `UUID` columns.

## 0.9.8

- Preserve error stacktrace on various query or transaction errors.
- Read support for `BYTEA` columns.

## 0.9.7

- Adds `Connection.mappedResultsQuery` to return query results as a `Map` with keys for table and column names.

## 0.9.6

- Adds `Connection.notifications` to listen for `NOTIFY` events (thanks @andrewst)
- Adds better error reporting.
- Adds support for JSONB columns.
- Fixes issue when encoding UTF16 characters (thanks @andrewst)

## 0.9.5

- Allow connect via SSL.

## 0.9.4

- Fixed issue with buffer length

## 0.9.3

- Fixed issue with UTF8 encoding

## 0.9.2

- Bump for documentation

## 0.9.1

- Added transactions: PostgreSQLConnection.transaction and PostgreSQLConnection.cancelTransaction.

## 0.9.0

- Initial version
