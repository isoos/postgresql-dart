import 'dart:async';

import 'package:meta/meta.dart';
import 'package:postgres/src/connection/connection_string.dart';

import '../../postgres.dart';
import 'pool_impl.dart';

class PoolSettings extends ConnectionSettings {
  /// The maximum number of concurrent sessions.
  final int? maxConnectionCount;

  /// The maximum duration a connection is kept open.
  /// New sessions won't be scheduled after this limit is reached, and the
  /// connection is closed when it is returned to the pool or, if it was idle,
  /// before the pool opens its next connection.
  final Duration? maxConnectionAge;

  /// The maximum duration a connection is used by sessions.
  /// New sessions won't be scheduled after this limit is reached, and the
  /// connection is closed when it is returned to the pool.
  final Duration? maxSessionUse;

  /// The maximum number of queries to be run on a connection.
  /// New sessions won't be scheduled after this limit is reached, and the
  /// connection is closed when it is returned to the pool.
  final int? maxQueryCount;

  /// Whether a connection whose session state may have been changed (e.g. by
  /// `SET`, `LISTEN`, `PREPARE`, temporary tables or advisory locks) is reset
  /// with `DISCARD ALL` before being reused, so the state doesn't leak to the
  /// next user. The reset happens when the connection is next reused, or right
  /// away if it may hold session-level advisory locks. Connections that ran no
  /// such statement are not touched.
  /// Defaults to `true`.
  final bool? resetSession;

  /// A connection that has been idle in the pool for at least this long is
  /// checked with a cheap round trip before it is reused. A connection that
  /// turns out to be dead (e.g. dropped by a server restart or a NAT timeout)
  /// is discarded and replaced instead of failing the caller's first query.
  /// The check is skipped when [resetSession] already runs a reset, which
  /// serves as the check.
  ///
  /// Disabled by default: when not set or [Duration.zero], connections are not
  /// checked before reuse.
  final Duration? idleCheckAfter;

  const PoolSettings({
    this.maxConnectionCount,
    this.maxConnectionAge,
    this.maxSessionUse,
    this.maxQueryCount,
    this.resetSession,
    this.idleCheckAfter,
    super.applicationName,
    super.connectTimeout,
    super.sslMode,
    super.securityContext,
    super.encoding,
    super.timeZone,
    super.replicationMode,
    super.transformer,
    super.queryTimeout,
    super.queryMode,
    super.ignoreSuperfluousParameters,
    super.ignoreStackTraces,
    super.onOpen,
    super.typeRegistry,
    super.keepAlive,
  });
}

/// A connection pool that may select endpoints based on the requested locality
/// [L] of the data.
///
/// A data locality can be an arbitrary value that the pool's [EndpointSelector]
/// understands, and may return a connection based on, e.g:
/// - an action, which applies to different database or user,
/// - a tenant, which may be specified for multi-tenant applications,
/// - a table and key, which may be specified for distributed databases
///   (e.g. CockroachDB) for selecting the node that is the leader for the
///   specified data range.
/// - a primary/replica status, whic may be specified for cases where stale or
///   read-only data is acceptable
///
/// This interface implements [Session] and [SessionExecutor] as a convenience
/// API that internally acquires a pooled connection via [withConnection] for
/// each operation.
///
/// Each such operation is independent and may run on a different connection,
/// so it must not leave a transaction open: `execute('BEGIN')` throws a
/// [PgException] and the connection is closed (rolling the transaction back).
/// Use [runTx] or [withConnection] for multi-statement transactions.
abstract class Pool<L> implements Session, SessionExecutor {
  factory Pool.withSelector(
    EndpointSelector<L> selector, {
    PoolSettings? settings,
  }) => PoolImplementation(selector, settings);

  /// Creates a connection pool from a fixed list of endpoints.
  factory Pool.withEndpoints(
    List<Endpoint> endpoints, {
    PoolSettings? settings,
  }) => PoolImplementation(roundRobinSelector(endpoints), settings);

  /// Creates  a new pool where the endpoint and the settings are encoded as an URL as
  /// `postgresql://[userspec@][hostspec][/dbname][?paramspec]`
  ///
  /// Note: Multiple endpoints can be specified via comma-separated hosts or multiple host query parameters.
  /// Note: Only a subset of settings can be set with parameters.
  factory Pool.withUrl(String connectionString) {
    final parsed = parseConnectionString(
      connectionString,
      enablePoolSettings: true,
    );
    return PoolImplementation(
      roundRobinSelector(parsed.endpoints),
      PoolSettings(
        applicationName: parsed.applicationName,
        connectTimeout: parsed.connectTimeout,
        encoding: parsed.encoding,
        queryTimeout: parsed.queryTimeout,
        replicationMode: parsed.replicationMode,
        securityContext: parsed.securityContext,
        sslMode: parsed.sslMode,
        keepAlive: parsed.keepAlive,
        maxConnectionAge: parsed.maxConnectionAge,
        maxConnectionCount: parsed.maxConnectionCount,
        maxSessionUse: parsed.maxSessionUse,
        maxQueryCount: parsed.maxQueryCount,
      ),
    );
  }

  /// Acquires a connection from this pool, opening a new one if necessary, and
  /// calls [fn] with it.
  ///
  /// The connection must not be used after [fn] returns as it could be used by
  /// another [withConnection] call later. A connection returned with a
  /// transaction still open is closed instead of being reused.
  Future<R> withConnection<R>(
    Future<R> Function(Connection connection) fn, {
    ConnectionSettings? settings,
    L? locality,
  });

  /// Like [Connection.run], on a pooled connection.
  ///
  /// A connection left with a transaction open is closed, and the call throws.
  @override
  Future<R> run<R>(
    Future<R> Function(Session session) fn, {
    SessionSettings? settings,
    L? locality,
  });

  @override
  Future<R> runTx<R>(
    Future<R> Function(TxSession session) fn, {
    TransactionSettings? settings,
    L? locality,
  });

  // TODO: decide whether PgSession.execute and prepare methods should also take locality parameter
}

typedef EndpointSelector<L> =
    FutureOr<EndpointSelection> Function(EndpointSelectorContext<L> context);

final class EndpointSelectorContext<L> {
  final L? locality;
  // TODO: expose currently open/idle connections/endpoints
  // TODO: expose usage and latency information about endpoints

  @internal
  EndpointSelectorContext({required this.locality});
}

class EndpointSelection {
  final Endpoint endpoint;
  // TODO: add optional SessionSettings + merge with defaults

  EndpointSelection({required this.endpoint});
}
