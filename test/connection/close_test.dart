import 'dart:async';

import 'package:postgres/postgres.dart';
import 'package:test/test.dart';

import '../support/docker.dart';

void main() {
  withPostgresServer('v3 close', (server) {
    late Connection conn1;
    late Connection conn2;

    const conn1Name = 'conn1';
    const conn2Name = 'conn2';

    setUp(() async {
      conn1 = await Connection.open(
        await server.endpoint(),
        settings: ConnectionSettings(
          applicationName: conn1Name,
          //transformer: _loggingTransformer('c1'),
        ),
      );

      conn2 = await Connection.open(
        await server.endpoint(),
        settings: ConnectionSettings(applicationName: conn2Name),
      );
    });

    tearDown(() async {
      await conn1.close();
      await conn2.close();
    });

    for (final concurrentQuery in [false, true]) {
      test('with concurrent query: $concurrentQuery', () async {
        final res = await conn2.execute(
          "SELECT pid FROM pg_stat_activity where application_name = '$conn1Name';",
        );
        final conn1PID = res.first.first as int;

        // Simulate issue by terminating a connection during a query
        if (concurrentQuery) {
          // We expect that terminating the connection will throw.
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
      // Get the PID for conn1
      final res = await conn2.execute(
        "SELECT pid FROM pg_stat_activity where application_name = '$conn1Name';",
      );
      final conn1PID = res.first.first as int;

      // ignore: unawaited_futures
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

    final callsAfterClose = <String, Future<void> Function(Connection)>{
      'execute': (c) => c.execute('SELECT 1'),
      'run': (c) => c.run((s) => s.execute('SELECT 1')),
      'runTx': (c) => c.runTx((s) => s.execute('SELECT 1')),
    };
    for (final MapEntry(key: name, value: call) in callsAfterClose.entries) {
      test('$name after the server terminated an idle connection', () async {
        final res = await conn2.execute(
          "SELECT pid FROM pg_stat_activity where application_name = '$conn1Name';",
        );
        await conn2.execute('select pg_terminate_backend(${res.first.first});');
        await conn1.closed;

        await expectLater(
          call(conn1),
          throwsA(
            isA<ServerException>().having((e) => e.code, 'code', '57P01'),
          ),
        );
      });
    }

    test('runTx after the server ended its idle transaction', () async {
      await expectLater(
        conn1.runTx((tx) async {
          await tx.execute(
            "SET LOCAL idle_in_transaction_session_timeout = '100ms'",
          );
          await conn1.closed;
        }),
        throwsA(isA<ServerException>().having((e) => e.code, 'code', '25P03')),
      );
    });

    test('empty query does not close connection', () async {
      await conn1.execute('-- test');
      expect(await conn1.execute('SELECT 1'), [
        [1],
      ]);
    });
  });

  group('force close', () {
    Future<Connection> openConnection(PostgresServer server) async {
      final conn = await Connection.open(await server.endpoint());
      addTearDown(conn.close);
      return conn;
    }

    Future<void> expectConn1ClosesForcefully(Connection conn) async {
      await conn
          .close(force: true) //
          // If close takes too long, the test will fail (force=true would not be working correctly)
          // as it would be waiting for the query to finish
          .timeout(Duration(seconds: 1));
      expect(conn.isOpen, isFalse);
    }

    Future<void> runLongQuery(Session session) {
      // Callers stash this future and only look at it after also awaiting
      // some other async work (e.g. force-closing the connection) - ignore
      // it here so a rejection arriving in that gap isn't flagged as an
      // unhandled error by the zone before the caller gets a chance to.
      return session.execute('select pg_sleep(10) from pg_stat_activity;')
        ..ignore();
    }

    withPostgresServer('connection session', (server) {
      test('connection session', () async {
        final conn = await openConnection(server);
        final rs = runLongQuery(conn);
        // let it start
        await Future.delayed(const Duration(milliseconds: 100));
        await expectConn1ClosesForcefully(conn);

        await expectLater(() => rs, throwsA(isA<PgException>()));
      });
    });

    withPostgresServer('tx session', (server) {
      test('tx', () async {
        final conn = await openConnection(server);
        final started = Completer();
        // Ignored for the same reason as runLongQuery.
        final rs = conn.runTx((tx) async {
          started.complete();
          await runLongQuery(tx);
        })..ignore();
        // let it start
        await started.future;
        await Future.delayed(const Duration(milliseconds: 100));
        await expectConn1ClosesForcefully(conn);

        await expectLater(() => rs, throwsA(isA<PgException>()));
      });
    });

    withPostgresServer('run session', (server) {
      test('run', () async {
        final conn = await openConnection(server);
        final started = Completer();
        // Ignored for the same reason as runLongQuery.
        final rs = conn.run((s) async {
          started.complete();
          await runLongQuery(s);
        })..ignore();
        // let it start
        await started.future;
        await Future.delayed(const Duration(milliseconds: 100));
        await expectConn1ClosesForcefully(conn);

        await expectLater(() => rs, throwsA(isA<PgException>()));
      });
    });
  });
}

final _isPostgresException = isA<PgException>();
final _throwsPostgresException = throwsA(_isPostgresException);
