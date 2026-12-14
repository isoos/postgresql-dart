import 'dart:async';
import 'dart:io';

import 'package:postgres/postgres.dart';
import 'package:test/test.dart';

import '../support/docker.dart';

void main() {
  withPostgresServer('pool connect timeout budget', (server) {
    /// Starts a pass-through TCP proxy to [server] and tracks how many
    /// connections the pool opens.
    ///
    /// When [onAccept] is provided, it runs for each accepted client socket
    /// (1-indexed) before connecting upstream; returning `false` destroys the
    /// client socket without opening an upstream connection.
    Future<
      ({
        Endpoint endpoint,
        int Function() connectCount,
        List<Completer<void>> upstreamClosed,
      })
    >
    startCountingProxy({Future<bool> Function(int index)? onAccept}) async {
      final serverSocket = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final openSockets = <Socket>[];
      final upstreamClosed = <Completer<void>>[];
      var closed = false;
      addTearDown(() async {
        closed = true;
        for (final s in openSockets) {
          s.destroy();
        }
        await serverSocket.close();
      });

      var count = 0;
      serverSocket.listen((client) async {
        final index = ++count;
        openSockets.add(client);
        final closedCompleter = Completer<void>();
        upstreamClosed.add(closedCompleter);
        if (onAccept != null) {
          final proceed = await onAccept(index);
          if (!proceed || closed) {
            client.destroy();
            if (!closedCompleter.isCompleted) closedCompleter.complete();
            return;
          }
        }
        final upstream = await Socket.connect(
          InternetAddress.loopbackIPv4,
          await server.port,
        );
        openSockets.add(upstream);
        void markClosed() {
          client.destroy();
          if (!closedCompleter.isCompleted) closedCompleter.complete();
        }

        upstream.listen(
          client.add,
          onDone: markClosed,
          onError: (_) => markClosed(),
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
        upstreamClosed: upstreamClosed,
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
          connectTimeout: Duration(milliseconds: 100),
        ),
      );
      addTearDown(() => pool.close(force: true));

      final pid1 = (await pool.execute('SELECT pg_backend_pid()')).single[0];
      // Mark the idle connection dirty so reuse will run resetSession().
      await pool.execute("SET application_name = 'dirty'");
      expect(proxy.connectCount(), 1);

      // Exhaust the entire connectTimeout inside the selector.
      selectorDelay = Duration(milliseconds: 150);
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
          connectTimeout: Duration(milliseconds: 80),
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
      while (stall.elapsedMilliseconds < 120) {}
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
          connectTimeout: Duration(milliseconds: 150),
          onOpen: (c) async {
            if (slowOnOpen) {
              await Future<void>.delayed(Duration(milliseconds: 350));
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

    test('connect outliving caller remaining budget is reused without opening '
        'duplicate connections', () async {
      final firstAccepted = Completer<void>();
      final releaseFirst = Completer<bool>();
      final proxy = await startCountingProxy(
        onAccept: (index) async {
          if (index == 1) {
            firstAccepted.complete();
            return await releaseFirst.future;
          }
          return true;
        },
      );
      addTearDown(() {
        if (!releaseFirst.isCompleted) releaseFirst.complete(false);
      });

      var delayNextSelector = true;
      const poolTimeout = Duration(milliseconds: 1200);
      final pool = Pool.withSelector(
        (_) async {
          if (delayNextSelector) {
            delayNextSelector = false;
            await Future<void>.delayed(Duration(milliseconds: 800));
          }
          return EndpointSelection(endpoint: proxy.endpoint);
        },
        settings: PoolSettings(
          maxConnectionCount: 1,
          sslMode: SslMode.disable,
          connectTimeout: poolTimeout,
        ),
      );
      addTearDown(() => pool.close(force: true));

      // Caller 1 spends ~800ms in the selector and starts the handshake with
      // ~400ms left.
      final caller1 = pool.execute('SELECT 1');
      // Attach an expectation right away so the error is never unhandled.
      final caller1Expect = expectLater(
        caller1,
        throwsA(
          isA<TimeoutException>().having(
            (e) => e.duration,
            'duration',
            poolTimeout,
          ),
        ),
      );

      // Caller 2 queues on the semaphore 200ms later, so it inherits ~200ms
      // remaining when caller 1 times out and must wait on the in-flight
      // connect rather than starting a second handshake.
      await Future<void>.delayed(Duration(milliseconds: 200));
      final caller2Expect = expectLater(
        pool.execute('SELECT 1'),
        throwsA(isA<TimeoutException>()),
      );

      await firstAccepted.future.timeout(Duration(seconds: 5));
      await caller1Expect;
      await caller2Expect;
      expect(proxy.connectCount(), 1);

      // Caller 3 waits on the in-flight connect and reuses it once it finishes
      // within the pool's own connectTimeout.
      final caller3 = pool.execute('SELECT 1');
      await Future<void>.delayed(Duration(milliseconds: 20));
      releaseFirst.complete(true);

      expect(await caller3, [
        [1],
      ]);
      expect(proxy.connectCount(), 1);
    });

    test('abandoned connect completing within pool connectTimeout stays idle '
        'for reuse and closes on pool.close()', () async {
      final firstAccepted = Completer<void>();
      final releaseFirst = Completer<bool>();
      final proxy = await startCountingProxy(
        onAccept: (index) async {
          if (index == 1) {
            firstAccepted.complete();
            return await releaseFirst.future;
          }
          return true;
        },
      );
      addTearDown(() {
        if (!releaseFirst.isCompleted) releaseFirst.complete(false);
      });

      var selectorDelay = Duration(milliseconds: 600);
      final opened = Completer<void>();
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
          onOpen: (_) async {
            if (!opened.isCompleted) opened.complete();
          },
        ),
      );
      addTearDown(() => pool.close(force: true));

      final caller1Expect = expectLater(
        pool.execute('SELECT 1'),
        throwsA(isA<TimeoutException>()),
      );
      await firstAccepted.future.timeout(Duration(seconds: 5));
      await caller1Expect;

      // Let the handshake finish while no caller is waiting.
      releaseFirst.complete(true);
      await opened.future.timeout(Duration(seconds: 5));
      await Future<void>.delayed(Duration(milliseconds: 50));
      expect(proxy.upstreamClosed.single.isCompleted, isFalse);

      selectorDelay = Duration.zero;
      expect(await pool.execute('SELECT 1'), [
        [1],
      ]);
      expect(proxy.connectCount(), 1);

      await pool.close();
      await proxy.upstreamClosed.single.future.timeout(Duration(seconds: 5));
    });

    test('Pool.close() waits for and closes an abandoned connect completing '
        'within pool connectTimeout', () async {
      final firstAccepted = Completer<void>();
      final releaseFirst = Completer<bool>();
      final proxy = await startCountingProxy(
        onAccept: (index) async {
          if (index == 1) {
            firstAccepted.complete();
            return await releaseFirst.future;
          }
          return true;
        },
      );
      addTearDown(() {
        if (!releaseFirst.isCompleted) releaseFirst.complete(false);
      });

      final pool = Pool.withSelector(
        (_) async {
          await Future<void>.delayed(Duration(milliseconds: 600));
          return EndpointSelection(endpoint: proxy.endpoint);
        },
        settings: PoolSettings(
          maxConnectionCount: 1,
          sslMode: SslMode.disable,
          connectTimeout: Duration(milliseconds: 1000),
        ),
      );
      addTearDown(() => pool.close(force: true));

      final caller1Expect = expectLater(
        pool.execute('SELECT 1'),
        throwsA(isA<TimeoutException>()),
      );
      await firstAccepted.future.timeout(Duration(seconds: 5));
      await caller1Expect;

      var closeDone = false;
      final closeFuture = pool.close().then((_) => closeDone = true);
      await Future<void>.delayed(Duration(milliseconds: 100));
      expect(closeDone, isFalse);

      releaseFirst.complete(true);
      await closeFuture.timeout(Duration(seconds: 5));
      await proxy.upstreamClosed.single.future.timeout(Duration(seconds: 5));
    });

    test(
      'failed abandoned connect releases connect lock for later callers',
      () async {
        final firstAccepted = Completer<void>();
        final releaseFirst = Completer<bool>();
        final proxy = await startCountingProxy(
          onAccept: (index) async {
            if (index == 1) {
              firstAccepted.complete();
              return await releaseFirst.future;
            }
            return true;
          },
        );
        addTearDown(() {
          if (!releaseFirst.isCompleted) releaseFirst.complete(false);
        });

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

        final caller1Expect = expectLater(
          pool.execute('SELECT 1'),
          throwsA(isA<TimeoutException>()),
        );
        await firstAccepted.future.timeout(Duration(seconds: 5));
        await caller1Expect;

        // Start caller 2 while the abandoned handshake is pending: it must wait
        // on the connect lock instead of opening a second socket early.
        selectorDelay = Duration.zero;
        var caller2Done = false;
        final caller2 = pool.execute('SELECT 1').then((r) {
          caller2Done = true;
          return r;
        });
        await Future<void>.delayed(Duration(milliseconds: 50));
        expect(caller2Done, isFalse);
        expect(proxy.connectCount(), 1);

        // Drop the in-flight handshake; caller 2 unblocks and opens a new one.
        releaseFirst.complete(false);
        expect(await caller2, [
          [1],
        ]);
        expect(proxy.connectCount(), 2);
      },
    );
  });
}
