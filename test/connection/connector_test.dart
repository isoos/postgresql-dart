import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:postgres/postgres.dart';
import 'package:postgres/src/connection/resolved_settings.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

class _MarkerException implements Exception {}

class _RecordingConnector extends BaseConnector {
  ConnectorContext? context;
  RawSocket? socket;

  @override
  Future<StreamChannel<List<int>>> upgradeToTls(
    RawSocket socket,
    StreamSubscription<RawSocketEvent> subscription,
    ConnectorContext context,
  ) async {
    this.socket = socket;
    this.context = context;
    throw _MarkerException();
  }
}

/// A stand-in for a non-`dart:io` TLS implementation: it gets the channel of
/// the encrypted bytes and returns it unchanged.
class _PassthroughConnector extends BaseConnector {
  @override
  Future<StreamChannel<List<int>>> upgradeToTls(
    RawSocket socket,
    StreamSubscription<RawSocketEvent> subscription,
    ConnectorContext context,
  ) async => rawSocketChannel(socket, subscription: subscription);
}

void main() {
  test(
    'upgradeToTls can return the channel of another TLS implementation',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final startup = Completer<List<int>>();
      server.listen((socket) {
        var answered = false;
        socket.listen((data) {
          if (!answered) {
            // The SSL request: accept it.
            answered = true;
            socket.add([0x53]);
          } else if (!startup.isCompleted) {
            startup.complete(data);
            socket.destroy();
          }
        }, onError: (_) {});
      });
      addTearDown(server.close);

      final open = Connection.open(
        Endpoint(
          host: 'localhost',
          port: server.port,
          database: 'dart_test',
          username: 'postgres',
        ),
        settings: ConnectionSettings(
          sslMode: SslMode.require,
          connector: _PassthroughConnector().call,
        ),
      );
      unawaited(open.then<void>((_) {}, onError: (_) {}));

      // The startup message arrives through the returned channel: its protocol
      // version is 3.0.
      final data = await startup.future.timeout(Duration(seconds: 5));
      expect(
        ByteData.sublistView(Uint8List.fromList(data)).getUint32(4),
        196608,
      );
      await expectLater(open, throwsA(anything));
    },
  );

  test(
    'BaseConnector.upgradeToTls override is used for the TLS upgrade',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final serverSideClosed = Completer<void>();
      server.listen((socket) {
        // Accept the SSL request, then say nothing.
        socket.listen(
          (_) => socket.add([0x53]),
          onDone: serverSideClosed.complete,
          onError: (_) => serverSideClosed.complete(),
        );
      });
      addTearDown(server.close);

      final connector = _RecordingConnector();
      final endpoint = Endpoint(
        host: 'localhost',
        port: server.port,
        database: 'dart_test',
        username: 'postgres',
      );
      await expectLater(
        Connection.open(
          endpoint,
          settings: ConnectionSettings(
            sslMode: SslMode.verifyFull,
            connector: connector.call,
          ),
        ),
        throwsA(isA<_MarkerException>()),
      );

      expect(connector.context!.endpoint, same(endpoint));
      expect(connector.context!.sslMode, SslMode.verifyFull);
      // The failed upgrade must not leak the socket.
      await serverSideClosed.future.timeout(Duration(seconds: 5));
    },
  );

  test('a custom connector replaces the transport', () async {
    ConnectorContext? seen;
    await expectLater(
      Connection.open(
        Endpoint(host: 'unused', database: 'db', username: 'u'),
        settings: ConnectionSettings(
          connector: (context) async {
            seen = context;
            throw _MarkerException();
          },
        ),
      ),
      throwsA(isA<_MarkerException>()),
    );
    expect(seen!.endpoint.host, 'unused');
    expect(seen!.connectTimeout, Duration(seconds: 15));
  });

  group('ResolvedConnectionSettings connector', () {
    test('defaults to the BaseConnector and matches', () {
      // Shared, as default `TypeRegistry()` instances are never equal.
      final settings = ConnectionSettings(typeRegistry: TypeRegistry());
      final a = ResolvedConnectionSettings(settings, null);
      final b = ResolvedConnectionSettings(settings, null);
      expect(a.connector, const BaseConnector().call);
      expect(a.isMatchingConnection(b), isTrue);
    });

    test('is taken from the fallback', () {
      final connector = BaseConnector();
      final resolved = ResolvedConnectionSettings(
        ConnectionSettings(),
        ConnectionSettings(connector: connector.call),
      );
      expect(resolved.connector, connector.call);
    });

    test('different connectors do not match', () {
      final typeRegistry = TypeRegistry();
      final a = ResolvedConnectionSettings(
        ConnectionSettings(
          connector: _RecordingConnector().call,
          typeRegistry: typeRegistry,
        ),
        null,
      );
      final b = ResolvedConnectionSettings(
        ConnectionSettings(
          connector: _RecordingConnector().call,
          typeRegistry: typeRegistry,
        ),
        null,
      );
      expect(a.isMatchingConnection(b), isFalse);
      expect(a.isMatchingConnection(a), isTrue);
    });
  });
}
