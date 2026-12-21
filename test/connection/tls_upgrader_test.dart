import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:postgres/postgres.dart';
import 'package:postgres/src/connection/resolved_settings.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

class _MarkerException implements Exception {}

void main() {
  test(
    'tlsUpgrader can return the channel of another TLS implementation',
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
          tlsUpgrader: (encrypted, _) async => encrypted,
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

  test('tlsUpgrader is used for the TLS upgrade', () async {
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

    TlsUpgradeContext? seen;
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
          tlsUpgrader: (encrypted, context) async {
            seen = context;
            throw _MarkerException();
          },
        ),
      ),
      throwsA(isA<_MarkerException>()),
    );

    expect(seen!.endpoint, same(endpoint));
    expect(seen!.sslMode, SslMode.verifyFull);
    // The failed upgrade must not leak the socket.
    await serverSideClosed.future.timeout(Duration(seconds: 5));
  });

  test('tlsUpgrader is not used without SSL', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((socket) => socket.destroy());
    addTearDown(server.close);

    var called = false;
    await expectLater(
      Connection.open(
        Endpoint(
          host: 'localhost',
          port: server.port,
          database: 'dart_test',
          username: 'postgres',
        ),
        settings: ConnectionSettings(
          sslMode: SslMode.disable,
          tlsUpgrader: (encrypted, _) async {
            called = true;
            return encrypted;
          },
        ),
      ),
      throwsA(anything),
    );
    expect(called, isFalse);
  });

  Endpoint endpointOf(ServerSocket server) => Endpoint(
    host: 'localhost',
    port: server.port,
    database: 'dart_test',
    username: 'postgres',
  );

  test('tlsUpgrader is also used for cancel requests', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final cancelRequest = Completer<List<int>>();
    server.listen((socket) {
      var sslAnswered = false;
      var started = false;
      socket.listen((data) {
        if (!sslAnswered) {
          // The SSL request: accept it.
          sslAnswered = true;
          socket.add([0x53]);
          return;
        }
        final code = ByteData.sublistView(
          Uint8List.fromList(data),
        ).getUint32(4);
        if (code == 80877102) {
          if (!cancelRequest.isCompleted) cancelRequest.complete(data);
          socket.destroy();
          return;
        }
        // Authenticate on the startup message, then never answer a query.
        if (started) return;
        started = true;
        final reply = BytesBuilder()
          ..add([0x52, 0, 0, 0, 8, 0, 0, 0, 0]) // AuthenticationOk
          ..add([0x4b, 0, 0, 0, 12, 0, 0, 0, 42, 0, 0, 0, 7]) // BackendKeyData
          ..add([0x5a, 0, 0, 0, 5, 0x49]); // ReadyForQuery (idle)
        socket.add(reply.takeBytes());
      }, onError: (_) {});
    });
    addTearDown(server.close);

    var upgrades = 0;
    final connection = await Connection.open(
      endpointOf(server),
      settings: ConnectionSettings(
        sslMode: SslMode.require,
        queryTimeout: Duration(milliseconds: 200),
        tlsUpgrader: (encrypted, _) async {
          upgrades++;
          return encrypted;
        },
      ),
    );
    addTearDown(() => connection.close(force: true));
    expect(upgrades, 1);

    unawaited(
      connection.execute('SELECT 1').then<void>((_) {}, onError: (_) {}),
    );

    // The cancel request arrives on a second connection that was upgraded too.
    final data = await cancelRequest.future.timeout(Duration(seconds: 5));
    final view = ByteData.sublistView(Uint8List.fromList(data));
    expect(view.getUint32(8), 42);
    expect(view.getUint32(12), 7);
    expect(upgrades, 2);
  });

  test('a server that does not support SSL is rejected', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((socket) {
      socket.listen((_) {
        socket.add([0x4e]); // 'N'
      }, onError: (_) {});
    });
    addTearDown(server.close);

    await expectLater(
      Connection.open(
        endpointOf(server),
        settings: ConnectionSettings(sslMode: SslMode.require),
      ),
      throwsA(
        isA<PgException>().having(
          (e) => e.message,
          'message',
          contains('does not support SSL'),
        ),
      ),
    );
  });

  test('an unexpected reply to the SSL request is rejected', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((socket) {
      socket.listen((_) {
        socket.add([0x53, 0x53]);
      }, onError: (_) {});
    });
    addTearDown(server.close);

    await expectLater(
      Connection.open(
        endpointOf(server),
        settings: ConnectionSettings(sslMode: SslMode.require),
      ),
      throwsA(
        isA<PgException>().having(
          (e) => e.message,
          'message',
          contains('unknown byte stream'),
        ),
      ),
    );
  });

  test('a tlsUpgrader that never completes times out', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final serverSideClosed = Completer<void>();
    server.listen((socket) {
      socket.listen(
        (_) => socket.add([0x53]),
        onDone: serverSideClosed.complete,
        onError: (_) => serverSideClosed.complete(),
      );
    });
    addTearDown(server.close);

    await expectLater(
      Connection.open(
        endpointOf(server),
        settings: ConnectionSettings(
          sslMode: SslMode.require,
          connectTimeout: Duration(milliseconds: 300),
          tlsUpgrader: (encrypted, _) =>
              Completer<StreamChannel<List<int>>>().future,
        ),
      ),
      throwsA(isA<TimeoutException>()),
    );
    await serverSideClosed.future.timeout(Duration(seconds: 5));
  });

  test('a tlsUpgrader sees the encrypted stream closed on timeout', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((socket) {
      socket.listen((_) => socket.add([0x53]), onError: (_) {});
    });
    addTearDown(server.close);

    final streamDone = Completer<void>();
    await expectLater(
      Connection.open(
        endpointOf(server),
        settings: ConnectionSettings(
          sslMode: SslMode.require,
          connectTimeout: Duration(milliseconds: 300),
          tlsUpgrader: (encrypted, _) {
            encrypted.stream.listen(null, onDone: streamDone.complete);
            return Completer<StreamChannel<List<int>>>().future;
          },
        ),
      ),
      throwsA(isA<TimeoutException>()),
    );
    await streamDone.future.timeout(Duration(seconds: 5));
  });

  test('a tlsUpgrader that completes after the timeout is closed', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((socket) {
      socket.listen((_) => socket.add([0x53]), onError: (_) {});
    });
    addTearDown(server.close);

    final late = Completer<StreamChannel<List<int>>>();
    final closed = Completer<void>();
    await expectLater(
      Connection.open(
        endpointOf(server),
        settings: ConnectionSettings(
          sslMode: SslMode.require,
          connectTimeout: Duration(milliseconds: 300),
          tlsUpgrader: (encrypted, _) => late.future,
        ),
      ),
      throwsA(isA<TimeoutException>()),
    );
    final controller = StreamController<List<int>>();
    final sink = StreamController<List<int>>();
    sink.stream.listen(null, onDone: closed.complete);
    late.complete(StreamChannel<List<int>>(controller.stream, sink.sink));
    await closed.future.timeout(Duration(seconds: 5));
  });

  test('connect, SSL request and upgrade share the connect timeout', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((socket) {
      socket.listen((_) async {
        await Future<void>.delayed(Duration(milliseconds: 400));
        try {
          socket.add([0x53]);
        } catch (_) {}
      }, onError: (_) {});
    });
    addTearDown(server.close);

    final stopwatch = Stopwatch()..start();
    await expectLater(
      Connection.open(
        endpointOf(server),
        settings: ConnectionSettings(
          sslMode: SslMode.require,
          connectTimeout: Duration(milliseconds: 600),
          // Would wait for another full timeout if the budget was not shared.
          tlsUpgrader: (encrypted, _) =>
              Completer<StreamChannel<List<int>>>().future,
        ),
      ),
      throwsA(isA<TimeoutException>()),
    );
    expect(stopwatch.elapsed, lessThan(Duration(milliseconds: 950)));
  });

  group('ResolvedConnectionSettings tlsUpgrader', () {
    Future<StreamChannel<List<int>>> upgrader(
      StreamChannel<List<int>> encrypted,
      TlsUpgradeContext context,
    ) async => encrypted;

    test('is null by default and matches', () {
      // Shared, as default `TypeRegistry()` instances are never equal.
      final settings = ConnectionSettings(typeRegistry: TypeRegistry());
      final a = ResolvedConnectionSettings(settings, null);
      final b = ResolvedConnectionSettings(settings, null);
      expect(a.tlsUpgrader, isNull);
      expect(a.isMatchingConnection(b), isTrue);
    });

    test('is taken from the fallback', () {
      final resolved = ResolvedConnectionSettings(
        ConnectionSettings(),
        ConnectionSettings(tlsUpgrader: upgrader),
      );
      expect(resolved.tlsUpgrader, upgrader);
    });

    test('different upgraders do not match', () {
      final typeRegistry = TypeRegistry();
      final a = ResolvedConnectionSettings(
        ConnectionSettings(tlsUpgrader: upgrader, typeRegistry: typeRegistry),
        null,
      );
      final b = ResolvedConnectionSettings(
        ConnectionSettings(
          tlsUpgrader: (encrypted, _) async => encrypted,
          typeRegistry: typeRegistry,
        ),
        null,
      );
      final c = ResolvedConnectionSettings(
        ConnectionSettings(tlsUpgrader: upgrader, typeRegistry: typeRegistry),
        null,
      );
      expect(a.isMatchingConnection(b), isFalse);
      expect(a.isMatchingConnection(c), isTrue);
    });
  });
}
