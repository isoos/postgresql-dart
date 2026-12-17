import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

/// Adapts a [RawSocket] (including a [RawSecureSocket]) to a byte stream and
/// a sink, like a `Socket` would be.
///
/// Closing the sink or cancelling the stream closes the socket.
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
  // ignore: cancel_subscriptions
  late final StreamSubscription<List<int>> outgoingSubscription;
  Uint8List? pending;
  var offset = 0;
  var closed = false;

  void shutdown() {
    if (closed) {
      return;
    }
    closed = true;
    socket.close().then<void>((_) {}, onError: (_) {});
  }

  void fail(Object error, StackTrace stackTrace) {
    if (!incoming.isClosed) {
      incoming.addError(error, stackTrace);
      incoming.close();
    }
    shutdown();
  }

  void flush() {
    final data = pending;
    if (data == null) {
      return;
    }
    try {
      while (offset < data.length) {
        final written = socket.write(data, offset, data.length - offset);
        if (written == 0) {
          socket.writeEventsEnabled = true;
          return;
        }
        offset += written;
      }
    } catch (e, st) {
      fail(e, st);
      return;
    }
    pending = null;
    outgoingSubscription.resume();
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
  outgoingSubscription = outgoing.stream.listen((data) {
    pending = data is Uint8List ? data : Uint8List.fromList(data);
    offset = 0;
    outgoingSubscription.pause();
    flush();
  }, onDone: shutdown);

  return (incoming.stream, outgoing.sink);
}
