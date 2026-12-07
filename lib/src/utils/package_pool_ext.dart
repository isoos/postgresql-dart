import 'dart:async';

import 'package:pool/pool.dart';
import 'package:stack_trace/stack_trace.dart';

extension PackagePoolExt on Pool {
  Future<PoolResource> requestWithTimeout(Duration timeout) async {
    if (timeout <= Duration.zero) {
      if (isClosed) {
        return await request();
      }
      throw TimeoutException('Failed to acquire pool lock.');
    }

    final sw = Stopwatch()..start();
    final completer = Completer<PoolResource>();

    final timer = Timer(timeout, () {
      if (!completer.isCompleted) {
        completer.completeError(const _AcquireTimedOut());
      }
    });

    // request() throws synchronously on a closed pool; Future.sync turns that
    // into an error future, so it takes the onError path below (which cancels
    // the timer) like any asynchronous failure. The listener must be attached
    // right away: an error future without one is reported as uncaught.
    unawaited(
      Future.sync(request).then(
        (resource) {
          timer.cancel();
          if (completer.isCompleted) {
            resource.release();
            return;
          }
          if (sw.elapsed >= timeout) {
            resource.release();
            completer.completeError(const _AcquireTimedOut());
            return;
          }
          completer.complete(resource);
        },
        onError: (Object e, StackTrace st) {
          timer.cancel();
          if (!completer.isCompleted) {
            completer.completeError(e, st);
          }
        },
      ),
    );

    // Errors are rethrown here, in the function the caller awaits, so that
    // their stack trace is the caller's awaiter chain. Capturing that up
    // front instead cost a StackTrace.current on every acquire, which was a
    // large part of the cost of a pooled query.
    try {
      return await completer.future;
    } on _AcquireTimedOut {
      throw TimeoutException('Failed to acquire pool lock.');
    } catch (e, st) {
      Error.throwWithStackTrace(e, Chain([Trace.from(st), Trace.current()]));
    }
  }

  Future<T> withRequestTimeout<T>(
    FutureOr<T> Function(Duration remainingTimeout) callback, {
    required Duration timeout,
  }) async {
    final sw = Stopwatch()..start();
    final resource = await requestWithTimeout(timeout);
    try {
      final remainingTimeout = timeout - sw.elapsed;
      if (remainingTimeout <= Duration.zero) {
        throw TimeoutException('Failed to acquire pool lock.');
      }
      return await callback(remainingTimeout);
    } finally {
      resource.release();
    }
  }
}

/// Completes a pool request whose wait timed out; replaced with a
/// [TimeoutException] in [PackagePoolExt.requestWithTimeout].
class _AcquireTimedOut {
  const _AcquireTimedOut();
}
