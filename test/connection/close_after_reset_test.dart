@TestOn('linux || mac-os')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:postgres/postgres.dart';
import 'package:test/test.dart';

void main() {
  late _Server server;

  setUp(() async => server = await _Server.start());
  tearDown(() => server.close());

  // The two adapters of a socket: the one of plain connections, and the one
  // under TLS. The second is used without the encryption, which it knows
  // nothing about.
  for (final (name, settings) in [
    ('Socket', ConnectionSettings(sslMode: SslMode.disable)),
    (
      'RawSocket',
      ConnectionSettings(
        sslMode: SslMode.require,
        tlsUpgrader: (channel, _) async => channel,
      ),
    ),
  ]) {
    group('A connection on a $name', () {
      test('completes closed after a reset', () async {
        final connection = await Connection.open(
          server.endpoint,
          settings: settings,
        );
        server.reset();
        await connection.closed.timeout(_soon);
      });

      test('completes closed after a reset in another error zone', () async {
        final uncaught = <Object>[];
        final connection = await _inZone(
          () => Connection.open(server.endpoint, settings: settings),
          uncaught,
        );
        server.reset();
        await connection.closed.timeout(_soon);
        await pumpEventQueue();
        expect(uncaught, isEmpty);
      });

      for (final force in [false, true]) {
        test('closes at once after a reset, force: $force', () async {
          final uncaught = <Object>[];
          final connection = await _inZone(
            () => Connection.open(server.endpoint, settings: settings),
            uncaught,
          );
          server.reset();
          await connection.close(force: force).timeout(_soon);
          await connection.closed.timeout(_soon);
          await pumpEventQueue();
          expect(uncaught, isEmpty);
        });
      }

      test('force closes during a write the server does not read', () async {
        final connection = await Connection.open(
          server.endpoint,
          settings: settings,
        );
        server.stopReading();
        final statement = expectLater(
          connection.execute('SELECT 1 -- ${'x' * (32 << 20)}'),
          throwsA(isA<ConnectionClosedException>()),
        );
        await Future<void>.delayed(Duration(milliseconds: 100));
        await connection.close(force: true).timeout(_soon);
        await connection.closed.timeout(_soon);
        await statement;
      });
    });
  }

  group('A pool', () {
    Future<Pool> open() async {
      final pool = Pool<void>.withEndpoints([
        server.endpoint,
      ], settings: PoolSettings(sslMode: SslMode.disable));
      await pool.withConnection((_) async {});
      return pool;
    }

    for (final noticed in [false, true]) {
      final when = noticed ? 'noticed' : 'not noticed yet';

      test('closes after a reset $when', () async {
        final pool = await open();
        server.reset();
        if (noticed) await Future<void>.delayed(Duration(milliseconds: 100));
        await pool.close().timeout(_soon);
      });

      test('closes after a reset $when of a connection opened '
          'in another error zone', () async {
        final uncaught = <Object>[];
        final pool = await _inZone(open, uncaught);
        server.reset();
        if (noticed) await Future<void>.delayed(Duration(milliseconds: 100));
        await pool.close().timeout(_soon);
        await pumpEventQueue();
        expect(uncaught, isEmpty);
      });
    }
  });
}

const _soon = Duration(seconds: 5);

/// Runs [body] in an error zone of its own, as `package:shelf` does with its
/// handlers. The errors nobody handles there are added to [uncaught].
Future<T> _inZone<T>(Future<T> Function() body, List<Object> uncaught) {
  final result = Completer<T>();
  runZonedGuarded(
    () => body().then(result.complete),
    (error, _) =>
        result.isCompleted ? uncaught.add(error) : result.completeError(error),
  );
  return result.future;
}

/// Answers the SSL request and the startup message, and nothing after.
class _Server {
  final ServerSocket _listener;
  final _clients = <(Socket, StreamSubscription<Uint8List>)>[];

  _Server._(this._listener) {
    _listener.listen((client) {
      // A client that was reset reports it here.
      client.done.ignore();
      _clients.add((
        client,
        client.listen((data) {
          if (data.length == 8) {
            client.add([0x53]); // The SSL request: accept it.
          } else if (data[0] == 0) {
            client.add([
              82, 0, 0, 0, 8, 0, 0, 0, 0, // AuthenticationOk.
              90, 0, 0, 0, 5, 73, // ReadyForQuery, idle.
            ]);
          }
        }, onError: (_) {}),
      ));
    });
  }

  static Future<_Server> start() async =>
      _Server._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));

  Endpoint get endpoint =>
      Endpoint(host: '127.0.0.1', port: _listener.port, database: 'postgres');

  void stopReading() {
    for (final (_, subscription) in _clients) {
      subscription.pause();
    }
  }

  /// Ends the connections with an RST, as a server that crashed does.
  void reset() {
    for (final (client, _) in _clients) {
      // SO_LINGER {on, 0 seconds}: closing sends an RST and not a FIN.
      client.setRawOption(
        RawSocketOption(
          RawSocketOption.levelSocket,
          Platform.isLinux ? 13 : 0x80,
          Int32List.fromList([1, 0]).buffer.asUint8List(),
        ),
      );
      client.destroy();
    }
    _clients.clear();
  }

  Future<void> close() async {
    for (final (client, _) in _clients) {
      client.destroy();
    }
    await _listener.close();
  }
}
