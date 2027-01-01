import 'dart:async';

import 'package:async/async.dart';
import 'package:postgres/messages.dart';
import 'package:postgres/postgres.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

import '../support/docker.dart';

final _connectionSettings = ConnectionSettings(
  transformer: loggingTransformer('conn'),
  applicationName: 'test_app',
);

void main() {
  withPostgresServer('PgConnection', (server) {
    late Connection connection;

    setUp(() async {
      connection = await Connection.open(
        await server.endpoint(),
        settings: _connectionSettings,
      );
    });

    tearDown(() => connection.close());

    test('runtime parameters', () async {
      final p = connection.info.parameters;
      expect(p.applicationName, 'test_app');
    });

    test('run: concurrent sessions do not overlap', () async {
      final sw = Stopwatch()..start();
      final results = await Future.wait([
        for (var i = 0; i < 5; i++)
          connection.run(
            (s) async =>
                (await s.execute('SELECT $i, pg_sleep(0.1)')).single[0],
          ),
      ]);
      expect(results, [0, 1, 2, 3, 4]);
      // Serialized: at least the sum of the sleeps, not just the longest.
      expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(450));
    });

    test('run: session is closed after run returns', () async {
      late Session leaked;
      await connection.run((s) async => leaked = s);
      expect(leaked.isOpen, isFalse);
      await expectLater(
        leaked.execute('SELECT 1'),
        throwsA(isA<PgException>()),
      );
      await connection.execute('SELECT 1');
    });

    test(
      'run: refuses statements during runTx, and a closed connection',
      () async {
        await connection.runTx((tx) async {
          await expectLater(
            connection.run((s) => s.execute('SELECT 1')),
            throwsA(isA<PgException>()),
          );
        });
        await connection.run((s) => s.execute('SELECT 1'));
        await connection.close();
        await expectLater(
          connection.run((s) async {}),
          throwsA(isA<PgException>()),
        );
      },
    );

    test('run: requires an idle connection', () async {
      await connection.execute('BEGIN');
      await expectLater(
        connection.run((s) => s.execute('SELECT 1')),
        throwsA(isA<PgException>()),
      );
      await connection.execute('ROLLBACK');
      await connection.run((s) => s.execute('SELECT 1'));
    });

    test('run: concurrent calls check idleness under the lock', () async {
      final first = connection.run((s) => s.execute('BEGIN'));
      final second = connection.run((s) => s.execute('SELECT 1'));
      // `first` leaves a transaction open, `second` is refused or fails.
      await Future.wait([
        expectLater(first, throwsA(isA<PgException>())),
        expectLater(second, throwsA(isA<PgException>())),
      ]);
      await connection.execute('ROLLBACK');
      await connection.run((s) => s.execute('SELECT 1'));
    });

    test('run: leaving a transaction open throws', () async {
      await expectLater(
        connection.run((s) => s.execute('BEGIN')),
        throwsA(isA<PgException>()),
      );
      // The transaction is left untouched.
      expect(connection.transactionStatus, TransactionStatus.transaction);
      await connection.execute('ROLLBACK');
      await connection.run((s) => s.execute('SELECT 1'));
    });

    test('run: a throwing callback leaves its transaction alone', () async {
      await expectLater(
        connection.run((s) async {
          await s.execute('BEGIN');
          throw StateError('boom');
        }),
        throwsA(isA<StateError>()),
      );
      expect(connection.transactionStatus, TransactionStatus.transaction);
      await connection.execute('ROLLBACK');
      await connection.run((s) => s.execute('SELECT 1'));
    });

    test('run: calls do not interleave their statements', () async {
      final log = <String>[];
      await Future.wait([
        for (final name in ['a', 'b'])
          connection.run((s) async {
            await s.execute('BEGIN');
            log.add('$name:begin');
            await s.execute('SELECT pg_sleep(0.05)');
            await s.execute('COMMIT');
            log.add('$name:commit');
          }),
      ]);
      expect(log, ['a:begin', 'a:commit', 'b:begin', 'b:commit']);
    });

    for (final (name, delay) in [
      ('just called', Duration.zero),
      ('already sent', const Duration(milliseconds: 50)),
    ]) {
      test(
        'run: the next statement waits for one left behind, $name',
        () async {
          late Future<List<ResultRow>> left;
          await connection.run((s) async {
            left = s.execute("SELECT 'left' FROM pg_sleep(0.2)");
            if (delay > Duration.zero) await Future<void>.delayed(delay);
          });
          final next = await connection.execute("SELECT 'next'");
          expect(next.single.single, 'next');
          expect((await left).single.single, 'left');
        },
      );
    }

    test('run: returns without waiting for a statement left behind', () async {
      late Future<List<ResultRow>> left;
      final sw = Stopwatch()..start();
      await connection.run((s) async {
        left = s.execute("SELECT 'left' FROM pg_sleep(0.5)");
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      expect(sw.elapsed, lessThan(const Duration(milliseconds: 400)));
      expect((await left).single.single, 'left');
    });

    test('run: the next statement waits for one given up on with '
        '`.timeout()`', () async {
      await expectLater(
        connection.run(
          (s) => s
              .execute("SELECT 'left' FROM pg_sleep(0.2)")
              .timeout(const Duration(milliseconds: 50)),
        ),
        throwsA(isA<TimeoutException>()),
      );
      final next = await connection.execute("SELECT 'next'");
      expect(next.single.single, 'next');
    });

    test('run: the next statement times out waiting for one left behind, '
        'which still ends fine', () async {
      late Future<List<ResultRow>> left;
      await connection.run((s) async {
        left = s.execute("SELECT 'left' FROM pg_sleep(0.5)");
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await expectLater(
        connection.execute(
          "SELECT 'next'",
          timeout: const Duration(milliseconds: 100),
        ),
        throwsA(
          isA<PgException>().having(
            (e) => e.message,
            'message',
            contains('waiting for the connection'),
          ),
        ),
      );
      expect((await left).single.single, 'left');
      expect(connection.isOpen, isTrue);
      expect((await connection.execute("SELECT 'next'")).single.single, 'next');
    });

    test('run: the next statement waits for a stream left open', () async {
      final rows = <ResultRow>[];
      final streamDone = Completer<void>();
      await connection.run((s) async {
        final stmt = await s.prepare("SELECT 'left' FROM pg_sleep(0.3)");
        stmt.bind(null).listen(rows.add, onDone: streamDone.complete);
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      final next = await connection.execute("SELECT 'next'");
      expect(next.single.single, 'next');
      await streamDone.future;
      expect(rows.single.single, 'left');
    });

    test('run: a statement still queued when it returns is not sent', () async {
      await connection.execute('CREATE TEMP TABLE left_behind (v TEXT)');
      late Future<void> queued;
      await connection.run((s) async {
        unawaited(s.execute('SELECT pg_sleep(0.1)'));
        queued = expectLater(
          s.execute("INSERT INTO left_behind VALUES ('left')"),
          throwsA(isA<PgException>()),
        );
      });
      await queued;
      final next = await connection.execute('SELECT v FROM left_behind');
      expect(next, isEmpty);
    });

    test('run: close waits for a statement left behind', () async {
      final conn = await Connection.open(await server.endpoint());
      late Future<List<ResultRow>> left;
      await conn.run((s) async {
        left = s.execute("SELECT 'left' FROM pg_sleep(0.2)");
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await conn.close();
      expect((await left).single.single, 'left');
    });

    test('run: nested run on the same connection throws', () async {
      await expectLater(
        connection.run((s) => connection.run((s2) => s2.execute('SELECT 1'))),
        throwsA(isA<PgException>()),
      );
      await connection.run((s) => s.execute('SELECT 1'));
    });

    test('run: a callback that commits is fine', () async {
      await connection.run((s) async {
        await s.execute('BEGIN');
        await s.execute('COMMIT');
      });
    });

    test('run: queryTimeout applies to its statements', () async {
      await expectLater(
        connection.run(
          settings: SessionSettings(queryTimeout: Duration(milliseconds: 200)),
          (s) => s.execute('SELECT pg_sleep(2)'),
        ),
        throwsA(isA<PgException>()),
      );
      await connection.execute('SELECT 1');
    });

    test('run: other calls on the connection wait for it', () async {
      final log = <String>[];
      final running = connection.run((s) async {
        await s.execute('SELECT pg_sleep(0.2)');
        log.add('run');
      });
      final tx = connection.runTx((tx) async => log.add('runTx'));
      final plain = connection.execute('SELECT 1').then((_) => log.add('exec'));
      await Future.wait([running, tx, plain]);
      expect(log, ['run', 'runTx', 'exec']);
    });

    test('run: using the connection or runTx inside it throws', () async {
      await connection.run((s) async {
        await expectLater(
          connection.execute('SELECT 1'),
          throwsA(isA<PgException>()),
        );
        await expectLater(
          () => connection.runTx((tx) async {}),
          throwsA(isA<PgException>()),
        );
        await s.execute('SELECT 1');
      });
      await connection.execute('SELECT 1');
    });

    test('runTx: calls from outside wait for it', () async {
      final log = <String>[];
      final tx = connection.runTx((tx) async {
        await tx.execute('SELECT pg_sleep(0.2)');
        log.add('runTx');
      });
      final running = connection.run((s) async => log.add('run'));
      final plain = connection.execute('SELECT 1').then((_) => log.add('exec'));
      await Future.wait([tx, running, plain]);
      expect(log, ['runTx', 'run', 'exec']);
    });

    test('runTx: run or execute from inside it throws', () async {
      await connection.runTx((tx) async {
        await expectLater(
          connection.run((s) async {}),
          throwsA(isA<PgException>()),
        );
        await expectLater(
          connection.execute('SELECT 1'),
          throwsA(isA<PgException>()),
        );
        await tx.execute('SELECT 1');
      });
    });

    test('run: outside zone waits while a run is active', () async {
      final log = <String>[];
      final running = connection.run((s) async {
        await s.execute('SELECT pg_sleep(0.2)');
        log.add('run');
      });
      final outside = Zone.root.run(
        () => connection.execute('SELECT 1').then((_) => log.add('exec')),
      );
      await Future.wait([running, outside]);
      expect(log, ['run', 'exec']);
    });

    test('simple queries', () async {
      final rs = await connection.execute("SELECT 'dart', 42, NULL");
      expect(rs, [
        ['dart', 42, null],
      ]);
      expect(rs.single.toColumnMap(), {'?column?': null});

      final appRs = await connection.execute(
        "SELECT current_setting('application_name');",
      );
      expect(appRs.single.single, 'test_app');
    });

    test('statement without rows', () async {
      final result = await connection.execute(
        Sql('''SELECT pg_notify('VIRTUAL','Payload 2');'''),
        ignoreRows: true,
      );

      expect(result, isEmpty);
      expect(result.schema.columns, [
        isA<ResultSchemaColumn>()
            .having((e) => e.columnName, 'columnName', 'pg_notify')
            .having((e) => e.type, 'type', Type.voidType),
      ]);
    });

    test('queries without a schema message', () async {
      final response = await connection.execute(
        'CREATE TEMPORARY TABLE foo (bar INTEGER);',
      );
      expect(response.affectedRows, isZero);
      expect(response.schema.columns, isEmpty);
    });

    test('can run multiple statements at once', () async {
      await connection.execute('CREATE TEMPORARY TABLE foo (bar INTEGER);');

      final res = await connection.execute(
        'INSERT INTO foo VALUES (1); INSERT INTO foo VALUES (2);',
        // Postgres doesn't allow to prepare multiple statements at once, but
        // we should handle the responses when running simple statements.
        queryMode: QueryMode.simple,
      );
      // The result is the one of the last statement.
      expect(res.affectedRows, 1);
      expect(await connection.execute('SELECT count(*) FROM foo'), [
        [2],
      ]);
    });

    test('execute returns the result of the last statement', () async {
      await connection.execute('CREATE TEMPORARY TABLE ex (i INT)');

      for (final mode in [QueryMode.simple, null]) {
        final ignoreRows = mode == null;
        final res = await connection.execute(
          'SELECT 1 AS a; SELECT 2 AS b',
          queryMode: mode,
          ignoreRows: ignoreRows,
        );
        expect(res.schema.columns.single.columnName, 'b');
        expect(res.affectedRows, 1);
        expect(
          res.map((r) => r.toList()),
          ignoreRows
              ? isEmpty
              : [
                  [2],
                ],
        );
      }

      // The last statement decides, wherever the rows are.
      var res = await connection.execute(
        'INSERT INTO ex VALUES (1); SELECT i FROM ex',
        queryMode: QueryMode.simple,
      );
      expect(res.map((r) => r.toList()), [
        [1],
      ]);
      res = await connection.execute(
        'SELECT i FROM ex; INSERT INTO ex VALUES (2), (3)',
        queryMode: QueryMode.simple,
      );
      expect(res, isEmpty);
      expect(res.schema.columns, isEmpty);
      expect(res.affectedRows, 2);

      // All of the statements ran, and the connection is still usable.
      expect(connection.isOpen, isTrue);
      expect(await connection.execute('SELECT count(*) FROM ex'), [
        [3],
      ]);
    });

    test('extended protocol rejects multiple statements', () async {
      await expectLater(
        connection.execute('SELECT 1; SELECT 2', queryMode: QueryMode.extended),
        throwsA(
          isA<ServerException>().having(
            (e) => e.message,
            'message',
            contains('cannot insert multiple commands into a prepared'),
          ),
        ),
      );
      expect(connection.isOpen, isTrue);
      expect(await connection.execute('SELECT 9'), [
        [9],
      ]);
    });

    test('executeAll returns a result for each statement', () async {
      await connection.execute('CREATE TEMPORARY TABLE ea (i INT)');
      final res = await connection.executeAll(
        'SELECT 1 AS a; INSERT INTO ea VALUES (1), (2); '
        "SELECT 'x' AS b, 2 AS c; SELECT i FROM ea",
      );
      expect(res, hasLength(4));
      expect(res[0], [
        [1],
      ]);
      expect(res[0].schema.columns.map((c) => c.columnName), ['a']);
      expect(res[0].affectedRows, 1);
      expect(res[1], isEmpty);
      expect(res[1].schema.columns, isEmpty);
      expect(res[1].affectedRows, 2);
      expect(res[2], [
        ['x', 2],
      ]);
      expect(res[2].schema.columns.map((c) => c.columnName), ['b', 'c']);
      expect(res[3], [
        [1],
        [2],
      ]);
      expect(res[3].affectedRows, 2);
      expect(await connection.execute('SELECT 9'), [
        [9],
      ]);
    });

    test('executeAll with a single or no row-returning statement', () async {
      expect(await connection.executeAll('SELECT 1'), [
        [
          [1],
        ],
      ]);
      expect(await connection.executeAll(''), isEmpty);
    });

    test('executeAll with ignoreRows', () async {
      final res = await connection.executeAll(
        'SELECT 1; SELECT 2, 3',
        ignoreRows: true,
      );
      expect(res, hasLength(2));
      expect(res.every((r) => r.isEmpty), isTrue);
      expect(res.map((r) => r.affectedRows), [1, 1]);
      expect(res[1].schema.columns, hasLength(2));
    });

    test('executeAll in a transaction', () async {
      final res = await connection.runTx(
        (tx) => tx.executeAll('SELECT 1 AS a; SELECT 2 AS b; SELECT 3 AS c'),
      );
      expect(res.map((r) => r.single.single), [1, 2, 3]);
      expect(res.map((r) => r.schema.columns.single.columnName), [
        'a',
        'b',
        'c',
      ]);
    });

    test('executeAll does not accept parameters', () async {
      await expectLater(
        connection.executeAll(Sql.named('SELECT @a')),
        throwsArgumentError,
      );
      expect(connection.isOpen, isTrue);
    });

    test('executeAll fails on an error in a later statement', () async {
      await expectLater(
        connection.executeAll('SELECT 1; SELECT 1/0; SELECT 3'),
        throwsA(isA<ServerException>()),
      );
      expect(connection.isOpen, isTrue);
      expect(await connection.execute('SELECT 9'), [
        [9],
      ]);
    });

    test('queue multiple queries concurrently, execute sequentially', () async {
      final sw = Stopwatch()..start();
      await Future.wait([
        connection.execute('SELECT 1, pg_sleep(1)'),
        connection.execute('SELECT 1, pg_sleep(2)'),
        connection.execute('SELECT 1, pg_sleep(3)'),
      ]);
      expect(sw.elapsed.inSeconds >= 6, isTrue);
    });

    test('listen and notify', () async {
      const channel = 'test_channel';

      expect(
        connection.channels[channel],
        emitsInOrder(['my notification', isEmpty]),
      );

      await connection.channels.notify(channel, 'my notification');
      await connection.channels.notify(channel);
    });

    test('a second listener joining while the first LISTEN is still in '
        'flight also sees the error if that LISTEN fails, instead of '
        'hanging forever', () async {
      const channel = 'test_channel_3';
      final errors = <Object>[];

      // Both join before the scheduled LISTEN for sub1 runs, so sub2
      // piggybacks on it instead of sending its own.
      final sub1 = connection.channels[channel].listen(
        (_) {},
        onError: errors.add,
      );
      final sub2 = connection.channels[channel].listen(
        (_) {},
        onError: errors.add,
      );

      // No `await` above, so this closes (synchronously, deterministically)
      // before that LISTEN runs, making it fail.
      await connection.close(force: true);
      await pumpEventQueue();

      expect(errors, hasLength(2));
      await sub1.cancel();
      await sub2.cancel();
    });

    test('notify recovers from a transient prepare failure', () async {
      const channel = 'test_channel_2';
      await connection.execute('BEGIN');
      try {
        await connection.execute('SELECT no_such_column');
      } catch (_) {}
      // The transaction is now aborted, so preparing the notify statement
      // fails on this first attempt.
      await expectLater(
        connection.channels.notify(channel),
        throwsA(isA<PgException>()),
      );
      await connection.execute('ROLLBACK');

      // A prior failed attempt must not permanently break notify().
      await connection.channels.notify(channel);
    });

    test('can use same variable multiple times', () async {
      final stmt = await connection.prepare(
        Sql(r'SELECT $1 AS a, $1 + 2 AS b', types: [Type.integer]),
      );
      final rows = await stmt.run([10]);

      expect(rows, [
        [10, 12],
      ]);
      expect(rows.single.toColumnMap(), {'a': 10, 'b': 12});
    });

    test('can use mapped queries with json-contains operator', () async {
      final rows = await connection.execute(
        Sql.named('SELECT @a:jsonb @> @b:jsonb'),
        parameters: {
          'a': {'foo': 'bar', 'another': 'as well'},
          'b': {'foo': 'bar'},
        },
      );

      expect(rows, [
        [true],
      ]);
    });

    test('can use json path predicate check operator', () async {
      final rows = await connection.execute(
        Sql.named('SELECT @a:jsonb @@ @b:text::jsonpath'),
        parameters: {
          'a': [1, 2, 3, 4, 5],
          'b': r'$.a[*] > 2',
        },
      );

      expect(rows, [
        [false],
      ]);
    });

    test('sends comments in mapped queries to the server', () async {
      const sql =
          'SELECT current_query(), @a:int4 /* x /* @b */ @c */ -- line @d\n'
          " /*controller='Foo'*/";
      final rows = await connection.execute(
        Sql.named(sql),
        parameters: {'a': 1},
      );

      expect(rows, [
        [sql.replaceFirst('@a:int4', r'$1'), 1],
      ]);
    });

    test('sends comments in prepared mapped queries to the server', () async {
      const sql =
          "SELECT current_query(), @a:int4 -- é😀 @d\n/*controller='Foo'*/";
      final stmt = await connection.prepare(Sql.named(sql));
      try {
        final rows = await stmt.run({'a': 1});
        expect(rows, [
          [sql.replaceFirst('@a:int4', r'$1'), 1],
        ]);
      } finally {
        await stmt.dispose();
      }
    });

    test('reports unterminated block comments', () async {
      await expectLater(
        connection.execute(
          Sql.named('SELECT @a:int4 /* @b'),
          parameters: {'a': 1},
        ),
        throwsA(isA<ServerException>()),
      );
    });

    group('throws error', () {
      setUp(() async {
        await connection.execute(
          'CREATE TEMPORARY TABLE foo (id INTEGER PRIMARY KEY);',
        );
        await connection.execute('INSERT INTO foo VALUES (1);');
      });

      test('for duplicate with simple query', () async {
        await expectLater(
          () => connection.execute('INSERT INTO foo VALUES (1);'),
          _throwsPostgresException,
        );

        // Make sure the connection is still usable.
        await connection.execute('SELECT 1');
      });

      test('for duplicate with extended query', () async {
        await expectLater(
          () => connection.execute(
            Sql(r'INSERT INTO foo VALUES ($1);'),
            parameters: [TypedValue(Type.integer, 1)],
          ),
          _throwsPostgresException,
        );

        // Make sure the connection is still in a usable state.
        await connection.execute('SELECT 1');
      });

      test('for duplicate in prepared statement', () async {
        final stmt = await connection.prepare(
          Sql(r'INSERT INTO foo VALUES ($1);', types: [Type.integer]),
        );
        final stream = stmt.bind([1]);
        await expectLater(stream, emitsError(_isPostgresException));
      });
    });

    test('run', () async {
      const returnValue = 'returned from run()';
      late Session leakedSession;

      await expectLater(
        connection.run(
          expectAsync1((session) async {
            expect(session.isOpen, isTrue);
            leakedSession = session;

            await session.execute(
              'CREATE TEMPORARY TABLE foo (id INTEGER PRIMARY KEY);',
            );
            await session.execute('INSERT INTO foo VALUES (3);');

            return returnValue;
          }),
        ),
        completion(returnValue),
      );

      expect(leakedSession.isOpen, isFalse);

      final rows = await connection.execute('SELECT * FROM foo');
      expect(rows, [
        [3],
      ]);
    });

    test('run with bad query mode', () async {
      await expectLater(
        connection.run(settings: SessionSettings(queryMode: QueryMode.simple), (
          session,
        ) async {
          await session.execute(
            r'SELECT * FROM foo WHERE where id = $1',
            parameters: ['id#1'],
          );
        }),
        throwsA(isA<PgException>()),
      );
    });

    group('runTx', () {
      setUp(() async {
        await connection.execute('CREATE TEMPORARY TABLE t (id INT UNIQUE)');
      });

      test('Rows are Lists of column values', () async {
        await connection.execute('INSERT INTO t (id) VALUES (1)');

        final outValue = await connection.runTx((ctx) async {
          return await ctx.execute(
            Sql(r'SELECT * FROM t WHERE id = $1 LIMIT 1'),
            parameters: [TypedValue(Type.integer, 1)],
          );
        });

        expect(outValue, [
          [1],
        ]);
      });

      test(
        'Send successful transaction succeeds, returns returned value',
        () async {
          final outResult = await connection.runTx((c) async {
            await c.execute('INSERT INTO t (id) VALUES (1)');

            return await c.execute('SELECT id FROM t');
          });
          expect(outResult, [
            [1],
          ]);

          final result = await connection.execute('SELECT id FROM t');
          expect(result, [
            [1],
          ]);
        },
      );

      test(
        'Make sure two simultaneous transactions cannot be interwoven',
        () async {
          final orderEnsurer = [];

          final firstTransactionFuture = connection.runTx((c) async {
            orderEnsurer.add(11);
            await c.execute('INSERT INTO t (id) VALUES (1)');
            orderEnsurer.add(12);
            final result = await c.execute('SELECT id FROM t');
            orderEnsurer.add(13);

            return result;
          });

          final secondTransactionFuture = connection.runTx((c) async {
            orderEnsurer.add(21);
            await c.execute('INSERT INTO t (id) VALUES (2)');
            orderEnsurer.add(22);
            final result = await c.execute('SELECT id FROM t');
            orderEnsurer.add(23);

            return result;
          });

          final firstResults = await firstTransactionFuture;
          final secondResults = await secondTransactionFuture;

          expect(orderEnsurer, [11, 12, 13, 21, 22, 23]);

          expect(firstResults, [
            [1],
          ]);
          expect(secondResults, [
            [1],
            [2],
          ]);
        },
      );

      test('A transaction does not preempt pending queries', () async {
        // Add a few insert queries but don't await, then do a transaction that does a fetch,
        // make sure that transaction sees all of the elements.
        unawaited(
          connection.execute('INSERT INTO t (id) VALUES (1)', ignoreRows: true),
        );
        unawaited(
          connection.execute('INSERT INTO t (id) VALUES (2)', ignoreRows: true),
        );
        unawaited(
          connection.execute('INSERT INTO t (id) VALUES (3)', ignoreRows: true),
        );

        final results = await connection.runTx((ctx) async {
          return await ctx.execute('SELECT id FROM t');
        });
        expect(results, [
          [1],
          [2],
          [3],
        ]);
      });

      test('can be rolled back by throwing', () async {
        final expected = Exception('for test');

        await expectLater(
          () => connection.runTx((ctx) async {
            await ctx.execute('INSERT INTO t (id) VALUES (1);');
            throw expected;
          }),
          throwsA(expected),
        );

        expect(await connection.execute('SELECT id FROM t'), isEmpty);
      });

      test('single simple query', () async {
        final res = await connection.execute(
          "SELECT 'dart', 42, true, false, NULL",
          queryMode: QueryMode.simple,
        );
        expect(res, [
          ['dart', 42, true, false, null],
        ]);
      });

      test('parameterized query throws', () async {
        await expectLater(
          () => connection.execute(
            Sql('SELECT 1'),
            parameters: [TypedValue(Type.integer, 1)],
            queryMode: QueryMode.simple,
          ),
          _throwsPostgresException,
        );
      });
    });

    test('can inject transformer into connection', () async {
      final incoming = <ServerMessage>[];
      final outgoing = <ClientMessage>[];

      final transformer = StreamChannelTransformer<Message, Message>(
        StreamTransformer.fromHandlers(
          handleData: (msg, sink) {
            incoming.add(msg as ServerMessage);
            sink.add(msg);
          },
        ),
        StreamSinkTransformer.fromHandlers(
          handleData: (msg, sink) {
            outgoing.add(msg as ClientMessage);
            sink.add(msg);
          },
        ),
      );

      final connection = await Connection.open(
        await server.endpoint(),
        settings: ConnectionSettings(transformer: transformer),
      );
      addTearDown(connection.close);

      await connection.execute("SELECT 'foo'", ignoreRows: true);
      expect(incoming, contains(isA<DataRowMessage>()));
      expect(outgoing, contains(isA<QueryMessage>()));
    });

    test('can close connection', () async {
      expect(connection.isOpen, isTrue);
      await connection.execute('SELECT 1');

      var didFinishClose = false;
      expect(
        connection.closed.then((_) => didFinishClose),
        completion(isFalse),
      );
      await connection.close();
      didFinishClose = true;

      expect(connection.isOpen, isFalse);
      expect(
        () => connection.execute('SELECT 1'),
        throwsA(_isPostgresException),
      );
    });
  });

  withPostgresServer('can close connection after error conditions', (server) {
    late Connection conn1;
    late Connection conn2;

    setUp(() async {
      conn1 = await Connection.open(
        await server.endpoint(),
        settings: ConnectionSettings(transformer: loggingTransformer('c1')),
      );

      conn2 = await Connection.open(
        await server.endpoint(),
        settings: ConnectionSettings(transformer: loggingTransformer('c2')),
      );
    });

    tearDown(() async {
      await conn1.close();
      await conn2.close();
    });

    for (final concurrentQuery in [false, true]) {
      test('with concurrent query: $concurrentQuery', () async {
        final endpoint = await server.endpoint();
        final res = await conn2.execute(
          "SELECT pid FROM pg_stat_activity where usename = '${endpoint.username}';",
        );
        final conn1PID = res.first.first as int;

        // Simulate issue by terminating a connection during a query
        if (concurrentQuery) {
          // We expect that terminating the connection will throw. Use
          // pg_sleep to avoid flaky race conditions between the conditions.
          expect(
            conn1.execute('select pg_sleep(1) from pg_stat_activity;'),
            _throwsPostgresException,
          );
        }

        // Terminate the conn1 while the query is running
        await conn2.execute('select pg_terminate_backend($conn1PID);');
      });
    }

    test('with simple query protocol', () async {
      final endpoint = await server.endpoint();
      // Get the PID for conn1
      final res = await conn2.execute(
        "SELECT pid FROM pg_stat_activity where usename = '${endpoint.username}';",
      );
      final conn1PID = res.first.first as int;

      expect(
        conn1.execute(
          'select pg_sleep(1) from pg_stat_activity;',
          ignoreRows: true,
        ),
        _throwsPostgresException,
      );

      await conn2.execute(
        'select pg_terminate_backend($conn1PID) from pg_stat_activity;',
      );
    });
  });

  withPostgresServer('reacts to socket being closed', (server) {
    test('when killing server', () async {
      final conn = await server.newConnection();
      var isClosed = false;
      unawaited(conn.closed.whenComplete(() => isClosed = true));

      expect(isClosed, isFalse);
      await conn.execute('select 1');
      expect(isClosed, isFalse);

      await server.kill();
      await conn.closed;
      expect(isClosed, isTrue);
    });
  });

  withPostgresServer('issue 390 - closing the portal of prepared statements', (
    server,
  ) {
    const tableToAlter = 'table_to_alter';
    const otherTable = 'other_table';

    setUp(() async {
      final conn = await server.newConnection();
      await conn.execute('''
        CREATE TABLE $tableToAlter (
            a_id INTEGER PRIMARY KEY NOT NULL,
            a_other_id INTEGER NOT NULL
        );''');
      await conn.execute(
        'CREATE TABLE $otherTable (other_id INTEGER PRIMARY KEY NOT NULL);',
      );
      await conn.close();
    });

    tearDown(() async {
      final conn = await server.newConnection();
      await conn.execute('DROP TABLE $tableToAlter;');
      await conn.execute('DROP TABLE $otherTable;');
    });

    test('non-transaction update', () async {
      final conn = await server.newConnection();
      await conn.execute('SELECT * FROM $tableToAlter;');
      await conn.execute('''
          ALTER TABLE $tableToAlter
          ADD CONSTRAINT fk_other
            FOREIGN KEY (a_other_id)
              REFERENCES $otherTable(other_id);''');
    });

    test('transaction via statement', () async {
      final conn = await server.newConnection();
      await conn.execute('BEGIN');
      await conn.execute('SELECT * FROM $tableToAlter;');
      await conn.execute('''
          ALTER TABLE $tableToAlter
          ADD CONSTRAINT fk_other
            FOREIGN KEY (a_other_id)
              REFERENCES $otherTable(other_id);''');
      await conn.execute('COMMIT');
    });

    test('transaction via statement - simple query protocol', () async {
      final conn = await server.newConnection(queryMode: QueryMode.simple);
      await conn.execute('BEGIN');
      await conn.execute('SELECT * FROM $tableToAlter;');
      await conn.execute('''
          ALTER TABLE $tableToAlter
          ADD CONSTRAINT fk_other
            FOREIGN KEY (a_other_id)
              REFERENCES $otherTable(other_id);''');
      await conn.execute('COMMIT');
    });

    test('transaction via runTx', () async {
      final conn = await server.newConnection();
      await conn.runTx((tx) async {
        await tx.execute('SELECT * FROM $tableToAlter;');
        await tx.execute('''
          ALTER TABLE $tableToAlter
          ADD CONSTRAINT fk_other
            FOREIGN KEY (a_other_id)
              REFERENCES $otherTable(other_id);''');
      });
    });
  });
}

final _isPostgresException = isA<PgException>();
final _throwsPostgresException = throwsA(_isPostgresException);
