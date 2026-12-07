import 'dart:async';

import 'package:pool/pool.dart';
import 'package:postgres/src/utils/package_pool_ext.dart';
import 'package:test/test.dart';

void main() {
  group('package:pool extensions', () {
    test('acquire with timeout succeeds - no parallel use', () async {
      final pool = Pool(1);
      final x = await pool.withRequestTimeout(timeout: Duration(seconds: 1), (
        _,
      ) async {
        return 1;
      });
      expect(x, 1);
      final r = await pool.request();
      r.release();
      await pool.close();
    });

    test('acquire with timeout succeeds - quick parallel use', () async {
      final pool = Pool(1);
      final other = await pool.request();
      Timer(Duration(seconds: 1), other.release);
      var remainingMillis = 0;
      final x = await pool.withRequestTimeout(timeout: Duration(seconds: 2), (
        remaining,
      ) async {
        remainingMillis = remaining.inMilliseconds;
        return 1;
      });
      expect(x, 1);
      final r = await pool.request();
      r.release();
      await pool.close();
      expect(remainingMillis, greaterThan(500));
      expect(remainingMillis, lessThan(1500));
    });

    test(
      'acquire with a zero timeout fails fast instead of waiting forever',
      () async {
        final pool = Pool(1);
        final other = await pool.request();
        final sw = Stopwatch()..start();
        await expectLater(
          pool.requestWithTimeout(Duration.zero),
          throwsA(isA<TimeoutException>()),
        );
        sw.stop();
        other.release();
        await pool.close();
        expect(sw.elapsedMilliseconds, lessThan(500));
      },
    );

    test('acquire with timeout fails - long parallel use', () async {
      final pool = Pool(1);
      final other = await pool.request();
      Timer(Duration(seconds: 2), other.release);
      await expectLater(
        pool.withRequestTimeout(timeout: Duration(seconds: 1), (_) async {
          return 1;
        }),
        throwsA(isA<TimeoutException>()),
      );
      final sw = Stopwatch()..start();
      final r = await pool.request();
      sw.stop();
      r.release();
      await pool.close();
      expect(sw.elapsedMilliseconds, greaterThan(500));
      expect(sw.elapsedMilliseconds, lessThan(1500));
    });

    test('acquire timeout stack trace includes the caller', () async {
      final pool = Pool(1);
      final other = await pool.request();
      Future<void> acquireFromCaller() async {
        await pool.requestWithTimeout(Duration.zero);
      }

      StackTrace? trace;
      try {
        await acquireFromCaller();
        fail('expected a TimeoutException');
      } on TimeoutException catch (e, st) {
        expect(e.message, 'Failed to acquire pool lock.');
        trace = st;
      }
      other.release();
      await pool.close();
      expect(trace.toString(), contains('acquireFromCaller'));
    });

    test(
      'acquire with a zero or negative timeout fails fast even when pool is free',
      () async {
        final pool = Pool(1);
        for (final timeout in [Duration.zero, Duration(milliseconds: -10)]) {
          await expectLater(
            pool.requestWithTimeout(timeout),
            throwsA(isA<TimeoutException>()),
          );
          var callbackInvoked = false;
          await expectLater(
            pool.withRequestTimeout(timeout: timeout, (_) {
              callbackInvoked = true;
            }),
            throwsA(isA<TimeoutException>()),
          );
          expect(callbackInvoked, isFalse);
        }
        // Pool must still be usable with no leaked permits.
        final r = await pool.request();
        r.release();
        await pool.close();
      },
    );

    test(
      'acquire fails and releases permit if event loop stalls past timeout',
      () async {
        final pool = Pool(1);
        final holder = await pool.request();
        final waiter = pool.requestWithTimeout(Duration(milliseconds: 30));

        // Block the event loop past the timeout so the timer cannot run yet,
        // then release the holder in the same turn so request() resolves via
        // microtask before the timer fires.
        final stall = Stopwatch()..start();
        while (stall.elapsedMilliseconds < 60) {}
        holder.release();

        await expectLater(waiter, throwsA(isA<TimeoutException>()));

        // The released permit must not have been leaked.
        final next = await pool.request();
        next.release();
        await pool.close();
      },
    );

    test('acquire on a closed pool fails with a StateError', () async {
      final pool = Pool(1);
      await pool.close();
      Future<void> acquireFromCaller(Duration timeout) async {
        await pool.requestWithTimeout(timeout);
      }

      for (final timeout in [
        Duration(seconds: 1),
        Duration.zero,
        Duration(milliseconds: -10),
      ]) {
        StackTrace? trace;
        try {
          await acquireFromCaller(timeout);
          fail('expected a StateError');
        } on StateError catch (_, st) {
          trace = st;
        }
        expect(trace.toString(), contains('acquireFromCaller'));
      }
    });
  });
}
