import 'dart:async';
import 'dart:io';

import 'package:postgres/postgres.dart';
import 'package:test/test.dart';

import '../support/docker.dart';

void main() {
  withPostgresServer('pool connect timeout budget', (server) {
    /// Starts a pass-through TCP proxy to [server] and tracks how many
    /// connections the pool opens.
    Future<({Endpoint endpoint, int Function() connectCount})>
    startCountingProxy({Duration connectDelay = Duration.zero}) async {
      final serverSocket = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final openSockets = <Socket>[];
      addTearDown(() async {
        for (final s in openSockets) {
          s.destroy();
        }
        await serverSocket.close();
      });

      var count = 0;
      serverSocket.listen((client) async {
        count++;
        openSockets.add(client);
        if (connectDelay > Duration.zero) {
          await Future<void>.delayed(connectDelay);
        }
        final upstream = await Socket.connect(
          InternetAddress.loopbackIPv4,
          await server.port,
        );
        openSockets.add(upstream);
        upstream.listen(
          client.add,
          onDone: client.destroy,
          onError: (_) => client.destroy(),
        );
        client.listen(
          upstream.add,
          onDone: upstream.destroy,
          onError: (_) => upstream.destroy(),
        );
      });

      final real = await server.endpoint();
      return (
        endpoint: Endpoint(
          host: real.host,
          port: serverSocket.port,
          database: real.database,
          username: real.username,
          password: real.password,
        ),
        connectCount: () => count,
      );
    }

    test('exhausted connectTimeout after slow selector preserves dirty pooled '
        'connection and does not open a new one', () async {
      final proxy = await startCountingProxy();
      var selectorDelay = Duration.zero;
      final pool = Pool.withSelector(
        (_) async {
          if (selectorDelay > Duration.zero) {
            await Future<void>.delayed(selectorDelay);
          }
          return EndpointSelection(endpoint: proxy.endpoint);
        },
        settings: PoolSettings(
          maxConnectionCount: 1,
          sslMode: SslMode.disable,
          connectTimeout: Duration(milliseconds: 1000),
        ),
      );
      addTearDown(() => pool.close(force: true));

      final pid1 = (await pool.execute('SELECT pg_backend_pid()')).single[0];
      // Mark the idle connection dirty so reuse will run resetSession().
      await pool.execute("SET application_name = 'dirty'");
      expect(proxy.connectCount(), 1);

      // Exhaust the entire connectTimeout inside the selector.
      selectorDelay = Duration(milliseconds: 1500);
      try {
        await pool.execute('SELECT 1');
        fail('expected a TimeoutException');
      } on TimeoutException catch (e) {
        expect(e.duration, isNotNull);
        expect(e.duration!.isNegative, isFalse);
      }

      // No extra connection was opened and the healthy dirty connection was
      // not disposed.
      expect(proxy.connectCount(), 1);

      selectorDelay = Duration.zero;
      final pid2 = (await pool.execute('SELECT pg_backend_pid()')).single[0];
      expect(pid2, pid1);
      expect(proxy.connectCount(), 1);
    });

    test('event-loop stall past connectTimeout fails in semaphore wait and '
        'preserves dirty pooled connection', () async {
      final proxy = await startCountingProxy();
      final pool = Pool.withEndpoints(
        [proxy.endpoint],
        settings: PoolSettings(
          maxConnectionCount: 1,
          sslMode: SslMode.disable,
          connectTimeout: Duration(milliseconds: 1000),
        ),
      );
      addTearDown(() => pool.close(force: true));

      final pid1 = (await pool.execute('SELECT pg_backend_pid()')).single[0];
      expect(proxy.connectCount(), 1);

      final held = Completer<void>();
      final releaseHolder = Completer<void>();
      final holderFuture = pool.withConnection((c) async {
        await c.execute("SET application_name = 'dirty'");
        held.complete();
        await releaseHolder.future;
      });
      await held.future;

      final waiterFuture = pool.execute('SELECT 1');
      // End-to-end check of the semaphore path: block the event loop past
      // connectTimeout, then release the holder so the semaphore resolves
      // via microtask before the timeout timer fires.
      final stall = Stopwatch()..start();
      while (stall.elapsedMilliseconds < 1200) {}
      releaseHolder.complete();
      await holderFuture;

      try {
        await waiterFuture;
        fail('expected a TimeoutException');
      } on TimeoutException catch (e) {
        expect(e.message, 'Failed to acquire pool lock.');
      }

      expect(proxy.connectCount(), 1);
      final pid2 = (await pool.execute('SELECT pg_backend_pid()')).single[0];
      expect(pid2, pid1);
      expect(proxy.connectCount(), 1);
    });

    test('timeout during resetSession does not fall through to open a new '
        'connection', () async {
      final proxy = await startCountingProxy();
      var slowOnOpen = false;
      final pool = Pool.withEndpoints(
        [proxy.endpoint],
        settings: PoolSettings(
          maxConnectionCount: 1,
          sslMode: SslMode.disable,
          connectTimeout: Duration(milliseconds: 1000),
          onOpen: (c) async {
            if (slowOnOpen) {
              await Future<void>.delayed(Duration(milliseconds: 1500));
            }
          },
        ),
      );
      addTearDown(() => pool.close(force: true));

      await pool.execute("SET application_name = 'dirty'");
      expect(proxy.connectCount(), 1);

      // Next reuse triggers resetSession(), whose onOpen() exceeds the
      // remaining connectTimeout.
      slowOnOpen = true;
      try {
        await pool.execute('SELECT 1');
        fail('expected a TimeoutException');
      } on TimeoutException catch (e) {
        expect(e.duration, isNotNull);
        expect(e.duration!.isNegative, isFalse);
      }

      // Must not have fallen through into _connectLock to open a 2nd socket.
      expect(proxy.connectCount(), 1);

      // Pool remains healthy and opens a fresh connection on the next call.
      slowOnOpen = false;
      expect(await pool.execute('SELECT 1'), [
        [1],
      ]);
      expect(proxy.connectCount(), 2);
    });

    test('new connection gets the full connectTimeout after most of the '
        'budget is spent waiting', () async {
      // 600ms selector + 600ms handshake exceeds the 1000ms connectTimeout in
      // total, while each phase stays well within 1000ms on its own.
      final proxy = await startCountingProxy(
        connectDelay: Duration(milliseconds: 600),
      );
      var selectorDelay = Duration(milliseconds: 600);
      final pool = Pool.withSelector(
        (_) async {
          if (selectorDelay > Duration.zero) {
            await Future<void>.delayed(selectorDelay);
          }
          return EndpointSelection(endpoint: proxy.endpoint);
        },
        settings: PoolSettings(
          maxConnectionCount: 1,
          sslMode: SslMode.disable,
          connectTimeout: Duration(milliseconds: 1000),
        ),
      );
      addTearDown(() => pool.close(force: true));

      expect(await pool.execute('SELECT 1'), [
        [1],
      ]);
      expect(proxy.connectCount(), 1);

      selectorDelay = Duration.zero;
      expect(await pool.execute('SELECT 1'), [
        [1],
      ]);
      expect(proxy.connectCount(), 1);
    });

    test('per-call connectTimeout overrides the pool setting', () async {
      final proxy = await startCountingProxy(
        connectDelay: Duration(milliseconds: 800),
      );
      final pool = Pool.withEndpoints(
        [proxy.endpoint],
        settings: PoolSettings(
          maxConnectionCount: 1,
          sslMode: SslMode.disable,
          connectTimeout: Duration(seconds: 10),
        ),
      );
      addTearDown(() => pool.close(force: true));

      // The handshake takes ~800ms: too long for the 300ms per-call timeout,
      // well within the pool's 10s.
      final sw = Stopwatch()..start();
      await expectLater(
        pool.withConnection(
          (c) => c.execute('SELECT 1'),
          settings: ConnectionSettings(
            connectTimeout: Duration(milliseconds: 300),
          ),
        ),
        throwsA(
          isA<TimeoutException>().having(
            (e) => e.duration,
            'duration',
            Duration(milliseconds: 300),
          ),
        ),
      );
      expect(sw.elapsed, lessThan(Duration(seconds: 5)));
      // Let the proxy's delayed upstream connect finish before the server goes
      // away.
      await Future<void>.delayed(Duration(milliseconds: 700));
    });
  });
}
