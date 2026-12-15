import 'dart:async';
import 'dart:io';

import 'package:postgres/postgres.dart';
import 'package:test/test.dart';

import '../support/docker.dart';

void main() {
  withPostgresServer('pool connect timeout leak', (server) {
    // A proxy that delays before ever connecting to the real server, so a
    // short pool connectTimeout fires first.
    // Returns the proxy's port and a completer that resolves once the real
    // (delayed) connection to Postgres is closed.
    Future<(int port, Completer<void> realSocketClosed)> startDelayingProxy(
      Duration delay,
    ) async {
      final serverSocket = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(serverSocket.close);

      final realSocketClosed = Completer<void>();
      serverSocket.listen((socket) async {
        await Future<void>.delayed(delay);
        final real = await Socket.connect(
          InternetAddress.loopbackIPv4,
          await server.port,
        );
        real.listen(
          socket.add,
          onDone: () {
            socket.destroy();
            if (!realSocketClosed.isCompleted) realSocketClosed.complete();
          },
          onError: (_) {
            socket.destroy();
            if (!realSocketClosed.isCompleted) realSocketClosed.complete();
          },
        );
        socket.listen(
          real.add,
          onDone: real.destroy,
          onError: (_) => real.destroy(),
        );
      });

      return (serverSocket.port, realSocketClosed);
    }

    Future<Pool> openPool(int proxyPort) async {
      final endpoint = await server.endpoint();
      return Pool.withEndpoints(
        [
          Endpoint(
            host: endpoint.host,
            port: proxyPort,
            database: endpoint.database,
            username: endpoint.username,
            password: endpoint.password,
          ),
        ],
        settings: PoolSettings(
          sslMode: SslMode.disable,
          connectTimeout: Duration(milliseconds: 100),
        ),
      );
    }

    test(
      'a pool connect that times out does not leak the connection',
      () async {
        final (port, realSocketClosed) = await startDelayingProxy(
          Duration(milliseconds: 400),
        );
        final pool = await openPool(port);
        addTearDown(() => pool.close(force: true));

        // The proxy doesn't even start connecting upstream for 400ms, so the
        // 100ms connectTimeout fires first.
        await expectLater(
          pool.withConnection((c) => c.execute('SELECT 1')),
          throwsA(isA<TimeoutException>()),
        );

        // The upstream connection gets opened later by the proxy, but it must
        // not stay open: the abandoned client side has to be closed.
        await realSocketClosed.future.timeout(Duration(seconds: 5));
      },
    );

    test('Pool.close() does not hang after a timed-out connect', () async {
      final (port, realSocketClosed) = await startDelayingProxy(
        Duration(milliseconds: 400),
      );
      final pool = await openPool(port);

      await expectLater(
        pool.withConnection((c) => c.execute('SELECT 1')),
        throwsA(isA<TimeoutException>()),
      );
      await pool.close().timeout(Duration(seconds: 5));
      // Let the proxy finish its delayed upstream connect before teardown.
      await realSocketClosed.future.timeout(Duration(seconds: 5));
    });
  });
}
