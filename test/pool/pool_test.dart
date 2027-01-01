import 'dart:async';

import 'package:postgres/postgres.dart';
import 'package:test/test.dart';

import '../support/docker.dart';

void main() {
  withPostgresServer('generic', (server) {
    late Pool pool;

    setUp(() async {
      pool = Pool.withEndpoints([
        await server.endpoint(),
      ], settings: PoolSettings(maxConnectionCount: 8));

      // We can't write to the public schema by default in postgres 15, so
      // create one for this test.
      await pool.execute('CREATE SCHEMA IF NOT EXISTS test');
    });
    tearDown(() => pool.close());

    test('does not support channels', () {
      expect(
        pool.withConnection((c) async => c.channels.notify('foo')),
        throwsUnsupportedError,
      );
    });

    test('execute re-uses free connection', () async {
      // Clean connections are reused as-is, so all statements run in the same
      // backend process.
      final pid1 = (await pool.execute('SELECT pg_backend_pid()')).single[0];
      final pid2 = (await pool.execute('SELECT pg_backend_pid()')).single[0];
      expect(pid2, pid1);
    });

    test('executeAll returns a result for each statement', () async {
      final res = await pool.executeAll('SELECT 1 AS a; SELECT 2 AS b');
      expect(res.map((r) => r.single.single), [1, 2]);
      await pool.withConnection((c) async {
        final res = await c.executeAll('SELECT 3; SELECT 4');
        expect(res.map((r) => r.single.single), [3, 4]);
      });
    });

    test('can use transactions', () async {
      // The table can't be temporary because it needs to be visible across
      // connections.
      await pool.execute(
        'CREATE TABLE IF NOT EXISTS test.transactions (bar INTEGER);',
      );
      addTearDown(() => pool.execute('DROP TABLE test.transactions;'));

      final completeTransaction = Completer();
      final transaction = pool.runTx((session) async {
        await session.execute(
          'INSERT INTO test.transactions VALUES (1), (2), (3);',
        );
        await completeTransaction.future;
      });

      var rows = await pool.execute('SELECT * FROM test.transactions');
      expect(rows, isEmpty);

      completeTransaction.complete();
      await transaction;

      rows = await pool.execute('SELECT * FROM test.transactions');
      expect(rows, hasLength(3));
    });

    test('runTx started from a transaction callback after it ended can reuse '
        'its connection', () async {
      final singleConnectionPool = Pool.withEndpoints([
        await server.endpoint(),
      ], settings: PoolSettings(maxConnectionCount: 1));
      addTearDown(singleConnectionPool.close);

      final transactionEnded = Completer<void>();
      late Future<Result> later;
      await singleConnectionPool.runTx((s) async {
        later = transactionEnded.future.then(
          (_) => singleConnectionPool.runTx((s2) => s2.execute('SELECT 2')),
        );
      });
      transactionEnded.complete();

      expect(await later, [
        [2],
      ]);
    });

    test('can use prepared statements', () async {
      await pool.execute(
        'CREATE TABLE IF NOT EXISTS test.statements (bar INTEGER);',
      );
      addTearDown(() => pool.execute('DROP TABLE test.statements;'));

      final stmt = await pool.prepare('SELECT * FROM test.statements');
      expect(await stmt.run([]), isEmpty);

      await pool.execute('INSERT INTO test.statements VALUES (1), (2), (3);');

      expect(await stmt.run([]), hasLength(3));
      await stmt.dispose();
    });

    test('disables close()', () async {
      late Connection leakedConnection;

      await pool.withConnection((connection) async {
        expect(connection.isOpen, isTrue);
        await connection.close();
        expect(connection.isOpen, isTrue);

        leakedConnection = connection;
      });

      await pool.close();
      expect(pool.isOpen, isFalse);
      expect(leakedConnection.isOpen, isFalse);
    });
  });

  withPostgresServer('handles session errors', (server) {
    test('timeout unlocks pool', () async {
      final db = Pool.withEndpoints(
        [await server.endpoint()],
        settings: PoolSettings(
          maxConnectionCount: 1,
          connectTimeout: Duration(seconds: 3),
        ),
      );

      await expectLater(
        () => db.run((_) async {
          // NOTE: session is not used here
          await db.execute('SELECT 1');
        }),
        throwsA(isA<TimeoutException>()),
      );
    });

    test('run returns its value and the connection is reused', () async {
      final db = Pool.withEndpoints([
        await server.endpoint(),
      ], settings: PoolSettings(maxConnectionCount: 1));

      final pid1 = await db.run(
        (s) async => (await s.execute('SELECT pg_backend_pid()')).single[0],
      );
      final pid2 = await db.run(
        (s) async => (await s.execute('SELECT pg_backend_pid()')).single[0],
      );
      expect(pid1, pid2);
      await db.close();
    });

    test('run: the next caller does not get the rows of a statement given up '
        'on with `.timeout()`', () async {
      final db = Pool.withEndpoints([
        await server.endpoint(),
      ], settings: PoolSettings(maxConnectionCount: 1));
      addTearDown(db.close);

      await expectLater(
        db.run(
          (s) => s
              .execute("SELECT 'first' FROM pg_sleep(0.2)")
              .timeout(const Duration(milliseconds: 50)),
        ),
        throwsA(isA<TimeoutException>()),
      );
      expect((await db.execute("SELECT 'second'")).single.single, 'second');
    });

    test(
      'run leaving a transaction open throws and drops the connection',
      () async {
        final db = Pool.withEndpoints([
          await server.endpoint(),
        ], settings: PoolSettings(maxConnectionCount: 1));

        await expectLater(
          db.run((s) => s.execute('BEGIN')),
          throwsA(isA<PgException>()),
        );
        expect(await db.execute('SELECT 1'), hasLength(1));
        await db.close();
      },
    );

    test(
      'run throwing after BEGIN rethrows and drops the connection',
      () async {
        final db = Pool.withEndpoints([
          await server.endpoint(),
        ], settings: PoolSettings(maxConnectionCount: 1));

        await expectLater(
          db.run((s) async {
            await s.execute('BEGIN');
            throw StateError('boom');
          }),
          throwsA(isA<StateError>()),
        );
        expect(await db.execute('SELECT 1'), hasLength(1));
        await db.close();
      },
    );

    test('runTx after the server ended its idle transaction throws the server '
        'error and drops the connection', () async {
      final db = Pool.withEndpoints([
        await server.endpoint(),
      ], settings: PoolSettings(maxConnectionCount: 1));
      addTearDown(db.close);

      await expectLater(
        db.runTx((tx) async {
          await tx.execute(
            "SET LOCAL idle_in_transaction_session_timeout = '100ms'",
          );
          await Future<void>.delayed(const Duration(seconds: 1));
        }),
        throwsA(isA<ServerException>().having((e) => e.code, 'code', '25P03')),
      );
      expect(await db.execute('SELECT 1'), hasLength(1));
    });

    test('bad query does not lock up pool instance', () async {
      final db = Pool.withEndpoints([
        await server.endpoint(),
      ], settings: PoolSettings(maxConnectionCount: 1));

      for (var i = 0; i < 10; i++) {
        await expectLater(
          () => db.run((c) => c.execute('select x;')),
          throwsException,
        );
      }

      await db.execute('SELECT 1');
    });

    test('empty query does not lock up pool instance', () async {
      final db = Pool.withEndpoints([
        await server.endpoint(),
      ], settings: PoolSettings(maxConnectionCount: 1));

      await db.execute('-- test');
      expect(await db.execute('SELECT 1'), [
        [1],
      ]);
    });
  });

  withPostgresServer('limit pool connections', (server) {
    test('can limit concurrent connections', () async {
      final pool = Pool.withEndpoints([
        await server.endpoint(),
      ], settings: PoolSettings(maxConnectionCount: 2));
      addTearDown(pool.close);

      final completeFirstTwo = Completer();
      final didInvokeThird = Completer();

      // Take two connections
      unawaited(pool.withConnection((connection) => completeFirstTwo.future));
      unawaited(pool.withConnection((connection) => completeFirstTwo.future));

      // Creating a third one should block.

      unawaited(
        pool.withConnection((connection) async {
          didInvokeThird.complete();
        }),
      );

      await pumpEventQueue();
      expect(didInvokeThird.isCompleted, isFalse);

      completeFirstTwo.complete();
      await didInvokeThird.future;
    });
  });

  withPostgresServer('closes old connections', (server) {
    test('when new connection required it', () async {
      final pool = Pool.withEndpoints([
        await server.endpoint(),
      ], settings: PoolSettings(maxConnectionCount: 1));
      addTearDown(pool.close);

      final results = <int>{};
      final futures = <Future>{};
      for (var i = 0; i < 10; i++) {
        final f = pool.withConnection((c) async {
          await c.execute('SELECT $i');
          results.add(i);
        }, settings: PoolSettings(applicationName: 'x$i'));
        futures.add(f);
      }
      await Future.wait(futures);
      expect(results, hasLength(10));
    });
  });

  withPostgresServer('Connection settings', (server) {
    test('runs connection.onOpen callback', () async {
      final pool = Pool.withEndpoints(
        [await server.endpoint()],
        settings: PoolSettings(
          maxConnectionCount: 1,
          onOpen: (c) async {
            await c.execute('SET application_name TO myapp;');
          },
        ),
      );
      addTearDown(pool.close);

      final name = (await pool.execute('SHOW application_name;')).single.single;
      expect(name, 'myapp');
    });
  });

  group('force close', () {
    Future<Pool> openPool(PostgresServer server) async {
      final pool = Pool.withEndpoints([
        await server.endpoint(),
      ], settings: PoolSettings(maxConnectionCount: 1));
      addTearDown(pool.close);
      return pool;
    }

    Future<void> expectPoolClosesForcefully(Pool pool) async {
      await pool
          .close(force: true) //
          // If close takes too long, the test will fail (force=true would not be working correctly)
          // as it would be waiting for the query to finish
          .timeout(Duration(seconds: 1));
      expect(pool.isOpen, isFalse);
    }

    Future<void> runLongQuery(Session session) {
      // Callers stash this future and only look at it after also awaiting
      // some other async work (e.g. force-closing the pool) - ignore it here
      // so a rejection arriving in that gap isn't flagged as an unhandled
      // error by the zone before the caller gets a chance to.
      return session.execute('select pg_sleep(10) from pg_stat_activity;')
        ..ignore();
    }

    withPostgresServer('pool session', (server) {
      test('pool session', () async {
        final pool = await openPool(server);
        final started = Completer();
        // Ignored for the same reason as runLongQuery.
        final rs = pool.run((s) async {
          started.complete();
          await runLongQuery(s);
        })..ignore();
        // let it start
        await started.future;
        await Future.delayed(const Duration(milliseconds: 100));
        await expectPoolClosesForcefully(pool);

        await expectLater(() => rs, throwsA(isA<PgException>()));
      });
    });

    withPostgresServer('tx session', (server) {
      test('tx', () async {
        final pool = await openPool(server);
        final started = Completer();
        // Ignored for the same reason as runLongQuery.
        final rs = pool.runTx((s) async {
          started.complete();
          await runLongQuery(s);
        })..ignore();
        // let it start
        await started.future;
        await Future.delayed(const Duration(milliseconds: 100));
        await expectPoolClosesForcefully(pool);

        await expectLater(() => rs, throwsA(isA<PgException>()));
      });
    });

    withPostgresServer('inner connection close', (server) {
      test('connection from inside withConnection', () async {
        final pool = await openPool(server);
        final rs = pool.withConnection((c) async {
          await Future.wait([
            Future.delayed(
              Duration(milliseconds: 200),
              () => c.close(force: true),
            ),
            runLongQuery(c),
          ]);
        });
        await expectLater(() => rs, throwsA(isA<PgException>()));
      });
    });
  });
}
