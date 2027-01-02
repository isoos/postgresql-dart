# PostgreSQL client

[![CI](https://github.com/isoos/postgresql-dart/actions/workflows/dart.yml/badge.svg)](https://github.com/isoos/postgresql-dart/actions/workflows/dart.yml)

A library for connecting to and querying PostgreSQL databases (see [Postgres Protocol](https://www.postgresql.org/docs/13/protocol-overview.html)). This driver uses the more efficient and secure extended query format of the PostgreSQL protocol.

## Usage

Create a `Connection`:

```dart
  final conn = await Connection.open(Endpoint(
    host: 'localhost',
    database: 'postgres',
    username: 'user',
    password: 'pass',
  ));
```

Execute queries with `execute`:

```dart
  final result = await conn.execute("SELECT 'foo'");
  print(result[0][0]); // first row and first field
```

Named parameters, returning rows as map of column names:

```dart
  final result = await conn.execute(
    Sql.named('SELECT * FROM a_table WHERE id=@id'),
    parameters: {'id': 'xyz'},
  );
  print(result.first.toColumnMap());
```

Execute queries in a transaction:

```dart
  await conn.runTx((s) async {
    final rs = await s.execute('SELECT count(*) FROM foo');
    await s.execute(
      r'UPDATE a_table SET totals=$1 WHERE id=$2',
      parameters: [rs[0][0], 'xyz'],
    );
  });
```

See the API documentation: https://pub.dev/documentation/postgres/latest/

## Connection string URLs

The package supports connection strings for both single connections and connection pools:

```dart
await Connection.openFromUrl('postgresql://localhost/mydb');
await Connection.openFromUrl(
  'postgresql://user:pass@db.example.com:5432/production?sslmode=verify-full'
);
await Connection.openFromUrl(
  'postgresql://localhost/mydb?connect_timeout=10&query_timeout=60'
);
Pool.withUrl(
  'postgresql://localhost/mydb?max_connection_count=10&max_connection_age=3600'
);
```

### URL Format

`postgresql://[userspec@][hostspec][:port][/dbname][?paramspec]`

- **Scheme**: `postgresql://` or `postgres://`
- **User**: `username` or `username:password` (can also be set via `user`/`username` and `password` query parameters)
- **Host**: hostname or IP address (defaults to `localhost`). Supports multiple hosts via comma-separated list (`host1:5433,host2:5434`) or multiple `host` query parameters (`?host=host1:5433&host=host2:5434`)
- **Port**: port number (defaults to `5432`, can be overridden via `port` query parameter)
- **Database**: database name (defaults to `postgres`, can be overridden via `database` query parameter)
- **Parameters**: query parameters (see below)

### Standard Parameters

These parameters are supported by `Connection.openFromUrl()`:

| Parameter | Type | Description | Example Values |
|-----------|------|-------------|----------------|
| `application_name` | String | Sets the application name | `application_name=myapp` |
| `client_encoding` | String | Character encoding | `UTF8`, `LATIN1` |
| `connect_timeout` | Integer | Connection timeout in seconds | `connect_timeout=30` |
| `database` | String | Database name (overrides URL path) | `database=mydb` |
| `host` | String | Alternative host specification (supports Unix sockets) | `host=/var/run/postgresql`, `host=host1:5433` |
| `password` | String | Password (overrides URL userspec) | `password=secret` |
| `port` | Integer | Port number (overrides URL port) | `port=5433` |
| `user` / `username` | String | Username (overrides URL userspec) | `user=myuser` |
| `sslmode` | String | SSL mode | `disable`, `require`, `verify-ca`, `verify-full` |
| `sslcert` | String | Path to client certificate | `sslcert=/path/to/cert.pem` |
| `sslkey` | String | Path to client private key | `sslkey=/path/to/key.pem` |
| `sslrootcert` | String | Path to root certificate | `sslrootcert=/path/to/ca.pem` |
| `replication` | String | Replication mode | `database` (logical), `true`/`physical`, `false`/`no_select` (none) |
| `query_timeout` | Integer | Query timeout in seconds | `query_timeout=300` |
| `keepalives` | Boolean | TCP keep-alive (enabled by default, ignored on Unix sockets) | `keepalives=0`, `keepalives=1` (also `true`/`false`, `on`/`off`, `yes`/`no`) |
| `keepalives_idle` | Integer | Seconds of inactivity before the first keep-alive probe (`0` = OS default) | `keepalives_idle=60` |
| `keepalives_interval` | Integer | Seconds between keep-alive probes (`0` = OS default) | `keepalives_interval=10` |
| `keepalives_count` | Integer | Unanswered probes before the connection is considered dead (`0` = OS default) | `keepalives_count=5` |

### Pool-Specific Parameters

These additional parameters are supported by `Pool.withUrl()`:

| Parameter | Type | Description | Example Values |
|-----------|------|-------------|----------------|
| `max_connection_count` | Integer | Maximum number of concurrent connections | `max_connection_count=20` |
| `max_connection_age` | Integer | Maximum connection lifetime in seconds | `max_connection_age=3600` |
| `max_session_use` | Integer | Maximum session duration in seconds | `max_session_use=600` |
| `max_query_count` | Integer | Maximum queries per connection | `max_query_count=1000` |

## Connection pooling

Create one pool per application and close it on shutdown. Use `Pool<void>`
unless you need to pick an endpoint per query.

```dart
final pool = Pool<void>.withUrl(Platform.environment['DATABASE_URL']!);
try {
  print((await pool.execute('SELECT current_database()')).single.first);
} finally {
  await pool.close();
}
```

Each `pool.execute` call may use a different connection. For a transaction, use
`pool.runTx` and run all statements on the session passed to the callback.

To route queries, for example by tenant, use `Pool<String>.withSelector` and
pass the tenant ID as `locality` to `pool.run` or `pool.runTx`. The selector
receives it as `context.locality` and chooses an endpoint.

## Custom type codecs

The library supports registering custom type codecs (and generic object encoders)
through `ConnectionSettings.typeRegistry`.

### Reading PostgreSQL enum labels

By default, a user-defined enum comes back as `UndecodedBytes`. For a single
query, cast the column to `text` in SQL. To get a `String` in `toColumnMap()`
without changing each query, register a codec for that enum's type OID.
Look it up in the target database because PostgreSQL assigns it when the
type is created.

Copy the private `_EnumLabelCodec` class from the
[working example](test/types/decode_test.dart) into your Dart file.
Replace `public.order_status` with your schema-qualified enum name.
Use an existing connection (`setup`) to look up the OID, then open a new
connection to the same `endpoint`. Keep your other connection settings,
including TLS settings, alongside `typeRegistry`.

```dart
final lookup = await setup.execute(
  "SELECT 'public.order_status'::regtype::oid::bigint",
);
final oid = lookup.single.single as int;
final connection = await Connection.open(
  endpoint,
  settings: ConnectionSettings(
    typeRegistry: TypeRegistry(codecs: {oid: _EnumLabelCodec()}),
  ),
);
```

The codec preserves SQL `NULL` as `null` and handles scalar enum labels
only. Other binary types, including enum arrays, have their own wire formats.

## Streaming replication protocol

The library supports connecting to PostgreSQL using the [Streaming Replication Protocol][].
See [Connection][] documentation for more info.
An example can also be found at the following repository: [postgresql-dart-replication-example][]

[Streaming Replication Protocol]: https://www.postgresql.org/docs/13/protocol-replication.html
[Connection]: https://pub.dev/documentation/postgres/latest/postgres/Connection/Connection.html
[postgresql-dart-replication-example]: https://github.com/osaxma/postgresql-dart-replication-example

## Other notes

This library originally started as [StableKernel's postgres library](https://github.com/stablekernel/postgresql-dart),
but got a full API overhaul and partial rewrite of the internals.

Please file feature requests and bugs at the [issue tracker][tracker].

[tracker]: https://github.com/isoos/postgresql-dart/issues
