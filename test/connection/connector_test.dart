import 'dart:async';
import 'dart:io';

import 'package:postgres/postgres.dart';
import 'package:postgres/src/connection/resolved_settings.dart';
import 'package:test/test.dart';

class _MarkerException implements Exception {}

class _RecordingConnector extends BaseConnector {
  ConnectorContext? context;
  RawSocket? socket;

  @override
  Future<RawSecureSocket> upgradeToTls(
    RawSocket socket,
    StreamSubscription<RawSocketEvent> subscription,
    ConnectorContext context,
  ) async {
    this.socket = socket;
    this.context = context;
    throw _MarkerException();
  }
}

void main() {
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
