import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:charcode/ascii.dart';
import 'package:meta/meta.dart';

import '../../postgres.dart';

/// A replacement for this package's connect and TLS upgrade, set as
/// [ConnectionSettings.connector].
///
/// A pool reuses a connection only for an equal connector. A connector with
/// fields, such as one per tenant, compares them in `==`:
///
/// ```dart
/// final class TenantConnector extends SocketConnector {
///   const TenantConnector(this.tenantId);
///
///   final String tenantId;
///
///   @override
///   Future<Socket> connect(SocketConnectorContext context) =>
///       connectAs(tenantId, context);
///
///   @override
///   bool operator ==(Object other) =>
///       other is TenantConnector && other.tenantId == tenantId;
///
///   @override
///   int get hashCode => tenantId.hashCode;
/// }
/// ```
abstract base class SocketConnector {
  const SocketConnector();

  /// Opens a socket to the server that [context] names.
  Future<Socket> connect(SocketConnectorContext context);
}

/// One connection attempt of a [SocketConnector].
///
/// The connector connects to [endpoint] and completes a TLS handshake that
/// honors [sslMode], unless it is [SslMode.disable]. The server expects an
/// SSLRequest first, which [requestSsl] sends. Postgres 17 and later also
/// accept a handshake without one, if it offers the `postgresql` ALPN
/// protocol.
///
/// ```dart
/// Future<Socket> connect(SocketConnectorContext context) async {
///   final socket = await Socket.connect(
///     context.endpoint.host,
///     context.endpoint.port,
///     timeout: context.timeout,
///   );
///   if (context.sslMode == SslMode.disable) {
///     return socket;
///   }
///   await context.requestSsl(socket);
///   return SecureSocket.secure(
///     socket,
///     host: context.endpoint.host,
///     onBadCertificate: context.sslMode.ignoreCertificateIssues
///         ? (_) => true
///         : (c) => throw BadCertificateException(c),
///   );
/// }
/// ```
///
/// The package treats the socket like one it opened itself, without
/// checking that it is encrypted:
///
/// - It sends a clear text password only over a [SecureSocket], which a
///   native TLS socket can implement, or with [SslMode.disable].
/// - It sets TCP_NODELAY and [ConnectionSettings.keepAlive] on a socket that
///   is not a Unix socket. A socket without them can throw an
///   [UnsupportedError] from `address`, `setOption` and `setRawOption`.
/// - The connector's errors reach the caller unchanged. The built-in TLS
///   throws a [BadCertificateException] for a rejected certificate.
///
/// The connector also opens the connection that cancels a running statement.
final class SocketConnectorContext {
  /// The server to connect to.
  ///
  /// [Endpoint.host] is a file path if [Endpoint.isUnixSocket] is true.
  final Endpoint endpoint;

  /// The TLS mode to honor.
  final SslMode sslMode;

  /// The time the package waits for the socket.
  ///
  /// The package destroys a socket returned later.
  final Duration timeout;

  @internal
  SocketConnectorContext({
    required this.endpoint,
    required this.sslMode,
    required this.timeout,
  });

  /// Sends an SSLRequest over [socket] and waits for the server to accept it.
  ///
  /// Throws the built-in TLS's [PgException] if the server refuses, and a
  /// [TimeoutException] after [timeout]. Destroys [socket] on failure.
  /// Afterwards only [SecureSocket.secure] can use [socket].
  Future<void> requestSsl(Socket socket) => negotiateSsl(socket, timeout);
}

/// Sends an SSLRequest over [socket] and waits up to [timeout] for the
/// server to accept it.
///
/// Returns the paused subscription that read the answer. Destroys [socket]
/// on failure.
Future<StreamSubscription<Uint8List>> negotiateSsl(
  Socket socket,
  Duration timeout,
) async {
  final answer = Completer<int>();
  // ignore: cancel_subscriptions
  final subscription = socket.listen(
    (data) {
      if (answer.isCompleted) {
        return;
      }
      if (data.length != 1) {
        answer.completeError(
          PgException(
            'Could not initialize SSL connection, received unknown byte stream.',
          ),
        );
        return;
      }
      answer.complete(data.first);
    },
    onDone: () {
      if (!answer.isCompleted) {
        answer.completeError(
          PgException(
            'Could not initialize SSL connection, connection closed during handshake.',
          ),
        );
      }
    },
    onError: (Object error, StackTrace stackTrace) {
      if (!answer.isCompleted) {
        answer.completeError(error, stackTrace);
      }
    },
  );
  try {
    socket.add(
      (ByteData(8)
            ..setUint32(0, 8)
            ..setUint32(4, 80877103))
          .buffer
          .asUint8List(),
    );
    if (await answer.future.timeout(timeout) != $S) {
      throw PgException(
        'Server does not support SSL, but it was required (default configuration). '
        'To disable secure connections, use `ConnectionSettings(sslMode: SslMode.disable)`.',
      );
    }
    return subscription..pause();
  } catch (_) {
    socket.destroy();
    unawaited(subscription.cancel());
    rethrow;
  }
}
