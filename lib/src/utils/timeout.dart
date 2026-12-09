import 'dart:async';

/// Waits up to [timeout] for [future], then throws a [TimeoutException].
///
/// A value that [future] delivers later goes to [release].
Future<T> timeoutReleasingLate<T>(
  Future<T> future,
  Duration timeout, {
  required FutureOr<void> Function(T value) release,
  String message = 'Future not completed',
}) {
  return future.timeout(
    timeout,
    onTimeout: () {
      unawaited(
        future.then(release).then<void>((_) {}, onError: (Object _) {}),
      );
      throw TimeoutException(message, timeout);
    },
  );
}
