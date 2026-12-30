import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

/// Adapts a [RawSocket] (including a [RawSecureSocket]) to a byte stream and
/// a sink, like a `Socket` would be.
///
/// Closing the sink or cancelling the stream closes the socket, and drops the
/// writes that did not reach it yet.
///
/// If [subscription] is given, it is an existing subscription to the events of
/// [socket] that is taken over instead of listening to the socket again.
(Stream<Uint8List>, StreamSink<List<int>>) adaptRawSocket(
  RawSocket socket, {
  StreamSubscription<RawSocketEvent>? subscription,
}) {
  late final StreamController<Uint8List> incoming;
  late final StreamController<List<int>> outgoing;
  // ignore: cancel_subscriptions
  late final StreamSubscription<RawSocketEvent> events;
  final pending = Queue<Uint8List>();
  var offset = 0;
  var closed = false;

  void shutdown() {
    if (closed) {
      return;
    }
    closed = true;
    pending.clear();
    // The socket may only end once the peer has read what was written, if ever.
    if (!incoming.isClosed) {
      incoming.close();
    }
    socket.close().then<void>((_) {}, onError: (_) {});
  }

  void fail(Object error, StackTrace stackTrace) {
    if (!incoming.isClosed) {
      incoming.addError(error, stackTrace);
    }
    shutdown();
  }

  void flush() {
    try {
      while (pending.isNotEmpty) {
        final data = pending.first;
        while (offset < data.length) {
          final written = socket.write(data, offset, data.length - offset);
          if (written == 0) {
            socket.writeEventsEnabled = true;
            return;
          }
          offset += written;
        }
        pending.removeFirst();
        offset = 0;
      }
    } catch (e, st) {
      fail(e, st);
    }
  }

  incoming = StreamController<Uint8List>(
    onListen: () => events.resume(),
    onPause: () => events.pause(),
    onResume: () => events.resume(),
    onCancel: shutdown,
  );
  void onEvent(RawSocketEvent event) {
    switch (event) {
      case RawSocketEvent.read:
        final data = socket.read();
        if (data != null && !incoming.isClosed) {
          incoming.add(data);
        }
      case RawSocketEvent.write:
        flush();
      case RawSocketEvent.readClosed:
        if (!incoming.isClosed) {
          incoming.close();
        }
      case RawSocketEvent.closed:
        break;
    }
  }

  void onDone() {
    if (!incoming.isClosed) {
      incoming.close();
    }
  }

  if (subscription == null) {
    events = socket.listen(onEvent, onError: fail, onDone: onDone);
  } else {
    events = subscription
      ..onData(onEvent)
      ..onError(fail)
      ..onDone(onDone);
  }
  events.pause();

  outgoing = StreamController<List<int>>();
  // Never paused: closing the sink must be heard during a write that does not
  // finish.
  outgoing.stream.listen((data) {
    if (closed) {
      return;
    }
    pending.add(data is Uint8List ? data : Uint8List.fromList(data));
    if (pending.length == 1) {
      flush();
    }
  }, onDone: shutdown);

  return (incoming.stream, outgoing.sink);
}
