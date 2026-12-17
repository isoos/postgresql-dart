import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:async/async.dart' as async;
import 'package:charcode/ascii.dart';
import 'package:meta/meta.dart';
import 'package:pool/pool.dart' as pool;
import 'package:stack_trace/stack_trace.dart';
import 'package:stream_channel/stream_channel.dart';

import '../../postgres.dart';
import '../auth/auth.dart';
import '../exceptions.dart';
import '../protocol/message_builder.dart';
import '../protocol/messages/logical_replication_messages.dart';
import '../protocol/protocol.dart';
import '../query/query_description.dart';
import '../types/type_registry.dart';
import 'channels.dart';
import 'connection_info.dart';
import 'database_info.dart';
import 'keep_alive.dart';
import 'raw_socket_stream.dart';
import 'resolved_settings.dart';
import 'session_state.dart';

/// Zone key of the [_LockScope]s whose `run` or `runTx` callback the current
/// zone is inside.
final _lockScopeKey = Object();

/// The span of a `run` or `runTx` call on [connection], during which it holds
/// the connection's operation lock.
class _LockScope {
  final PgConnectionImplementation connection;

  /// The name of the call, for error messages.
  final String kind;

  /// The transaction of a `runTx` call, `null` for `run`.
  final _TransactionSession? transaction;

  /// Whether the call has not returned yet. Zones that outlive the call (e.g.
  /// work started by the callback) still reference the scope, but do not hold
  /// the lock anymore.
  bool active = true;

  _LockScope(this.connection, this.kind, [this.transaction]);
}

const _debugLog = false;

abstract class _PgSessionBase implements Session {
  /// The lock to guard operations that must run sequentially, like sending
  /// RPC messages to the postgres server and waiting for them to complete.
  ///
  /// Each session base has its own operation lock, but child sessions hold the
  /// parent lock while they are active. For instance, when starting a
  /// transaction (or calling `run`), the [_operationLock] of the connection is
  /// held until it completes. This ensures that no other statement can use the
  /// connection in the meantime.
  final _operationLock = pool.Pool(1);

  final Completer<void> _sessionClosedCompleter = Completer();

  bool get _sessionClosed => _sessionClosedCompleter.isCompleted;

  PgConnectionImplementation get _connection;
  ResolvedSessionSettings get _settings;
  Encoding get encoding => _connection._settings.encoding;

  void _closeSession() {
    if (!_sessionClosed) {
      _sessionClosedCompleter.complete();
    }
  }

  void _checkActive() {
    if (_sessionClosed) {
      throw _connection._closeError ??
          PgException(
            'Session or transaction has already finished, did you forget to await a statement?',
          );
    } else if (_connection._isClosing) {
      throw _connection._closeError ??
          PgException('Connection is closing down');
    }
  }

  /// Runs [callback], guarded by [_operationLock] and cleans up the pending
  /// resource afterwards.
  Future<T> _withResource<T>(FutureOr<T> Function() callback) {
    _checkActive();
    return _operationLock.withResource(() {
      _checkActive();
      assert(
        _connection._pending == null,
        'Previous operation ${_connection._pending} did not clean up.',
      );

      return Future(callback).whenComplete(() {
        _connection._pending = null;
      });
    });
  }

  /// Sends a message to the server and waits for a response [T], gracefully
  /// handling error messages that might come in instead.
  Future<T> _sendAndWaitForQuery<T extends ServerMessage>(
    ClientMessage send, {
    StackTrace? stackTrace,
  }) {
    final trace = stackTrace ?? StackTrace.current;

    return _withResource(() {
      _connection._send(AggregatedClientMessage([send, const SyncMessage()]));

      final wait = _connection._pending = _WaitForMessage<T>(this, trace);

      return wait.doneWithOperation.future.then((value) {
        final effectiveResult =
            wait.result ??
            async.Result.error(StateError('Operation did not complete'), trace);

        return effectiveResult.asFuture;
      });
    });
  }

  @override
  bool get isOpen => !_sessionClosed && !_connection._isClosing;

  @override
  Future<void> get closed => _sessionClosedCompleter.future;

  void _verifyStateBeforeQuery() {
    if (_connection._isClosing || _sessionClosed) {
      throw _connection._closeError ??
          PgException(
            'Attempting to execute query, but connection is not open.',
          );
    }
    // `run` and `runTx` hold the connection's lock: inside their callbacks only
    // the session they passed may be used. Calls from outside simply queue.
    if (this == _connection) {
      _connection._checkNotInsideLockScope('execute query');
    }
  }

  @override
  Future<List<Result>> executeAll(
    Object query, {
    bool ignoreRows = false,
    Duration? timeout,
  }) async {
    _verifyStateBeforeQuery();
    final description = InternalQueryDescription.wrap(
      query,
      typeRegistry: _connection._settings.typeRegistry,
    );
    // No parameters can be given, so a query with variables throws an
    // [ArgumentError] here, as it does in [execute] when they are missing.
    description.bindParameters(
      null,
      ignoreSuperfluous: _settings.ignoreSuperfluousParameters,
    );
    return _runSimpleQuery(
      description.transformedSql,
      ignoreRows: ignoreRows,
      timeout: timeout,
    );
  }

  /// Runs [sql] on the simple query protocol and returns a [Result] for each
  /// of its statements.
  Future<List<Result>> _runSimpleQuery(
    String sql, {
    required bool ignoreRows,
    required Duration? timeout,
  }) async {
    _connection._queryCount++;
    final controller = StreamController<ResultRow>();
    final items = <ResultRow>[];

    final querySubscription = _PgResultStreamSubscription.simpleQueryProtocol(
      sql,
      this,
      controller,
      controller.stream.listen(items.add),
      ignoreRows,
    );
    try {
      final result = await querySubscription._waitForResult(
        items: items,
        timeout: timeout,
      );
      return querySubscription._splitStatements(result);
    } finally {
      await querySubscription.cancel();
    }
  }

  @override
  Future<Result> execute(
    Object query, {
    Object? parameters,
    bool ignoreRows = false,
    QueryMode? queryMode,
    Duration? timeout,
  }) async {
    _verifyStateBeforeQuery();
    final description = InternalQueryDescription.wrap(
      query,
      typeRegistry: _connection._settings.typeRegistry,
    );
    final variables = description.bindParameters(
      parameters,
      ignoreSuperfluous: _settings.ignoreSuperfluousParameters,
    );

    queryMode ??= _settings.queryMode;
    final isSimple = queryMode == QueryMode.simple;

    if (isSimple && variables.isNotEmpty) {
      throw PgException(
        'Parameterized queries are not supported when '
        'using the Simple Query Protocol',
      );
    }

    if (isSimple || (ignoreRows && variables.isEmpty)) {
      final results = await _runSimpleQuery(
        description.transformedSql,
        ignoreRows: ignoreRows,
        timeout: timeout,
      );
      // Several statements: the result is the last one's, as with libpq.
      // An empty query has no statements.
      return results.isEmpty
          ? Result(
              rows: const [],
              affectedRows: 0,
              schema: ResultSchema(const []),
            )
          : results.last;
    } else {
      // The simple query protocol does not support variables, so this needs
      // the extended one. Parsing in its own exchange would end the implicit
      // transaction the parse opened, and a pooler in transaction mode hands
      // the server connection to another client at that point - which either
      // loses the statement or leaves it behind for someone else to collide
      // with. So the parse travels with the bind and the execute, as one
      // exchange, under the unnamed statement that belongs to it.
      final stackTrace = _settings.captureStackTrace();
      final prepared = _PreparedStatement(
        description,
        '',
        this,
        Trace.from(stackTrace),
        parse: buildParseMessage(description, '', variables),
      );
      // No statement to close, success or failure: the unnamed statement is
      // replaced by the next parse that leaves the name empty, so closing it
      // is an exchange that changes nothing.
      return await prepared.run(variables, timeout: timeout);
    }
  }

  @override
  Future<Statement> prepare(Object query) async {
    _verifyStateBeforeQuery();
    return await _prepare(query);
  }

  Future<_PreparedStatement> _prepare(
    Object query, [
    List<TypedValue>? fallbackTypes,
  ]) async {
    final stackTrace = _settings.captureStackTrace();
    final trace = Trace.from(stackTrace);
    final conn = _connection;
    final name = 's/${conn._statementCounter++}';
    final description = InternalQueryDescription.wrap(
      query,
      typeRegistry: _connection._settings.typeRegistry,
    );

    await _sendAndWaitForQuery<ParseCompleteMessage>(
      buildParseMessage(description, name, fallbackTypes),
      stackTrace: stackTrace,
    );

    return _PreparedStatement(description, name, this, trace);
  }
}

class PgConnectionImplementation extends _PgSessionBase implements Connection {
  static Future<PgConnectionImplementation> connect(
    Endpoint endpoint, {
    ConnectionSettings? connectionSettings,
    @visibleForTesting
    StreamTransformer<Uint8List, Uint8List>? incomingBytesTransformer,
  }) async {
    // Captured here, synchronously, because `_startup()` runs its body in a
    // deferred callback (see `_withResource`) - by the time it can fail, the
    // call stack no longer contains this method's caller, so any stack trace
    // captured from within `_startup()` would only show internal frames.
    final callerTrace = Trace.current();
    final settings = connectionSettings is ResolvedConnectionSettings
        ? connectionSettings
        : ResolvedConnectionSettings(connectionSettings, null);
    final codecContext = CodecContext(
      connectionInfo: ConnectionInfo(),
      // TODO: share this between pooled connections
      databaseInfo: DatabaseInfo(),
      encoding: settings.encoding,
      typeRegistry: settings.typeRegistry,
    );
    var (channel, secure) = await _connect(
      endpoint,
      settings,
      codecContext: codecContext,
      incomingBytesTransformer: incomingBytesTransformer,
    );

    channel = _debugChannel(channel);

    if (settings.transformer != null) {
      channel = channel.transform(settings.transformer!);
    }

    final connection = PgConnectionImplementation._(
      endpoint,
      settings,
      channel,
      secure,
      databaseInfo: codecContext.databaseInfo,
      info: codecContext.connectionInfo,
    );
    try {
      await connection._startup();
      if (connection._settings.onOpen != null) {
        await connection._settings.onOpen!(connection);
      }
      connection._sessionState.clear();
    } catch (e, s) {
      // Startup (or onOpen) failed - the socket and its listener must not be
      // left dangling, otherwise this becomes an unreferenced connection
      // that stays open in the background.
      unawaited(connection.close(force: true));
      // Re-attach the caller's stack trace (see comment on `callerTrace`
      // above) so the exception points at the calling code, not just at
      // `_startup()`'s internals.
      Error.throwWithStackTrace(e, Chain([Trace.from(s), callerTrace]));
    }
    return connection;
  }

  static StreamChannel<Message> _debugChannel(StreamChannel<Message> channel) {
    if (!_debugLog) {
      return channel;
    }
    final hash = channel.hashCode.abs().toRadixString(16);
    return channel.transform(
      StreamChannelTransformer(
        StreamTransformer.fromHandlers(
          handleData: (msg, sink) {
            print('[$hash][in] $msg');
            sink.add(msg);
          },
        ),
        async.StreamSinkTransformer.fromHandlers(
          handleData: (msg, sink) {
            print('[$hash][out] $msg');
            sink.add(msg);
          },
        ),
      ),
    );
  }

  static Future<(StreamChannel<Message>, bool)> _connect(
    Endpoint endpoint,
    ResolvedConnectionSettings settings, {
    required CodecContext codecContext,
    StreamTransformer<Uint8List, Uint8List>? incomingBytesTransformer,
  }) async {
    final host = endpoint.host;
    final port = endpoint.port;

    final address = endpoint.isUnixSocket
        ? InternetAddress(host, type: InternetAddressType.unix)
        : host;

    if (settings.sslMode != SslMode.disable) {
      return _openSecure(
        address,
        port,
        settings,
        codecContext,
        incomingBytesTransformer,
      );
    }

    final socket = await Socket.connect(
      address,
      port,
      timeout: settings.connectTimeout,
    );

    if (!endpoint.isUnixSocket) {
      try {
        // Disable Nagle's algorithm before the first write. The VM reports a
        // failure to set it by throwing, never by returning false.
        socket.setOption(SocketOption.tcpNoDelay, true);
      } on UnsupportedError {
        // Some socket implementations do not support this option.
      } catch (_) {
        // No channel owns the socket yet if configuring it fails.
        socket.destroy();
        rethrow;
      }
      applyKeepAlive(socket, settings.keepAlive);
    }

    // Sockets are single-subscription streams: expose it as a new stream.
    Stream<Uint8List> adaptedStream = async.SubscriptionStream(
      // ignore: cancel_subscriptions
      socket.listen(null),
    );
    if (incomingBytesTransformer != null) {
      adaptedStream = adaptedStream.transform(incomingBytesTransformer);
    }

    final outgoingSocket = async.StreamSinkExtensions(socket).transform<Uint8List>(
      async.StreamSinkTransformer.fromHandlers(
        handleDone: (out) {
          // As per the stream channel's guarantees, closing the sink should close
          // the channel in both directions.
          socket.destroy();
          return out.close();
        },
      ),
    );

    return (
      StreamChannel<List<int>>(
        adaptedStream,
        outgoingSocket,
      ).transform(messageTransformer(codecContext)),
      false,
    );
  }

  /// Opens a connection that is upgraded to TLS.
  ///
  /// This works on a [RawSocket] that this function keeps hold of: unlike with
  /// `SecureSocket.secure`, closing it at the deadline aborts a handshake that
  /// the server never completes.
  static Future<(StreamChannel<Message>, bool)> _openSecure(
    Object address,
    int port,
    ResolvedConnectionSettings settings,
    CodecContext codecContext,
    StreamTransformer<Uint8List, Uint8List>? incomingBytesTransformer,
  ) async {
    final raw = await RawSocket.connect(
      address,
      port,
      timeout: settings.connectTimeout,
    );
    final isUnixSocket = raw.address.type == InternetAddressType.unix;

    // `RawSocket` has no destroy: closing it also aborts a pending handshake.
    void destroy() => raw.close().then<void>((_) {}, onError: (_) {});

    StreamSubscription<RawSocketEvent>? subscription;
    try {
      if (!isUnixSocket) {
        try {
          // Disable Nagle's algorithm before the first write, including the
          // SSL request and TLS handshake.
          raw.setOption(SocketOption.tcpNoDelay, true);
        } on UnsupportedError {
          // Some socket implementations do not support this option.
        }
        // Must happen before the TLS upgrade: secure sockets have no
        // setRawOption.
        applyKeepAliveRaw(raw, settings.keepAlive);
      }

      final sslCompleter = Completer<int>();
      subscription = raw.listen(
        (event) {
          if (event != RawSocketEvent.read || sslCompleter.isCompleted) {
            return;
          }
          final data = raw.read();
          if (data == null) {
            return;
          }
          if (data.length != 1) {
            sslCompleter.completeError(
              PgException(
                'Could not initialize SSL connection, received unknown byte stream.',
              ),
            );
            return;
          }
          sslCompleter.complete(data.first);
        },
        onDone: () {
          if (sslCompleter.isCompleted) {
            return;
          }
          sslCompleter.completeError(
            PgException(
              'Could not initialize SSL connection, connection closed during handshake.',
            ),
          );
        },
        onError: (Object e, StackTrace st) {
          if (sslCompleter.isCompleted) {
            return;
          }
          sslCompleter.completeError(e, st);
        },
      );

      // Query if SSL is possible by sending a SSLRequest message
      final byteBuffer = ByteData(8);
      byteBuffer.setUint32(0, 8);
      byteBuffer.setUint32(4, 80877103);
      final request = byteBuffer.buffer.asUint8List();
      if (raw.write(request) != request.length) {
        throw PgException('Could not send the SSL request.');
      }

      final byte = await sslCompleter.future.timeout(settings.connectTimeout);
      if (byte != $S) {
        // This server does not support SSL
        throw PgException(
          'Server does not support SSL, but it was required (default configuration). '
          'To disable secure connections, use `ConnectionSettings(sslMode: SslMode.disable)`.',
        );
      }

      // SSL is supported, upgrade!
      final secureFuture = RawSecureSocket.secure(
        raw,
        subscription: subscription,
        context: settings.securityContext,
        onBadCertificate: settings.sslMode.ignoreCertificateIssues
            ? (_) => true
            : (c) => throw BadCertificateException(c),
      );
      // Closing `raw` at the deadline fails the handshake; if it still
      // succeeds, close the resulting socket instead of leaking it.
      var gaveUpOnHandshake = false;
      unawaited(
        secureFuture
            .then((s) {
              if (gaveUpOnHandshake) {
                s.close().then<void>((_) {}, onError: (_) {});
              }
            })
            .catchError((_) {}),
      );
      final RawSecureSocket secureSocket;
      try {
        secureSocket = await secureFuture.timeout(
          settings.connectTimeout,
          onTimeout: () {
            gaveUpOnHandshake = true;
            throw TimeoutException('SSL handshake timed out');
          },
        );
      } catch (_) {
        gaveUpOnHandshake = true;
        rethrow;
      }

      // The secure socket owns the subscription now.
      secureSocket.writeEventsEnabled = false;
      var (adaptedStream, sink) = adaptRawSocket(secureSocket);
      if (incomingBytesTransformer != null) {
        adaptedStream = adaptedStream.transform(incomingBytesTransformer);
      }
      return (
        StreamChannel<List<int>>(
          adaptedStream,
          sink,
        ).transform(messageTransformer(codecContext)),
        true,
      );
    } catch (_) {
      // `PgConnectionImplementation` hasn't been constructed yet, so
      // `connect()`'s own cleanup can't reach this socket. Close it here
      // instead of leaking it.
      destroy();
      unawaited(subscription?.cancel() ?? Future<void>.value());
      rethrow;
    }
  }

  final Endpoint _endpoint;
  @override
  final ResolvedConnectionSettings _settings;
  final StreamChannel<Message> _channel;
  final DatabaseInfo _databaseInfo;
  @override
  final ConnectionInfo info;

  @internal
  late final codecContext = CodecContext(
    encoding: encoding,
    databaseInfo: _databaseInfo,
    connectionInfo: info,
    typeRegistry: _settings.typeRegistry,
  );

  /// Whether [_channel] is backed by a TLS connection.
  final bool _channelIsSecure;
  late final StreamSubscription<Message> _serverMessages;
  BackendKeyMessage? _backendKeyMessage;
  bool _isClosing = false;
  bool _socketIsBroken = false;

  /// The server error that closed the connection, e.g. the FATAL error sent
  /// for `pg_terminate_backend` or `idle_in_transaction_session_timeout`.
  /// Calls made after it throw this error instead of a generic one.
  ServerException? _closeError;

  _PendingOperation? _pending;
  // Errors happening while a transaction is active will roll back the
  // transaction and should be reporte to the user.
  _TransactionSession? _activeTransaction;

  var _statementCounter = 0;
  var _portalCounter = 0;
  var _queryCount = 0;

  late final _channels = ChannelsImplementation(this);

  @internal
  int get queryCount => _queryCount;

  // Last transaction status reported by the server (`ReadyForQuery`).
  String _transactionStatus = ReadyForQueryMessageState.idle;

  @override
  TransactionStatus get transactionStatus => switch (_transactionStatus) {
    ReadyForQueryMessageState.transaction => TransactionStatus.transaction,
    ReadyForQueryMessageState.error => TransactionStatus.error,
    _ => TransactionStatus.idle,
  };

  final _sessionState = SessionStateTracker();

  /// Whether a statement ran that may have taken a session-level advisory
  /// lock, which must not be held while the connection sits idle.
  @internal
  bool get mayHoldSessionLocks => _sessionState.mayHoldLocks;

  /// Whether a statement ran that may have changed the server session state
  /// (settings, listeners, temp objects, advisory locks...). It is told from
  /// the command tags the server answers with, see [SessionStateTracker].
  @internal
  bool get isSessionDirty => _sessionState.isDirty;

  /// Verifies that the server still answers on this connection.
  @internal
  Future<void> ping() async {
    await execute(Sql('SELECT 1'), queryMode: QueryMode.simple);
  }

  /// Returns the server session to its initial state (`DISCARD ALL`), then
  /// runs `onOpen` again, as it would on a fresh connection.
  @internal
  Future<void> resetSession() async {
    await execute(Sql('DISCARD ALL'), queryMode: QueryMode.simple);
    _sessionState.clear();
    final onOpen = _settings.onOpen;
    if (onOpen != null) {
      await onOpen(this);
    }
    _sessionState.clear();
  }

  @override
  Channels get channels => _channels;

  @override
  PgConnectionImplementation get _connection => this;

  PgConnectionImplementation._(
    this._endpoint,
    this._settings,
    this._channel,
    this._channelIsSecure, {
    required DatabaseInfo databaseInfo,
    required this.info,
  }) : _databaseInfo = databaseInfo {
    _serverMessages = _channel.stream.listen(
      _handleMessage,
      onDone: _socketClosed,
      onError: (e, s) {
        _close(true, PgException('Socket error: $e'), socketIsBroken: true);
      },
    );
  }

  /// Sends [message] to the server, guarding against the (racy) case where
  /// the socket was already closed - e.g. the server closing the connection
  /// right after it was accepted, before we got a chance to write to it.
  ///
  /// Writing to a closed [StreamSink] throws an opaque `Bad state: StreamSink
  /// is closed` error; this turns that into a [PgException] that clearly
  /// identifies the connection as the cause and that later callers can
  /// meaningfully catch.
  void _send(Message message) {
    if (_isClosing) {
      throw _closeError ??
          PgException(
            'Unable to send message: the connection is closing or already '
            'closed.',
          );
    }
    try {
      _channel.sink.add(message);
    } on StateError catch (e) {
      _socketIsBroken = true;
      throw PgException(
        'Unable to send message: the connection to the server was closed '
        'unexpectedly. ($e)',
      );
    }
  }

  Future<void> _startup() {
    return _withResource(() {
      final result = _pending = _AuthenticationProcedure(
        this,
        _channelIsSecure,
      );

      _send(
        StartupMessage(
          database: _endpoint.database,
          timeZone: _settings.timeZone,
          username: _endpoint.username,
          replication: _settings.replicationMode,
          applicationName: _settings.applicationName,
        ),
      );

      return result._done.future.timeout(_settings.connectTimeout);
    });
  }

  Future<void> _socketClosed() async {
    await _close(
      true,
      PgException(
        'The underlying socket to Postgres has been closed unexpectedly.',
      ),
      socketIsBroken: true,
    );
  }

  Future<void> _handleMessage(Message message) async {
    _serverMessages.pause();
    try {
      message as ServerMessage;

      if (message is XLogDataLogicalMessage) {
        final embedded = message.message;
        if (embedded is RelationMessage) {
          _databaseInfo.addRelationMessage(embedded);
        }
      }

      if (message is ReadyForQueryMessage) {
        _transactionStatus = message.state;
        _sessionState.readyForQuery(
          inTransaction: message.state != ReadyForQueryMessageState.idle,
        );
      }

      if (message is ParameterStatusMessage) {
        info.setParameter(message.name, message.value);
      } else if (message is BackendKeyMessage) {
        _backendKeyMessage = message;
      } else if (message is NoticeMessage) {
        // ignore for now
      } else if (message is NotificationResponseMessage) {
        _channels.deliverNotification(message);
      } else if (message is ErrorResponseMessage) {
        final exception = transformServerException(
          buildExceptionFromErrorFields(message.fields),
        );

        // Close the connection in response to fatal errors or if we get them
        // out of nowhere.
        if (exception.willAbortConnection || _pending == null) {
          _closeAfterError(exception);
        } else {
          _connection._activeTransaction?._transactionException = exception;

          _pending!.handleError(exception);
        }
      } else if (_pending != null) {
        // If PostgreSQL reports the transaction is healthy (e.g. after a
        // successful ROLLBACK TO SAVEPOINT), clear any stale exception so that
        // mayCommit can return true and the outer runTx can COMMIT.
        if (message is ReadyForQueryMessage &&
            message.state == ReadyForQueryMessageState.transaction) {
          _activeTransaction?._transactionException = null;
        }
        try {
          await _pending!.handleMessage(message);
        } on Object catch (e) {
          // handleMessage isn't otherwise observed - this runs as a stream's
          // data handler - so a throw here would escape as an unhandled
          // exception instead of a catchable connection failure.
          _closeAfterError(e is PgException ? e : PgException('$e'));
        }
      }
    } finally {
      _serverMessages.resume();
    }
  }

  @override
  Future<void> get closed => _channel.sink.done;

  @override
  Future<R> run<R>(
    Future<R> Function(Session session) fn, {
    SessionSettings? settings,
  }) {
    // The fail-fast checks and the lock request are synchronous, so calls are
    // queued in the order they were made, like `runTx` calls.
    try {
      _checkActive();
      _checkNotInsideLockScope('call `run`');
    } on PgException catch (e, st) {
      return Future<R>.error(e, st);
    }
    final enclosing = Zone.current[_lockScopeKey] as Set<_LockScope>?;
    // Like `runTx`, the whole call holds the connection's lock, so other calls
    // queue until the callback has returned.
    return _operationLock.withResource(() async {
      // The connection may have been closed while this call was queued.
      _checkActive();
      _checkIdle('run');
      final session = _RegularSession(
        this,
        ResolvedSessionSettings(settings, _settings),
      );
      final scope = _LockScope(this, 'run');
      final R result;
      try {
        result = await runZoned(
          () => fn(session),
          zoneValues: {
            _lockScopeKey: {...?enclosing, scope},
          },
        );
      } finally {
        // Closed before the check, so [fn] can't leak further statements.
        session._closeSession();
        scope.active = false;
      }
      // A closing connection has no transaction to report.
      if (!_isClosing && isNotIdle) {
        throw PgException(
          'The `run` callback left a transaction open on the connection; '
          'use `runTx` for transactions.',
        );
      }
      return result;
    });
  }

  /// The active `run` or `runTx` scope of this connection that the current zone
  /// is inside, or `null`. Zones that outlive the call do not count.
  _LockScope? get _insideLockScope {
    final scopes = Zone.current[_lockScopeKey] as Set<_LockScope>?;
    if (scopes == null) return null;
    for (final scope in scopes) {
      if (scope.active && identical(scope.connection, this)) return scope;
    }
    return null;
  }

  /// The transaction of this connection whose `runTx` callback the current zone
  /// is inside, or `null`.
  _TransactionSession? get _insideTransaction => _insideLockScope?.transaction;

  /// Fails fast if the current zone is inside a `run` or `runTx` callback of
  /// this connection, which hold the lock until they return.
  void _checkNotInsideLockScope(String action) {
    final scope = _insideLockScope;
    if (scope != null) {
      throw PgException(
        'Attempting to $action on connection while inside a `${scope.kind}` '
        'call: use the session passed to the callback.',
      );
    }
  }

  /// `run` and `runTx` need an idle connection: a transaction opened directly
  /// on it is the caller's own, so it is refused and left alone.
  void _checkIdle(String action) {
    if (isNotIdle) {
      throw PgException(
        'Attempting to $action on a connection that already has an open or '
        'failed transaction (e.g. from a `BEGIN` executed directly on it); '
        'finish it with `COMMIT` or `ROLLBACK` first.',
      );
    }
  }

  @override
  Future<R> runTx<R>(
    Future<R> Function(TxSession session) fn, {
    TransactionSettings? settings,
  }) {
    // The fail-fast checks and the lock request are synchronous, so calls are
    // queued in the order they were made, like `run` calls.
    //
    // `_operationLock` is not re-entrant: acquiring it below while a `run` or
    // `runTx` of this connection that this call runs inside still holds it
    // would deadlock silently instead of failing fast. Any other call queues on
    // the lock, including one from that callback's zone after it returned.
    try {
      _checkActive();
      _checkNotInsideLockScope('call `runTx`');
    } on PgException catch (e, st) {
      return Future<R>.error(e, st);
    }
    final enclosing = Zone.current[_lockScopeKey] as Set<_LockScope>?;
    final rsettings = ResolvedTransactionSettings(settings, _settings);
    // Keep this database is locked while the transaction is active. We do that
    // because on a protocol level, the entire connection is in a transaction.
    // From a Dart point of view, methods called outside of the transaction
    // should not be able to view data in the transaction though. So we avoid
    // those outer calls while the transaction is active and resume them by
    // returning the operation lock in the end.
    return _operationLock.withResource(() async {
      // The connection may have been closed while this call was queued.
      _checkActive();
      _checkIdle('runTx');
      // The transaction has its own _operationLock, which means that it (and
      // only it) can be used to run statements while it's active.
      final transaction = _connection._activeTransaction = _TransactionSession(
        this,
        rsettings,
      );

      final scope = _LockScope(this, 'runTx', transaction);

      late String beginQuery;
      if (rsettings.shouldExpandBegin) {
        final sb = StringBuffer('BEGIN');
        rsettings.expandBegin(sb);
        sb.write(';');
        beginQuery = sb.toString();
      } else {
        beginQuery = 'BEGIN;';
      }

      try {
        await transaction.execute(Sql(beginQuery), queryMode: QueryMode.simple);

        final result = await runZoned(
          () => fn(transaction),
          zoneValues: {
            _lockScopeKey: {...?enclosing, scope},
          },
        );
        // Safeguard: the server's own view, in case no error was recorded.
        final serverFailed =
            _connection.transactionStatus == TransactionStatus.error;
        if (transaction.mayCommit) {
          await transaction._sendAndMarkClosed('COMMIT;');
        } else if (!transaction._sessionClosed) {
          try {
            await transaction._sendAndMarkClosed('ROLLBACK;');
          } catch (rollbackEx) {
            // ROLLBACK failed — PG connection state is undefined, close it.
            _connection._closeAfterError(
              rollbackEx is PgException ? rollbackEx : null,
            );
            rethrow;
          }
        }

        // If we have received an error while the transaction was active, it
        // will always be rolled back.
        if (transaction._transactionException case final PgException e) {
          throw e;
        }
        if (serverFailed) {
          throw PgException(
            'The transaction was in a failed state and has been rolled back.',
          );
        }

        return result;
      } catch (e) {
        if (!transaction._sessionClosed) {
          try {
            await transaction._sendAndMarkClosed('ROLLBACK;');
          } catch (rollbackEx) {
            // ROLLBACK failed — PG connection state is undefined, close it.
            // The original exception `e` still takes precedence over the
            // rollback failure below, regardless of its type - rethrowing
            // `rollbackEx` here instead would silently replace (and hide) a
            // real implementation bug behind an unrelated rollback failure.
            _connection._closeAfterError(
              rollbackEx is PgException ? rollbackEx : null,
            );
          }
        }

        rethrow;
      } finally {
        // Backstop in case neither COMMIT nor ROLLBACK ran (so
        // `_sendAndMarkClosed`'s own cleanup never fired): otherwise
        // `_activeTransaction` stays set, blocking every later call.
        transaction._closeSession();
        scope.active = false;
        _connection._activeTransaction = null;
      }
    });
  }

  @override
  Future<void> close({bool force = false}) async {
    final ex = force ? PgException('Connection closed.') : null;
    await _close(force, ex);
  }

  Future<void> _close(
    bool interruptRunning,
    PgException? cause, {
    bool socketIsBroken = false,
  }) async {
    _socketIsBroken = _socketIsBroken || socketIsBroken;
    if (!_isClosing) {
      _isClosing = true;
      if (cause is ServerException) {
        _closeError = cause;
      }
      try {
        if (interruptRunning) {
          // Own try/catch: a bug here must not skip the socket/session
          // cleanup below.
          try {
            _pending?.handleConnectionClosed(cause);
          } catch (err) {
            // silenced, see above
          }
        } else {
          // Wait for the previous operation to complete by using the lock
          await _operationLock.withResource(() {
            if (!_socketIsBroken) {
              _channel.sink.add(const TerminateMessage());
            }
          });
        }

        await Future.wait([_channel.sink.close(), _serverMessages.cancel()]);
        _closeSession();
      } catch (err) {
        // error in _close(), silencing since the connection is no longer
        // usable anyway
      }
    }
  }

  void _closeAfterError([PgException? cause]) {
    _close(true, cause, socketIsBroken: cause?.willAbortConnection ?? false);
  }

  @internal
  Future<void> cancelPendingStatement() async {
    // A CancelRequest cancels whatever the backend runs when it arrives, so
    // remember the operation we meant to cancel and re-check it below. Null
    // means a statement is still scheduling; cancel whatever runs by then.
    final owner = _pending;
    if (_backendKeyMessage == null) {
      throw PgException(
        'Unable to cancel pending statement: no backend key available.',
      );
    }
    var (channel, _) = await _connect(
      _endpoint,
      _settings,
      codecContext: codecContext,
    );
    channel = _debugChannel(channel);
    try {
      // Don't cancel an unrelated statement if ours finished (and the
      // connection moved on) while this side-channel was connecting.
      if (_isClosing || (owner != null && !identical(_pending, owner))) return;
      channel.sink.add(
        CancelRequestMessage(
          processId: _backendKeyMessage!.processId,
          secretKey: _backendKeyMessage!.secretKey,
        ),
      );
      // Waiting for the server to close connection. Bounded so a server (or
      // network) that never closes this side-channel doesn't leak it and
      // hang forever.
      await channel.stream
          .listen((_) {})
          .asFuture()
          .timeout(_settings.connectTimeout);
    } finally {
      await channel.sink.close();
    }
  }
}

class _PreparedStatement extends Statement {
  final InternalQueryDescription _description;
  final String _name;
  final _PgSessionBase _session;

  final Trace _trace;

  /// The parse this statement still owes the server, when it was created
  /// without sending one. It travels with the first bind so that parsing
  /// and binding happen in a single exchange.
  final ParseMessage? _parse;

  _PreparedStatement(
    this._description,
    this._name,
    this._session,
    this._trace, {
    ParseMessage? parse,
  }) : _parse = parse;

  _PgSessionBase get _effectiveSession =>
      _session._connection._insideTransaction ?? _session;

  @override
  ResultStream bind(Object? parameters) {
    return _BoundStatement(
      this,
      _description.bindParameters(
        parameters,
        ignoreSuperfluous:
            _effectiveSession._settings.ignoreSuperfluousParameters,
      ),
    );
  }

  @override
  Future<Result> run(Object? parameters, {Duration? timeout}) async {
    final stackTrace = _session._settings.captureStackTrace();
    final trace = Trace.from(stackTrace);
    _session._connection._queryCount++;
    timeout ??= _session._settings.queryTimeout;
    final items = <ResultRow>[];
    final subscription = (bind(parameters) as _BoundStatement).listen(
      items.add,
      callerTrace: trace,
    );
    try {
      return await (subscription as _PgResultStreamSubscription)._waitForResult(
        items: items,
        timeout: timeout,
      );
    } finally {
      await subscription.cancel();
    }
  }

  @override
  Future<void> dispose() async {
    // Don't send a dispose message if the connection is already closed.
    if (!_session._connection._isClosing) {
      await _session._sendAndWaitForQuery<CloseCompleteMessage>(
        CloseMessage.statement(_name),
      );
    }
  }
}

class _BoundStatement extends Stream<ResultRow> implements ResultStream {
  final _PreparedStatement statement;
  final List<TypedValue> parameters;

  _BoundStatement(this.statement, this.parameters);

  @override
  ResultStreamSubscription listen(
    void Function(ResultRow event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
    Trace? callerTrace,
  }) {
    final controller = StreamController<ResultRow>();

    // ignore: cancel_subscriptions
    final subscription = controller.stream.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
    return _PgResultStreamSubscription(
      this,
      controller,
      subscription,
      callerTrace: callerTrace,
    );
  }
}

class _PgResultStreamSubscription
    implements ResultStreamSubscription, _PendingOperation {
  @override
  final _PgSessionBase session;
  final StreamController<ResultRow> _controller;
  final StreamSubscription<ResultRow> _source;
  final bool ignoreRows;

  final _affectedRows = Completer<int>();
  int _affectedRowsSoFar = 0;
  final _schema = Completer<ResultSchema>();
  final _done = Completer<void>();

  /// Whether the statement has acquired the operation lock (stopped queueing).
  var _started = false;

  /// Set when the timeout expired while the statement was still queued: it is
  /// then never sent, and this completer fails the caller right away.
  var _queueTimedOut = false;
  final _queueTimeout = Completer<Never>();
  ResultSchema? _resultSchema;

  /// The statements completed so far: their schema, number of rows and
  /// affected rows. The rows themselves are collected in order by the caller.
  final _statements = <(ResultSchema, int, int)>[];
  var _rowsInStatement = 0;

  /// A timeout's CancelRequest timer and the cancel it started; the operation
  /// lock is held until the cancel drains (see [_drainCancellation]).
  Timer? _cancelTimer;
  Future<void>? _pendingCancellation;

  /// Errors for this statement, reported once the statement has ended and
  /// released the connection (see [_finish]).
  final _errors = <(Object, StackTrace)>[];

  @override
  PgConnectionImplementation get connection => session._connection;

  late final _portalName = 'p/${connection._portalCounter++}';
  final Trace? _parentTrace;
  final Trace _callerTrace;

  /// The statement's SQL, to tell what its command tag may have changed.
  InternalQueryDescription? _description;
  String? _sql;

  SqlSessionHints _sessionHints() =>
      _description?.sessionHints ?? scanSessionHints(_sql ?? '');

  _PgResultStreamSubscription(
    _BoundStatement statement,
    this._controller,
    this._source, {
    Trace? callerTrace,
  }) : session = statement.statement._effectiveSession,
       ignoreRows = false,
       _description = statement.statement._description,
       _parentTrace = statement.statement._trace,
       _callerTrace =
           callerTrace ??
           statement.statement._effectiveSession._settings.captureTrace() {
    _scheduleStatement(() async {
      connection._pending = this;

      final context = connection.codecContext;
      final params = statement.parameters;
      // Encoding is synchronous for all built-in types, so most binds never
      // touch Future machinery - only parameters that encode asynchronously
      // get collected and awaited below.
      final encodedValues = List<EncodedValue?>.filled(params.length, null);
      List<(int, Future<EncodedValue?>)>? pending;
      for (var i = 0; i < params.length; i++) {
        final e = params[i];
        if (e.isSqlNull) {
          continue;
        }
        final encoded = context.typeRegistry.encode(e, context);
        if (encoded is Future<EncodedValue?>) {
          (pending ??= []).add((i, encoded));
        } else {
          encodedValues[i] = encoded;
        }
      }
      if (pending != null) {
        final resolved = await Future.wait(pending.map((e) => e.$2));
        for (var j = 0; j < pending.length; j++) {
          encodedValues[pending[j].$1] = resolved[j];
        }
      }

      connection._send(
        AggregatedClientMessage([
          // A statement that has not been parsed yet parses here, so that
          // the parse and the bind travel in the same exchange.
          ?statement.statement._parse,
          BindMessage(
            encodedValues,
            portalName: _portalName,
            statementName: statement.statement._name,
          ),
          DescribeMessage.portal(portalName: _portalName),
          ExecuteMessage(_portalName),
          // Execute has no row limit, so close its exhausted portal in this
          // exchange. This releases portal resources even inside a transaction
          // (see #390), without committing it or releasing its row locks.
          CloseMessage.portal(_portalName),
          SyncMessage(),
        ]),
      );

      await _done.future;
      await _drainCancellation();
    });
  }

  _PgResultStreamSubscription.simpleQueryProtocol(
    String sql,
    this.session,
    this._controller,
    this._source,
    this.ignoreRows, {
    Trace? callerTrace,
    void Function()? cleanup,
  }) : _sql = sql,
       _parentTrace = null,
       _callerTrace = callerTrace ?? session._settings.captureTrace() {
    _scheduleStatement(() async {
      connection._pending = this;

      connection._send(QueryMessage(sql));
      await _done.future;
      await _drainCancellation();
      cleanup?.call();
    });
  }

  /// Holds the operation lock until this statement's CancelRequest has drained,
  /// so a late cancel can't hit the next statement reusing this backend (#471).
  /// A forced close skips the wait so a stuck side-channel can't block teardown.
  Future<void> _drainCancellation() async {
    _cancelTimer?.cancel();
    if (!connection._isClosing) {
      await _pendingCancellation;
    }
  }

  void _scheduleStatement(Future<void> Function() sendAndWait) async {
    try {
      await session._withResource(() {
        if (_queueTimedOut) {
          // The caller has already been failed by [_queueTimeout]: just end
          // the statement without sending it.
          _completeQuery();
          return null;
        }
        _started = true;
        return sendAndWait();
      });
    } catch (e, s) {
      // _withResource can fail if the connection or the session is already
      // closed. This error should be reported to the user!
      if (!_done.isCompleted) {
        _errors.add((e, s));
        _completeQuery();
      }
    }
    await _finish();
  }

  /// Reports the outcome to the listener once [_scheduleStatement]'s
  /// [_withResource] has returned: the statement has ended, and the
  /// connection no longer has it pending.
  ///
  /// The server sends a failed statement's [ErrorResponseMessage] before the
  /// [ReadyForQueryMessage] that ends it. A listener told of the error at the
  /// first message could start a statement on another session (each session
  /// has its own lock) while this one is still pending: that statement would
  /// trip the `_pending` assertion in [_withResource], or, with asserts
  /// disabled, take this statement's [ReadyForQueryMessage] as its own end.
  Future<void> _finish() async {
    for (final (error, stackTrace) in _errors) {
      _controller.addError(error, stackTrace);
    }
    await _controller.close();
  }

  @override
  Future<int> get affectedRows => _affectedRows.future;

  @override
  Future<ResultSchema> get schema => _schema.future;

  void _completeQuery() {
    // Idempotent: can race with handleConnectionClosed (e.g. a concurrent
    // close()), which would otherwise double-complete `_done`.
    if (_done.isCompleted) {
      return;
    }
    // Make sure the affectedRows and schema futures complete with something
    // after the query is done, even if we didn't get a row description
    // message.
    if (!_affectedRows.isCompleted) {
      _affectedRows.complete(_affectedRowsSoFar);
    }
    if (!_schema.isCompleted) {
      _schema.complete(ResultSchema(const []));
    }
    // The listener hears of it in [_finish], once the connection is free.
    _done.complete();
  }

  StackTrace _trace() => Chain([
    Trace.current(1),
    _callerTrace,
    if (_parentTrace != null) _parentTrace,
  ]);

  @override
  void handleConnectionClosed(PgException? dueToException) {
    if (dueToException != null) {
      _errors.add((dueToException, _trace()));
    }
    _completeQuery();
  }

  @override
  void handleError(PgException exception) {
    // We're not done yet: the ReadyForQueryMessage ending the statement
    // follows, and the error is reported after it (see [_finish]).
    _errors.add((exception, _trace()));
  }

  @override
  Future<void> handleMessage(ServerMessage message) async {
    switch (message) {
      case ParseCompleteMessage():
      case BindCompleteMessage():
      case CloseCompleteMessage():
      case NoDataMessage():
        // Nothing to do!
        break;
      case RowDescriptionMessage():
        final schema = _resultSchema = ResultSchema([
          for (final field in message.fieldDescriptions)
            ResultSchemaColumn(
              typeOid: field.typeOid,
              type: session._connection._settings.typeRegistry.resolveOid(
                field.typeOid,
              ),
              columnName: field.fieldName,
              columnOid: field.columnOid,
              tableOid: field.tableOid,
              isBinaryEncoding: field.isBinaryEncoding,
            ),
        ]);
        if (!_schema.isCompleted) {
          _schema.complete(schema);
        }
      case DataRowMessage():
        if (!ignoreRows) {
          final schema = _resultSchema!;

          final columnCount = message.values.length;
          // Codec.decode is synchronous for all built-in types, so most rows
          // never touch Future machinery at all - only columns that actually
          // decode asynchronously get collected and awaited below.
          final values = List<Object?>.filled(columnCount, null);
          List<(int, Future<Object?>)>? pending;
          List<bool>? sqlNulls;
          final context = session._connection.codecContext;
          for (var i = 0; i < columnCount; i++) {
            final field = schema.columns[i];
            final input = message.values[i];
            if (input == null) {
              sqlNulls ??= List<bool>.filled(columnCount, false);
              sqlNulls[i] = true;
            }
            final decoded = context.typeRegistry.decode(
              EncodedValue(
                input,
                format: EncodingFormat.fromBinaryFlag(field.isBinaryEncoding),
                typeOid: field.typeOid,
              ),
              context,
            );
            if (decoded is Future<Object?>) {
              (pending ??= []).add((i, decoded));
            } else {
              values[i] = decoded;
            }
          }
          if (pending != null) {
            final resolved = await Future.wait(pending.map((e) => e.$2));
            for (var j = 0; j < pending.length; j++) {
              values[pending[j].$1] = resolved[j];
            }
          }

          final row = ResultRow(
            schema: schema,
            values: values,
            sqlNulls: sqlNulls,
          );
          _controller.add(row);
          _rowsInStatement++;
        }
      case CommandCompleteMessage():
        // We can't complete _affectedRows directly after receiving the message
        // since, if multiple statements are running in a single SQL string,
        // we'll get this more than once.
        _affectedRowsSoFar += message.rowsAffected;
        _statements.add((
          _resultSchema ?? ResultSchema(const []),
          _rowsInStatement,
          message.rowsAffected,
        ));
        _resultSchema = null;
        _rowsInStatement = 0;
        connection._sessionState.commandComplete(message.tag, _sessionHints());
      case ReadyForQueryMessage():
        // CloseComplete does not end the exchange. On an error PostgreSQL
        // skips Close and drains to Sync, so it may not arrive at all.
        _completeQuery();
      case CopyBothResponseMessage():
        // This message indicates a successful start for Streaming Replication.
        // Hence, in this context, the query is complete. And from here on,
        // the server will be streaming replication messages.
        // But if the connection was used after this point to execute further
        // queries, the server messages will be blocked.
        // TODO(osaxma): Prevent executing queries when Streaming Replication
        //               is ongoing
        _completeQuery();
      case EmptyQueryResponseMessage():
        break;
      default:
        // Unexpected message - either a severe bug in this package or in the
        // connection. We better close it.
        //
        // Record and complete first: `_closeAfterError` calls back into
        // `handleConnectionClosed`, which would otherwise drop this error.
        final exception = PgException('Unexpected message $message');
        _errors.add((exception, _trace()));
        _completeQuery();
        session._connection._closeAfterError(exception);
    }
  }

  /// Splits the rows of [all] into a [Result] for each statement that
  /// completed.
  List<Result> _splitStatements(Result all) {
    final results = <Result>[];
    var offset = 0;
    for (final (schema, rowCount, affectedRows) in _statements) {
      results.add(
        Result(
          rows: all.sublist(offset, offset + rowCount),
          affectedRows: affectedRows,
          schema: schema,
        ),
      );
      offset += rowCount;
    }
    return results;
  }

  Future<Result> _waitForResult({
    required List<ResultRow> items,
    required Duration? timeout,
  }) async {
    var future = asFuture();
    _cancelTimer = timeout == null
        ? null
        : Timer(timeout, () {
            if (!_started) {
              // Still queued (e.g. behind a transaction): nothing to cancel on
              // the server, and the running statement is not ours. Fail now and
              // make sure the statement is never sent.
              _queueTimedOut = true;
              _queueTimeout.completeError(
                PgException(
                  'Query timed out while waiting for the connection to become '
                  'available.',
                ),
              );
              return;
            }
            // Best effort: the cancel may not reach the server or may fail; the
            // hard timeout below still guarantees this call won't hang forever.
            // Only cancel if we're still the pending statement; keep the future
            // so the lock is held until it drains (see [_drainCancellation]).
            if (!identical(connection._pending, this) || _done.isCompleted) {
              return;
            }
            _pendingCancellation = connection
                .cancelPendingStatement()
                .catchError((_) {
                  // Cancel failed: the backend may still be running us, so the
                  // connection is in an unknown state - close rather than reuse.
                  connection._closeAfterError(
                    PgException(
                      'Query cancellation failed; connection closed.',
                    ),
                  );
                });
          });
    try {
      if (timeout != null) {
        // Give the cancel request above a chance to complete gracefully
        // (which surfaces a proper "query canceled" PgException) before
        // falling back to a blunt TimeoutException.
        future = future.timeout(timeout + connection._settings.connectTimeout);
      }
      try {
        await Future.any([future, _queueTimeout.future]);
      } on TimeoutException catch (e) {
        // A graceful cancel surfaces as a `_PgQueryCancelledException`,
        // which (for backwards compatibility) also implements
        // `TimeoutException` - but it arrived through a normal
        // ErrorResponse + ReadyForQueryMessage exchange, so the connection
        // is healthy and must be left alone.
        //
        // A bare `TimeoutException` (not a [PgException]) can only come from
        // the `future.timeout(...)` fallback above, which means the graceful
        // cancel didn't get us a proper response in time and the wire
        // protocol is now out of sync (no ReadyForQueryMessage was received
        // for the outstanding query). Force the connection closed in that
        // case - this also completes `_done` for the still-pending
        // operation, releasing the operation lock so that callers cleaning
        // up (e.g. Pool or `runTx`) don't deadlock waiting for it.
        if (e is! PgException) {
          connection._closeAfterError(
            PgException('Query timed out and could not be canceled.'),
          );
        }
        rethrow;
      }
      return Result(
        rows: items,
        affectedRows: await affectedRows,
        schema: await schema,
      );
    } finally {
      _cancelTimer?.cancel();
    }
  }

  // Forwarding subscription interface to regular stream subscription from
  // controller

  @override
  Future<E> asFuture<E>([E? futureValue]) => _source.asFuture(futureValue);

  @override
  Future<void> cancel() => _source.cancel();

  @override
  bool get isPaused => _source.isPaused;

  @override
  void onData(void Function(ResultRow data)? handleData) {
    _source.onData(handleData);
  }

  @override
  void onDone(void Function()? handleDone) {
    _source.onDone(handleDone);
  }

  @override
  void onError(Function? handleError) {
    _source.onError(handleError);
  }

  @override
  void pause([Future<void>? resumeSignal]) {
    _source.pause(resumeSignal);
  }

  @override
  void resume() {
    _source.resume();
  }
}

class _RegularSession extends _PgSessionBase {
  @override
  final PgConnectionImplementation _connection;
  @override
  final ResolvedSessionSettings _settings;

  _RegularSession(this._connection, this._settings);
}

class _TransactionSession extends _PgSessionBase implements TxSession {
  @override
  final PgConnectionImplementation _connection;
  @override
  final ResolvedTransactionSettings _settings;

  bool _closing = false;
  PgException? _transactionException;

  _TransactionSession(this._connection, this._settings);

  /// Sends the [command] and, before releasing the internal connection lock,
  /// marks the session as closed.
  ///
  /// This prevents other pending operations on the transaction that haven't
  /// been awaited from running.
  Future<void> _sendAndMarkClosed(String command) async {
    _closing = true;
    final controller = StreamController<ResultRow>();
    final items = <ResultRow>[];

    final querySubscription = _PgResultStreamSubscription.simpleQueryProtocol(
      command,
      this,
      controller,
      controller.stream.listen(items.add),
      true,
      cleanup: () {
        _closeSession();
        _connection._activeTransaction = null;
      },
    );
    Object? error;
    StackTrace? stackTrace;
    try {
      // Bounded, like regular queries: otherwise a hung server would leave
      // `runTx` stuck here forever, holding the connection's operation lock.
      await querySubscription.asFuture().timeout(
        _settings.queryTimeout + _connection._settings.connectTimeout,
      );
    } on TimeoutException catch (e, s) {
      // The wire protocol is now out of sync (no ReadyForQueryMessage was
      // received for this internal COMMIT/ROLLBACK) - force the connection
      // closed so cleanup elsewhere doesn't deadlock waiting for it.
      _connection._closeAfterError(PgException('`$command` timed out.'));
      error = e;
      stackTrace = s;
    } catch (e, s) {
      error = e;
      stackTrace = s;
      await querySubscription._done.future;
    } finally {
      await querySubscription.cancel();
    }

    if (error != null) {
      Error.throwWithStackTrace(error, stackTrace!);
    }
  }

  @override
  Future<void> rollback() async {
    await _sendAndMarkClosed('ROLLBACK;');
  }

  bool get mayCommit =>
      !_closing &&
      _connection._activeTransaction == this &&
      _transactionException == null &&
      _connection.transactionStatus != TransactionStatus.error;
}

abstract class _PendingOperation {
  final _PgSessionBase session;

  PgConnectionImplementation get connection => session._connection;

  _PendingOperation(this.session);

  /// Handle the connection being closed, either because it has been closed
  /// explicitly or because a fatal exception is interrupting the connection.
  void handleConnectionClosed(PgException? dueToException);

  /// Handles an [ErrorResponseMessage] in an exception form. If the exception
  /// is severe enough to close the connection, [handleConnectionClosed] will
  /// be called instead.
  void handleError(PgException exception);

  /// Handles a message from the postgres server. The [message] will never be
  /// a [ErrorResponseMessage] - these are delivered through [handleError] or
  /// [handleConnectionClosed].
  Future<void> handleMessage(ServerMessage message);
}

class _WaitForMessage<T extends ServerMessage> extends _PendingOperation {
  final StackTrace trace;
  final doneWithOperation = Completer<void>();
  async.Result<T>? result;

  _WaitForMessage(super.session, this.trace);

  @override
  void handleConnectionClosed(PgException? dueToException) {
    // Idempotent: handleMessage's unexpected-message branch may have
    // already completed this and set a more specific `result`.
    if (doneWithOperation.isCompleted) {
      return;
    }
    result = async.Result.error(
      dueToException ??
          PgException('Connection closed while waiting for message'),
      trace,
    );
    doneWithOperation.complete();
  }

  @override
  void handleError(PgException exception) {
    result = async.Result.error(exception, trace);
    // We're not done yet! Exceptions delivered through handleError aren't
    // fatal, so we'll continue waiting for a ReadyForQuery message.
  }

  @override
  Future<void> handleMessage(ServerMessage message) async {
    if (message is T) {
      result = async.Result.value(message);
      // Don't complete, we're still waiting for a ready for query message.
    } else if (message is ReadyForQueryMessage) {
      // This is the message we've been waiting for, the server is signalling
      // that it's ready for another message - so we can release the lock.
      if (!doneWithOperation.isCompleted) {
        doneWithOperation.complete();
      }
    } else {
      result = async.Result.error(
        StateError('Unexpected message $message'),
        trace,
      );

      // Complete first, or `_closeAfterError` below would overwrite this
      // `StateError` with a generic "connection closed" one.
      if (!doneWithOperation.isCompleted) {
        doneWithOperation.complete();
      }

      // If we get here, we clearly have a misunderstanding about the
      // protocol or something is very seriously broken. Treat this as a
      // critical flaw and close the connection as well.
      session._connection._closeAfterError();
    }
  }
}

class _AuthenticationProcedure extends _PendingOperation {
  final bool _hasSecureTransport;

  final StackTrace _trace;
  final _done = Completer<void>();

  late PostgresAuthenticator _authenticator;

  _AuthenticationProcedure(super.connection, this._hasSecureTransport)
    : _trace = StackTrace.current;

  void _initializeAuthenticate(
    AuthenticationMessage message,
    AuthenticationScheme scheme,
  ) {
    final password = connection._endpoint.password;
    if (password == null) {
      throw PgException(
        'The server requested ${scheme.name} authentication, but no '
        'password was provided.',
      );
    }

    final authConnection = PostgresAuthConnection(
      connection._endpoint.username ?? '',
      password,
      connection._channel.sink.add,
    );

    _authenticator = createAuthenticator(authConnection, scheme)
      ..onMessage(message);
  }

  @override
  void handleConnectionClosed(PgException? dueToException) {
    // Idempotent: handleError below may have already completed `_done`.
    if (_done.isCompleted) {
      return;
    }
    _done.completeError(
      dueToException ?? PgException('Connection closed during authentication'),
      _trace,
    );
  }

  @override
  void handleError(PgException exception) {
    _done.completeError(exception, _trace);

    // If the authentication procedure fails, the connection is unusable - so we
    // might as well close it right away.
    session._connection._closeAfterError();
  }

  @override
  Future<void> handleMessage(ServerMessage message) async {
    if (message is ErrorResponseMessage) {
      _done.completeError(
        buildExceptionFromErrorFields(message.fields),
        _trace,
      );
    } else if (message is AuthenticationMessage) {
      switch (message.type) {
        case AuthenticationMessageType.ok:
          break;
        case AuthenticationMessageType.md5Password:
          _initializeAuthenticate(message, AuthenticationScheme.md5);
          break;
        case AuthenticationMessageType.clearTextPassword:
          if (!_hasSecureTransport &&
              !connection._settings.sslMode.allowCleartextPassword) {
            _done.completeError(
              PgException(
                'Refused to send clear text password to server',
                severity: Severity.fatal,
              ),
              _trace,
            );
            return;
          }

          _initializeAuthenticate(message, AuthenticationScheme.clear);
          break;
        case AuthenticationMessageType.sasl:
          _initializeAuthenticate(message, AuthenticationScheme.scramSha256);
          break;
        case AuthenticationMessageType.saslContinue:
        case AuthenticationMessageType.saslFinal:
          _authenticator.onMessage(message);
          break;
        default:
          _done.completeError(PgException('Unhandled auth mechanism'), _trace);
      }
    } else if (message is ReadyForQueryMessage) {
      _done.complete();
    }
  }
}

/// Not exported from `package:postgres/postgres.dart`.
extension PgConnectionTransactionExt on PgConnectionImplementation {
  /// Whether the server reported an open (or failed) transaction block after
  /// the last completed statement.
  bool get isNotIdle => transactionStatus != TransactionStatus.idle;
}
