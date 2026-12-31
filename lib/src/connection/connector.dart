import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:async/async.dart' as async;
import 'package:charcode/ascii.dart';
import 'package:stream_channel/stream_channel.dart';

import '../../postgres.dart';
import 'keep_alive.dart';
import 'raw_socket_stream.dart';
import 'resolved_settings.dart';

/// Opens the transport to [endpoint]: connects, negotiates SSL according to
/// the SSL mode and upgrades to TLS. Also used for cancel requests.
Future<ConnectorResult> openTransport(
  Endpoint endpoint,
  ResolvedConnectionSettings settings,
) {
  final address = endpoint.isUnixSocket
      ? InternetAddress(endpoint.host, type: InternetAddressType.unix)
      : endpoint.host;
  if (settings.sslMode == SslMode.disable) {
    return _openPlain(address, endpoint, settings);
  }
  return _openSecure(address, endpoint, settings);
}

/// The transport opened by [openTransport].
final class ConnectorResult {
  /// The bytes of the wire protocol, starting with the startup message.
  final StreamChannel<List<int>> channel;

  /// Whether [channel] is protected by TLS.
  final bool isSecure;

  ConnectorResult(this.channel, {required this.isSecure});
}

/// Adapts [socket] to a channel of bytes. A given [subscription] to its events
/// is taken over. Closing the sink or cancelling the stream closes the socket.
StreamChannel<List<int>> _rawSocketChannel(
  RawSocket socket, {
  StreamSubscription<RawSocketEvent>? subscription,
}) {
  socket.writeEventsEnabled = false;
  final (stream, sink) = adaptRawSocket(socket, subscription: subscription);
  return StreamChannel<List<int>>(stream, sink);
}

/// The default `dart:io` TLS upgrade.
Future<StreamChannel<List<int>>> _upgradeToTls(
  RawSocket socket,
  StreamSubscription<RawSocketEvent> subscription,
  ResolvedConnectionSettings settings,
) async {
  final secureSocket = await RawSecureSocket.secure(
    socket,
    subscription: subscription,
    context: settings.securityContext,
    onBadCertificate: settings.sslMode.ignoreCertificateIssues
        ? (_) => true
        : (c) => throw BadCertificateException(c),
  );
  // The secure socket owns the subscription now.
  return _rawSocketChannel(secureSocket);
}

Future<ConnectorResult> _openPlain(
  Object address,
  Endpoint endpoint,
  ResolvedConnectionSettings settings,
) async {
  final socket = await Socket.connect(
    address,
    endpoint.port,
    timeout: settings.connectTimeout,
  );

  if (!endpoint.isUnixSocket) {
    try {
      try {
        // Disable Nagle's algorithm before the first write. The VM reports a
        // failure to set it by throwing, never by returning false.
        socket.setOption(SocketOption.tcpNoDelay, true);
      } on UnsupportedError {
        // Some socket implementations do not support this option.
      }
      applyKeepAlive(socket, settings.keepAlive);
    } catch (_) {
      // No channel owns the socket yet if configuring it fails.
      socket.destroy();
      rethrow;
    }
  }

  // Sockets are single-subscription streams: expose it as a new stream.
  final adaptedStream = async.SubscriptionStream<Uint8List>(
    // ignore: cancel_subscriptions
    socket.listen(null),
  );

  // The socket is not the sink itself, as its `close()` and `done` fail when
  // the server resets the connection. That error does not reach another error
  // zone than the one that opened the socket: awaited from there, they would
  // never complete. The stream already reports it.
  socket.done.ignore();
  final outgoing = StreamController<List<int>>(sync: true);
  // As per the stream channel's guarantees, closing the sink should close the
  // channel in both directions.
  outgoing.stream.listen(socket.add, onDone: socket.destroy);

  return ConnectorResult(
    StreamChannel<List<int>>(adaptedStream, outgoing.sink),
    isSecure: false,
  );
}

/// Opens a connection that is upgraded to TLS.
///
/// This works on a [RawSocket] that this function keeps hold of: unlike with
/// `SecureSocket.secure`, closing it at the deadline aborts a handshake that
/// the server never completes.
Future<ConnectorResult> _openSecure(
  Object address,
  Endpoint endpoint,
  ResolvedConnectionSettings settings,
) async {
  final connectTimeout = settings.connectTimeout;
  // The connect, the SSL request and the TLS upgrade share one deadline.
  final stopwatch = Stopwatch()..start();
  Duration remaining() {
    final left = connectTimeout - stopwatch.elapsed;
    return left.isNegative ? Duration.zero : left;
  }

  final raw = await RawSocket.connect(
    address,
    endpoint.port,
    timeout: connectTimeout,
  );
  final isUnixSocket = raw.address.type == InternetAddressType.unix;

  // `RawSocket` has no destroy: closing it also aborts a pending handshake.
  void destroy() => raw.close().then<void>((_) {}, onError: (_) {});

  StreamSubscription<RawSocketEvent>? subscription;
  // Set once the upgrader owns the socket and its subscription.
  StreamChannel<List<int>>? encrypted;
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

    final byte = await sslCompleter.future.timeout(remaining());
    if (byte != $S) {
      // This server does not support SSL
      throw PgException(
        'Server does not support SSL, but it was required (default configuration). '
        'To disable secure connections, use `ConnectionSettings(sslMode: SslMode.disable)`.',
      );
    }

    // SSL is supported, upgrade!
    final upgrader = settings.tlsUpgrader;
    final Future<StreamChannel<List<int>>> secureFuture;
    if (upgrader == null) {
      secureFuture = _upgradeToTls(raw, subscription, settings);
    } else {
      final channel = encrypted = _rawSocketChannel(
        raw,
        subscription: subscription,
      );
      secureFuture = upgrader(
        channel,
        TlsUpgradeContext(endpoint, settings.sslMode, settings.securityContext),
      );
    }
    // Closing `raw` at the deadline fails the handshake; if it still
    // succeeds, close the resulting socket instead of leaking it.
    var gaveUpOnHandshake = false;
    unawaited(
      secureFuture
          .then((c) {
            if (gaveUpOnHandshake) {
              c.sink.close().then<void>((_) {}, onError: (_) {});
            }
          })
          .catchError((_) {}),
    );
    final StreamChannel<List<int>> secureChannel;
    try {
      secureChannel = await secureFuture.timeout(
        remaining(),
        onTimeout: () {
          gaveUpOnHandshake = true;
          throw TimeoutException('SSL handshake timed out');
        },
      );
    } catch (_) {
      gaveUpOnHandshake = true;
      rethrow;
    }

    return ConnectorResult(secureChannel, isSecure: true);
  } catch (_) {
    // The connection hasn't been constructed yet, so its own cleanup can't
    // reach this socket. Close it here instead of leaking it.
    destroy();
    if (encrypted != null) {
      // The subscription belongs to the channel now: cancelling it would
      // swallow the done event that tells the upgrader to stop. Closing the
      // sink closes the channel in both directions.
      unawaited(encrypted.sink.close().then<void>((_) {}, onError: (_) {}));
    } else {
      unawaited(subscription?.cancel() ?? Future<void>.value());
    }
    rethrow;
  }
}
