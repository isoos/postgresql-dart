import 'dart:async';

import 'package:collection/collection.dart';
import 'package:pool/pool.dart' as pool;
import 'package:postgres/src/utils/package_pool_ext.dart';

import '../../postgres.dart';
import '../connection/connection.dart';
import '../connection/resolved_settings.dart';

EndpointSelector roundRobinSelector(List<Endpoint> endpoints) {
  int nextIndex = 0;
  return (EndpointSelectorContext context) {
    final endpoint = endpoints[nextIndex];
    nextIndex = (nextIndex + 1) % endpoints.length;
    return EndpointSelection(endpoint: endpoint);
  };
}

class PoolImplementation<L> implements Pool<L> {
  final EndpointSelector<L> _selector;
  final ResolvedPoolSettings _settings;

  final _connections = <_PoolConnection>[];
  // Connect attempts that the pool gave up waiting for (see
  // `_openConnection`) but that are still resolving in the background -
  // `close()` needs to wait for these too, since they aren't in
  // `_connections` and nothing else would ever await their cleanup.
  final _pendingLateConnects = <Future<void>>{};
  late final _maxConnectionCount = _settings.maxConnectionCount;
  late final _semaphore = pool.Pool(_maxConnectionCount);
  late final _connectLock = pool.Pool(1);
  bool _closing = false;

  PoolImplementation(this._selector, PoolSettings? settings)
    : _settings = ResolvedPoolSettings(settings);

  @override
  bool get isOpen => !_closing;

  @override
  Future<void> get closed => _semaphore.done;

  @override
  Future<void> close({bool force = false}) async {
    _closing = true;
    final semaphoreFuture = _semaphore.close();

    // A `withConnection` call that already acquired a semaphore permit
    // before `_closing` was set may still be inside `_selectOrCreate`,
    // creating a brand new connection that hasn't been added to
    // `_connections` yet - invisible to the snapshot below unless we wait
    // for it here. `_connectLock` serializes connection creation, so
    // acquiring and releasing it once guarantees any such in-flight creation
    // has either finished (and added itself to `_connections` or closed itself
    // if `_closing`), bailed out (since `_selectOrCreate` itself checks
    // `_closing`), or - if it exceeded the pool's `connectTimeout` - registered
    // itself in `_pendingLateConnects` before releasing the lock.
    await _connectLock.withResource(() {});
    await Future.wait([..._pendingLateConnects]);

    // Connections are closed when they are returned to the pool if it's closed.
    // We still need to close statements that are currently unused.
    final snapshot = [..._connections];
    for (final connection in snapshot) {
      if (force || !connection._isInUse) {
        await connection._dispose(force: force);
      }
    }

    // Connections that were in use at the time of this call are skipped
    // above and torn down later by their own `withConnection` call, once it
    // notices `_closing`. Wait for that to actually happen, so this method
    // doesn't return while a connection is still mid-teardown.
    await Future.wait(snapshot.map((c) => c.closed));

    await semaphoreFuture;
  }

  @override
  Future<Result> execute(
    Object query, {
    Object? parameters,
    bool ignoreRows = false,
    QueryMode? queryMode,
    Duration? timeout,
  }) {
    return withConnection((connection) async {
      final result = await connection.execute(
        query,
        parameters: parameters,
        ignoreRows: ignoreRows,
        queryMode: queryMode,
        timeout: timeout,
      );
      // A transaction left open can't be continued once the connection is
      // back in the pool. `withConnection` drops (and rolls back) any
      // connection that is not idle, and the exception tells the caller.
      if ((connection as _PoolConnection)._connection.isNotIdle) {
        throw PgException(
          'The statement left a transaction open on a pooled connection, '
          'which was closed and rolled back. Use `runTx` or `withConnection` '
          'for multi-statement transactions.',
        );
      }
      return result;
    });
  }

  @override
  Future<Statement> prepare(Object query) async {
    final statementCompleter = Completer<Statement>();

    unawaited(() async {
      try {
        await withConnection((connection) async {
          _PoolStatement? poolStatement;

          try {
            final statement = await connection.prepare(query);
            poolStatement = _PoolStatement(statement);
          } on Object catch (e, s) {
            // Could not prepare the statement, inform the caller and stop
            // occupying the connection. Rethrow (after completing the
            // completer below) so `withConnection`'s own error handling
            // marks the connection as not to be reused - matching every
            // other pool operation (`execute`/`run`/`runTx`), which already
            // discard the connection on any exception from `fn`.
            statementCompleter.completeError(e, s);
            rethrow;
          }

          // Otherwise, make the future returned by prepare complete with the
          // statement.
          statementCompleter.complete(poolStatement);

          // And keep this connection reserved until the statement has been disposed.
          return poolStatement._disposed.future;
        });
      } on Object catch (e, s) {
        // withConnection itself may fail before `fn` ever runs (e.g. no
        // connection could be acquired in time) - make sure that surfaces to
        // the caller instead of leaving `statementCompleter` pending forever.
        if (!statementCompleter.isCompleted) {
          statementCompleter.completeError(e, s);
        }
      }
    }());

    return statementCompleter.future;
  }

  @override
  Future<R> run<R>(
    Future<R> Function(Session session) fn, {
    SessionSettings? settings,
    L? locality,
  }) {
    // A transaction left open makes `connection.run` throw. Either way,
    // `withConnection` drops the connection if it is not idle.
    return withConnection(
      (connection) => connection.run(fn, settings: settings),
      locality: locality,
    );
  }

  @override
  Future<R> runTx<R>(
    Future<R> Function(TxSession session) fn, {
    TransactionSettings? settings,
    L? locality,
  }) {
    return withConnection(
      (connection) => connection.runTx(fn, settings: settings),
      locality: locality,
    );
  }

  @override
  Future<R> withConnection<R>(
    Future<R> Function(Connection connection) fn, {
    ConnectionSettings? settings,
    L? locality,
  }) async {
    final connectSw = Stopwatch()..start();
    final resource = await _semaphore.requestWithTimeout(
      _settings.connectTimeout,
    );
    _PoolConnection? connection;
    bool reuse = true;
    final sw = Stopwatch();
    try {
      final context = EndpointSelectorContext(locality: locality);
      final selection = await _selector(context);

      // Find an existing connection that is currently unused, or open another
      // one. Only the time left over from the semaphore wait and endpoint
      // selection above is available here - otherwise this call could wait up
      // to roughly twice the configured `connectTimeout` before failing.
      connection = await _selectOrCreate(
        selection.endpoint,
        ResolvedConnectionSettings(settings, _settings),
        connectSw,
      );

      sw.start();
      try {
        return await fn(connection);
      } catch (e) {
        // Only drop the connection if the error compromised it; other broken
        // states are caught by the `isOpen` / `isNotIdle` checks below.
        reuse = !(e is PgException && e.willAbortConnection);
        rethrow;
      }
    } finally {
      sw.stop();

      // Release the semaphore only after the connection is handed back or
      // disposed, otherwise a waiter may see no free connection (StateError).
      try {
        // If the pool has been closed, this connection needs to be closed as
        // well.
        if (connection != null) {
          connection._elapsedInUse += sw.elapsed;
          if (_closing || !reuse || !connection.isOpen) {
            await connection._dispose();
          } else if (connection._connection.isNotIdle) {
            // Never hand an open transaction to the next user of the pool.
            await connection._dispose(force: true);
          } else if (_settings.resetSession &&
              connection._connection.mayHoldSessionLocks &&
              !await connection._tryResetSession()) {
            // Session-level advisory locks must not stay held while idle, so
            // this one is reset right away. Everything else is deferred until
            // the connection is actually reused.
            await connection._dispose(force: true);
          } else {
            // Allow the connection to be re-used later.
            connection._isInUse = false;
            connection._lastReturned = DateTime.now();
          }
        }
      } finally {
        resource.release();
      }
    }
  }

  Future<_PoolConnection> _selectOrCreate(
    Endpoint endpoint,
    ResolvedConnectionSettings settings,
    Stopwatch connectSw,
  ) async {
    Duration requireRemainingTimeout() {
      final remaining = _settings.connectTimeout - connectSw.elapsed;
      if (remaining <= Duration.zero) {
        throw TimeoutException(
          'Failed to acquire connection.',
          _settings.connectTimeout,
        );
      }
      return remaining;
    }

    Future<_PoolConnection?> prepareForReuse(
      _PoolConnection candidate,
      Duration timeout,
    ) async {
      try {
        if (await candidate._tryPrepareForReuse(timeout)) {
          return candidate;
        }
      } on _PrepareTimedOut {
        await candidate._dispose(force: true);
        throw TimeoutException(
          'Failed to acquire connection.',
          _settings.connectTimeout,
        );
      }
      await candidate._dispose(force: true);
      return null;
    }

    while (true) {
      if (_closing) {
        throw PgException('The pool is closing, cannot open a connection.');
      }
      var remaining = requireRemainingTimeout();
      final oldc = _connections.firstWhereOrNull(
        (c) => c._mayReuse(endpoint, settings),
      );
      if (oldc != null) {
        // NOTE: It is important to update the _isInUse flag here, otherwise
        //       race conditions may create conflicts.
        oldc._isInUse = true;
        final ready = await prepareForReuse(oldc, remaining);
        if (ready != null) {
          return ready;
        }
        continue;
      }

      final connectResource = await _connectLock.requestWithTimeout(remaining);
      var connectLockOwned = true;
      _PoolConnection? reused;
      try {
        if (_closing) {
          throw PgException('The pool is closing, cannot open a connection.');
        }
        remaining = requireRemainingTimeout();
        // A connection may have been returned or finished opening in the
        // background while waiting for `_connectLock`.
        reused = _connections.firstWhereOrNull(
          (c) => c._mayReuse(endpoint, settings),
        );
        if (reused != null) {
          reused._isInUse = true;
        } else {
          while (_connections.length >= _maxConnectionCount) {
            final candidates = _connections
                .where((c) => c._isInUse == false)
                .toList();
            if (candidates.isEmpty) {
              throw StateError('The pool should not be in this state.');
            }
            final selected = candidates.reduce(
              (a, b) => a._lastReturned.isBefore(b._lastReturned) ? a : b,
            );
            await selected._dispose();
          }
          if (_closing) {
            throw PgException('The pool is closing, cannot open a connection.');
          }

          final remainingForConnect = requireRemainingTimeout();
          // `_openConnection` takes ownership of `connectResource` and releases
          // it once the connect attempt finishes or exceeds the pool's
          // `connectTimeout`.
          connectLockOwned = false;
          return await _openConnection(
            endpoint,
            settings,
            connectResource,
            remainingForConnect,
          );
        }
      } finally {
        if (connectLockOwned) {
          connectResource.release();
        }
      }

      final ready = await prepareForReuse(reused, remaining);
      if (ready != null) {
        return ready;
      }
    }
  }

  /// Opens a connection while holding [connectResource] for up to the pool's
  /// `connectTimeout`, waiting at most [callerTimeout] for the current caller.
  ///
  /// When [callerTimeout] expires first (for example after most of the budget
  /// was spent waiting on [_semaphore]), the handshake continues in the
  /// background while holding [connectResource] so queued callers do not start
  /// duplicate handshakes. A connection that finishes within the pool's
  /// `connectTimeout` is kept idle in [_connections] for subsequent callers, or
  /// closed if the pool is closing or the connection is unusable.
  Future<_PoolConnection> _openConnection(
    Endpoint endpoint,
    ResolvedConnectionSettings settings,
    pool.PoolResource connectResource,
    Duration callerTimeout,
  ) async {
    final callerCompleter = Completer<_PoolConnection>();

    unawaited(() async {
      Timer? callerTimer;
      try {
        callerTimer = Timer(callerTimeout, () {
          if (!callerCompleter.isCompleted) {
            callerCompleter.completeError(const _ConnectTimedOut());
          }
        });
        final connectFuture = PgConnectionImplementation.connect(
          endpoint,
          connectionSettings: settings,
        );
        final PgConnectionImplementation connection;
        try {
          connection = await connectFuture.timeout(
            _settings.connectTimeout,
            onTimeout: () => throw const _ConnectTimedOut(),
          );
        } on _ConnectTimedOut {
          // `.timeout()` doesn't cancel `connectFuture` - if it later
          // succeeds anyway, close the resulting connection instead of
          // leaking its socket (it was never added to `_connections`, so
          // nothing else would ever close it). Track it in
          // `_pendingLateConnects` so `close()` can wait for this cleanup
          // too, instead of potentially returning before it's done.
          late final Future<void> cleanup;
          cleanup = connectFuture
              .then((c) => c.close(force: true))
              .catchError((_) {})
              .whenComplete(() => _pendingLateConnects.remove(cleanup));
          _pendingLateConnects.add(cleanup);
          if (!callerCompleter.isCompleted) {
            callerCompleter.completeError(const _ConnectTimedOut());
          }
          return;
        }

        if (!callerCompleter.isCompleted) {
          final newc = _PoolConnection(this, endpoint, settings, connection);
          newc._isInUse = true;
          // NOTE: It is important to update _connections list after the isInUse
          //       flag is set, otherwise race conditions may create conflicts
          //       or pool close may miss the connection.
          _connections.add(newc);
          callerCompleter.complete(newc);
        } else if (!_closing &&
            connection.isOpen &&
            !connection.isNotIdle &&
            _connections.length < _maxConnectionCount) {
          _connections.add(
            _PoolConnection(this, endpoint, settings, connection),
          );
        } else {
          await connection.close(force: true);
        }
      } on Object catch (e, st) {
        if (!callerCompleter.isCompleted) {
          callerCompleter.completeError(e, st);
        }
      } finally {
        callerTimer?.cancel();
        connectResource.release();
      }
    }());

    try {
      return await callerCompleter.future;
    } on _ConnectTimedOut {
      throw TimeoutException(
        'Failed to acquire connection.',
        _settings.connectTimeout,
      );
    }
  }
}

/// An opened [Connection] we're able to use in [Pool.withConnection].
class _PoolConnection implements Connection {
  final _opened = DateTime.now();
  final PoolImplementation _pool;
  final Endpoint _endpoint;
  final ResolvedConnectionSettings _connectionSettings;
  final PgConnectionImplementation _connection;
  Duration _elapsedInUse = Duration.zero;
  DateTime _lastReturned = DateTime.now();
  bool _isInUse = false;

  _PoolConnection(
    this._pool,
    this._endpoint,
    this._connectionSettings,
    this._connection,
  );

  bool _mayReuse(Endpoint endpoint, ResolvedConnectionSettings settings) {
    if (_isInUse || endpoint != _endpoint || _isExpired() || !isOpen) {
      return false;
    }
    if (!_connectionSettings.isMatchingConnection(settings)) {
      return false;
    }
    return true;
  }

  bool _isExpired() {
    final age = DateTime.now().difference(_opened);
    if (age >= _pool._settings.maxConnectionAge) {
      return true;
    }
    if (_elapsedInUse >= _pool._settings.maxSessionUse) {
      return true;
    }
    if (_connection.queryCount >= _pool._settings.maxQueryCount) {
      return true;
    }
    return false;
  }

  /// Resets a dirty session or, for a connection that has been idle for long,
  /// checks that it is still alive. Returns `false` if the connection should
  /// not be used.
  Future<bool> _tryPrepareForReuse(Duration timeout) {
    final settings = _pool._settings;
    if (settings.resetSession && _connection.isSessionDirty) {
      return _tryResetSession(timeout);
    }
    final idleCheckAfter = settings.idleCheckAfter;
    if (idleCheckAfter > Duration.zero &&
        DateTime.now().difference(_lastReturned) >= idleCheckAfter) {
      return _tryRun(_connection.ping(), timeout);
    }
    return Future.value(true);
  }

  Future<bool> _tryResetSession([Duration? timeout]) =>
      _tryRun(_connection.resetSession(), timeout);

  Future<bool> _tryRun(Future<void> action, Duration? timeout) async {
    try {
      if (timeout == null) {
        await action;
      } else {
        await action.timeout(
          timeout,
          onTimeout: () => throw const _PrepareTimedOut(),
        );
      }
      return true;
    } on _PrepareTimedOut {
      rethrow;
    } catch (_) {
      return false;
    }
  }

  Future<void> _dispose({bool force = false}) async {
    _pool._connections.remove(this);
    await _connection.close(force: force);
  }

  @override
  bool get isOpen => _connection.isOpen;

  @override
  Future<void> get closed => _connection.closed;

  @override
  ConnectionInfo get info => _connection.info;

  @override
  TransactionStatus get transactionStatus => _connection.transactionStatus;

  @override
  Channels get channels {
    throw UnsupportedError(
      'Channels are not supported in pools because they would require keeping '
      'the connection open even after `withConnection` has returned.',
    );
  }

  @override
  Future<void> close({bool force = false}) async {
    // Don't forward the close call unless forcing. The underlying connection should be re-used
    // when another pool connection is requested.

    if (force) {
      await _connection.close(force: force);
    }
  }

  @override
  Future<Result> execute(
    Object query, {
    Object? parameters,
    bool ignoreRows = false,
    QueryMode? queryMode,
    Duration? timeout,
  }) {
    return _connection.execute(
      query,
      parameters: parameters,
      ignoreRows: ignoreRows,
      queryMode: queryMode,
      timeout: timeout,
    );
  }

  @override
  Future<Statement> prepare(Object query) {
    return _connection.prepare(query);
  }

  @override
  Future<R> run<R>(
    Future<R> Function(Session session) fn, {
    SessionSettings? settings,
  }) {
    return _connection.run(fn, settings: settings);
  }

  @override
  Future<R> runTx<R>(
    Future<R> Function(TxSession session) fn, {
    TransactionSettings? settings,
  }) {
    return _connection.runTx(fn, settings: settings);
  }
}

class _PoolStatement implements Statement {
  final _disposed = Completer<void>();
  final Statement _underlying;

  _PoolStatement(this._underlying);

  @override
  ResultStream bind(Object? parameters) => _underlying.bind(parameters);

  @override
  Future<void> dispose() async {
    if (_disposed.isCompleted) return;
    _disposed.complete();
    await _underlying.dispose();
  }

  @override
  Future<Result> run(Object? parameters, {Duration? timeout}) {
    return _underlying.run(parameters, timeout: timeout);
  }
}

/// Signals that [_PoolConnection._tryPrepareForReuse] hit its timeout budget.
final class _PrepareTimedOut implements Exception {
  const _PrepareTimedOut();
}

/// Signals that a caller or connect attempt in [PoolImplementation._openConnection]
/// hit its timeout budget.
final class _ConnectTimedOut implements Exception {
  const _ConnectTimedOut();
}
