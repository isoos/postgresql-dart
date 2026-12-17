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

/// Opens the byte-level transport to the server described by [context].
///
/// The returned channel carries the raw PostgreSQL wire protocol, starting
/// with the startup message: the connector must have completed everything
/// that precedes it (connecting, SSL negotiation and the TLS handshake).
///
/// The connector is responsible for honoring [ConnectorContext.connectTimeout]
/// and for releasing the transport if it fails. Closing the channel's sink
/// must close the transport in both directions.
///
/// It is also used to open the short-lived channel that sends a cancel
/// request.
typedef Connector = Future<ConnectorResult> Function(ConnectorContext context);

/// The endpoint and the settings a [Connector] opens a transport for.
final class ConnectorContext {
  /// The server to connect to.
  final Endpoint endpoint;

  final ResolvedConnectionSettings _resolved;

  ConnectorContext(this.endpoint, ConnectionSettings? settings)
    : _resolved = settings is ResolvedConnectionSettings
          ? settings
          : ResolvedConnectionSettings(settings, null);

  /// The settings of the connection, with the defaults applied.
  ConnectionSettings get settings => _resolved;

  /// The [SslMode] of the connection.
  SslMode get sslMode => _resolved.sslMode;

  /// The [SecurityContext] to use for TLS, if any.
  SecurityContext? get securityContext => _resolved.securityContext;

  /// The maximum time to spend on opening the transport, including the TLS
  /// handshake.
  Duration get connectTimeout => _resolved.connectTimeout;

  /// The TCP keep-alive settings of the socket.
  KeepAliveSettings get keepAlive => _resolved.keepAlive;
}

/// The transport opened by a [Connector].
final class ConnectorResult {
  /// The bytes of the PostgreSQL wire protocol, in both directions.
  final StreamChannel<List<int>> channel;

  /// Whether [channel] is protected by TLS.
  ///
  /// Authentication uses this to refuse sending a cleartext password over an
  /// insecure channel, and to offer channel binding.
  final bool isSecure;

  ConnectorResult(this.channel, {required this.isSecure});
}

/// Adapts [socket] (a [RawSocket], including a [RawSecureSocket]) to a channel
/// of bytes, like a `Socket` would be.
///
/// If [subscription] is given, it is the existing subscription to the events of
/// [socket] (as passed to [BaseConnector.upgradeToTls]), which is taken over.
/// Closing the channel's sink or cancelling its stream closes the socket.
StreamChannel<List<int>> rawSocketChannel(
  RawSocket socket, {
  StreamSubscription<RawSocketEvent>? subscription,
}) {
  if (subscription != null) {
    socket.writeEventsEnabled = false;
  }
  final (stream, sink) = adaptRawSocket(socket, subscription: subscription);
  return StreamChannel<List<int>>(stream, sink);
}

/// The default [Connector]: opens a TCP or Unix-domain socket, negotiates SSL
/// according to [SslMode], and upgrades the socket to TLS.
///
/// Extend it and override [upgradeToTls] to customize the TLS handshake (or to
/// replace it with a TLS implementation that is not `dart:io`'s), and pass the
/// instance to [ConnectionSettings.connector]. Use a single instance
/// for all connections: the pool only reuses connections whose settings carry
/// an equal connector.
///
/// ```dart
/// class AlpnConnector extends BaseConnector {
///   @override
///   Future<StreamChannel<List<int>>> upgradeToTls(
///     RawSocket socket,
///     StreamSubscription<RawSocketEvent> subscription,
///     ConnectorContext context,
///   ) async => rawSocketChannel(
///     await RawSecureSocket.secure(
///       socket,
///       subscription: subscription,
///       context: context.securityContext,
///       supportedProtocols: ['postgresql'],
///     ),
///   );
/// }
/// ```
///
/// A native TLS implementation gets the encrypted bytes with
/// [rawSocketChannel], and returns the decrypted ones:
///
/// ```dart
/// class NativeTlsConnector extends BaseConnector {
///   @override
///   Future<StreamChannel<List<int>>> upgradeToTls(
///     RawSocket socket,
///     StreamSubscription<RawSocketEvent> subscription,
///     ConnectorContext context,
///   ) async {
///     final ciphertext = rawSocketChannel(socket, subscription: subscription);
///     return await NativeTls.handshake(ciphertext, context.endpoint.host);
///   }
/// }
/// ```
class BaseConnector {
  const BaseConnector();

  /// Opens the transport. Pass `BaseConnector().call` (or just the instance)
  /// as [ConnectionSettings.connector].
  Future<ConnectorResult> call(ConnectorContext context) {
    final endpoint = context.endpoint;
    final address = endpoint.isUnixSocket
        ? InternetAddress(endpoint.host, type: InternetAddressType.unix)
        : endpoint.host;
    if (context.sslMode == SslMode.disable) {
      return _openPlain(address, context);
    }
    return _openSecure(address, context);
  }

  /// Upgrades [socket] to TLS, after the server accepted the SSL request, and
  /// returns the channel of the decrypted bytes.
  ///
  /// [subscription] is the subscription that is listening to [socket]: hand it
  /// to [RawSecureSocket.secure], or to [rawSocketChannel] to get the encrypted
  /// bytes as a channel for another TLS implementation. Either takes ownership
  /// of it.
  ///
  /// The default verifies the certificate according to
  /// [ConnectorContext.sslMode] and [ConnectorContext.securityContext]. Another
  /// implementation is responsible for the same verification.
  ///
  /// The caller bounds the handshake by [ConnectorContext.connectTimeout] and
  /// closes [socket] when it times out, so an override does not need to: the
  /// implementation should fail when the encrypted channel closes. Closing the
  /// returned channel's sink must close the [socket].
  Future<StreamChannel<List<int>>> upgradeToTls(
    RawSocket socket,
    StreamSubscription<RawSocketEvent> subscription,
    ConnectorContext context,
  ) async {
    final secureSocket = await RawSecureSocket.secure(
      socket,
      subscription: subscription,
      context: context.securityContext,
      onBadCertificate: context.sslMode.ignoreCertificateIssues
          ? (_) => true
          : (c) => throw BadCertificateException(c),
    );
    // The secure socket owns the subscription now.
    secureSocket.writeEventsEnabled = false;
    return rawSocketChannel(secureSocket);
  }

  Future<ConnectorResult> _openPlain(
    Object address,
    ConnectorContext context,
  ) async {
    final socket = await Socket.connect(
      address,
      context.endpoint.port,
      timeout: context.connectTimeout,
    );

    if (!context.endpoint.isUnixSocket) {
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
      applyKeepAlive(socket, context.keepAlive);
    }

    // Sockets are single-subscription streams: expose it as a new stream.
    final adaptedStream = async.SubscriptionStream<Uint8List>(
      // ignore: cancel_subscriptions
      socket.listen(null),
    );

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

    return ConnectorResult(
      StreamChannel<List<int>>(adaptedStream, outgoingSocket),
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
    ConnectorContext context,
  ) async {
    final connectTimeout = context.connectTimeout;
    final raw = await RawSocket.connect(
      address,
      context.endpoint.port,
      timeout: connectTimeout,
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
        applyKeepAliveRaw(raw, context.keepAlive);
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

      final byte = await sslCompleter.future.timeout(connectTimeout);
      if (byte != $S) {
        // This server does not support SSL
        throw PgException(
          'Server does not support SSL, but it was required (default configuration). '
          'To disable secure connections, use `ConnectionSettings(sslMode: SslMode.disable)`.',
        );
      }

      // SSL is supported, upgrade!
      final secureFuture = upgradeToTls(raw, subscription, context);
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
          connectTimeout,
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
      unawaited(subscription?.cancel() ?? Future<void>.value());
      rethrow;
    }
  }
}
