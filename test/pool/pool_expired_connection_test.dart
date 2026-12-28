import 'dart:async';

import 'package:postgres/postgres.dart';
import 'package:test/test.dart';

import '../support/docker.dart';

void main() {
  withPostgresServer('pool expired connections', (server) {
    late Connection observer;

    setUp(() async {
      observer = await Connection.open(await server.endpoint());
    });
    tearDown(() => observer.close());

    Future<Pool> open({
      Duration? maxConnectionAge,
      Duration? maxSessionUse,
      int? maxQueryCount,
    }) async {
      final pool = Pool.withEndpoints(
        [await server.endpoint()],
        settings: PoolSettings(
          maxConnectionCount: 8,
          maxConnectionAge: maxConnectionAge,
          maxSessionUse: maxSessionUse,
          maxQueryCount: maxQueryCount,
          applicationName: 'expired_test',
        ),
      );
      addTearDown(pool.close);
      return pool;
    }

    Future<int> pidOf(Session session) async =>
        (await session.execute('SELECT pg_backend_pid()')).single.single as int;

    Future<Set<int>> openPids() async {
      final rows = await observer.execute(
        "SELECT pid FROM pg_stat_activity WHERE application_name = 'expired_test'",
      );
      return rows.map((r) => r.single as int).toSet();
    }

    /// The server removes a backend shortly after the client disconnects.
    Future<void> expectOpenPids(Set<int> expected) async {
      final sw = Stopwatch()..start();
      var pids = await openPids();
      while (sw.elapsed < Duration(seconds: 5) &&
          (pids.length != expected.length || !pids.containsAll(expected))) {
        await Future.delayed(Duration(milliseconds: 20));
        pids = await openPids();
      }
      expect(pids, expected);
    }

    Future<Set<int>> burst(Pool pool, int count) async {
      final allConnected = Completer<void>();
      final pids = <int>{};
      await Future.wait([
        for (var i = 0; i < count; i++)
          pool.withConnection((c) async {
            pids.add(await pidOf(c));
            if (pids.length == count) allConnected.complete();
            await allConnected.future;
          }),
      ]);
      return pids;
    }

    test('sequential use does not accumulate connections', () async {
      final pool = await open(maxConnectionAge: Duration(milliseconds: 500));
      final used = <int>{};
      for (var i = 0; i < 5; i++) {
        used.add(await pidOf(pool));
        await Future.delayed(Duration(milliseconds: 700));
      }
      final last = await pidOf(pool);
      expect(used, hasLength(5));
      expect(used, isNot(contains(last)));
      await expectOpenPids({last});
    });

    test('expired idle connections are closed after a burst', () async {
      final pool = await open(maxConnectionAge: Duration(seconds: 2));
      final pids = await burst(pool, 5);
      await expectOpenPids(pids);

      await Future.delayed(Duration(milliseconds: 2500));
      final pid = await pidOf(pool);
      expect(pids, isNot(contains(pid)));
      await expectOpenPids({pid});
    });

    test('unused pool closes expired idle connections on its own', () async {
      final pool = await open(maxConnectionAge: Duration(seconds: 2));
      final pids = await burst(pool, 3);
      await expectOpenPids(pids);
      await expectOpenPids({});
    });

    test('connection that expires in use is closed when returned', () async {
      final pool = await open(maxConnectionAge: Duration(seconds: 1));
      final other = await pool.withConnection((c) async {
        final pid = await pidOf(c);
        await Future.delayed(Duration(milliseconds: 1200));

        // An expired connection in use is left alone.
        final other = await pidOf(pool);
        await expectOpenPids({pid, other});
        expect(await pidOf(c), pid);
        return other;
      });
      await expectOpenPids({other});
    });

    test('maxSessionUse closes the connection when returned', () async {
      final pool = await open(maxSessionUse: Duration(milliseconds: 300));
      final pid = await pidOf(pool);
      await expectOpenPids({pid});
      await pool.execute('SELECT pg_sleep(0.6)');
      await expectOpenPids({});
    });

    test('maxQueryCount closes the connection when returned', () async {
      final pool = await open(maxQueryCount: 2);
      final pid = await pidOf(pool);
      await expectOpenPids({pid});
      expect(await pidOf(pool), pid);
      await expectOpenPids({});
      expect(await pidOf(pool), isNot(pid));
    });

    test('connections within the limits stay open', () async {
      final pool = await open();
      final pids = await burst(pool, 3);
      expect(pids, contains(await pidOf(pool)));
      await expectOpenPids(pids);
    });
  });
}
