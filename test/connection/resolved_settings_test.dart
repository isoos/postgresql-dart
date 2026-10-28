import 'dart:io';

import 'package:postgres/postgres.dart';
import 'package:postgres/src/connection/resolved_settings.dart';
import 'package:test/test.dart';

void main() {
  group('ResolvedConnectionSettings.isMatchingConnection', () {
    test('connections with different typeRegistry do not match', () {
      final a = ResolvedConnectionSettings(
        ConnectionSettings(typeRegistry: TypeRegistry()),
        null,
      );
      final b = ResolvedConnectionSettings(
        ConnectionSettings(typeRegistry: TypeRegistry()),
        null,
      );

      expect(a.isMatchingConnection(b), isFalse);
      expect(a.isMatchingConnection(a), isTrue);
    });

    test('connections with different securityContext do not match', () {
      final a = ResolvedConnectionSettings(
        ConnectionSettings(securityContext: SecurityContext()),
        null,
      );
      final b = ResolvedConnectionSettings(
        ConnectionSettings(securityContext: SecurityContext()),
        null,
      );

      expect(a.isMatchingConnection(b), isFalse);
      expect(a.isMatchingConnection(a), isTrue);
    });

    test('connections with different (but otherwise equal) onOpen closures '
        'still match', () {
      // A fresh closure per call is a natural Dart pattern - `onOpen` only
      // runs once, at connection creation, so it must not prevent reuse of
      // an already-open connection. `typeRegistry` is shared explicitly
      // since two default `TypeRegistry()` instances aren't `==` to each
      // other, which would otherwise mask what this test is checking.
      final typeRegistry = TypeRegistry();
      final a = ResolvedConnectionSettings(
        ConnectionSettings(onOpen: (c) async {}, typeRegistry: typeRegistry),
        null,
      );
      final b = ResolvedConnectionSettings(
        ConnectionSettings(onOpen: (c) async {}, typeRegistry: typeRegistry),
        null,
      );

      expect(a.isMatchingConnection(b), isTrue);
    });

    test('connections match only for an equal connector.', () {
      final typeRegistry = TypeRegistry();
      ResolvedConnectionSettings resolve(SocketConnector connector) =>
          ResolvedConnectionSettings(
            ConnectionSettings(
              connector: connector,
              typeRegistry: typeRegistry,
            ),
            null,
          );

      expect(
        resolve(_Connector(1)).isMatchingConnection(resolve(_Connector(2))),
        isFalse,
      );
      expect(
        resolve(_Connector(1)).isMatchingConnection(resolve(_Connector(1))),
        isTrue,
      );
    });
  });

  group('ResolvedConnectionSettings TLS', () {
    final connector = _Connector(1);

    test('securityContext replaces the connector of the fallback.', () {
      final context = SecurityContext();

      final settings = ResolvedConnectionSettings(
        ConnectionSettings(securityContext: context),
        ConnectionSettings(connector: connector),
      );

      expect(settings.securityContext, same(context));
      expect(settings.connector, isNull);
    });

    test('connector replaces the securityContext of the fallback.', () {
      final settings = ResolvedConnectionSettings(
        ConnectionSettings(connector: connector),
        ConnectionSettings(securityContext: SecurityContext()),
      );

      expect(settings.securityContext, isNull);
      expect(settings.connector, same(connector));
    });

    test('settings without either keep those of the fallback.', () {
      final settings = ResolvedConnectionSettings(
        ConnectionSettings(applicationName: 'app'),
        ConnectionSettings(connector: connector),
      );

      expect(settings.connector, same(connector));
    });

    test('settings that set both throw.', () {
      final both = ConnectionSettings(
        securityContext: SecurityContext(),
        connector: connector,
      );

      expect(() => ResolvedConnectionSettings(both, null), throwsArgumentError);
      expect(
        () => ResolvedPoolSettings(
          PoolSettings(
            securityContext: SecurityContext(),
            connector: connector,
          ),
        ),
        throwsArgumentError,
      );
    });
  });

  group('ResolvedSessionSettings rejects non-positive timeouts', () {
    test('zero connectTimeout throws', () {
      expect(
        () => ResolvedSessionSettings(
          SessionSettings(connectTimeout: Duration.zero),
          null,
        ),
        throwsArgumentError,
      );
    });

    test('negative queryTimeout throws', () {
      expect(
        () => ResolvedSessionSettings(
          SessionSettings(queryTimeout: Duration(seconds: -1)),
          null,
        ),
        throwsArgumentError,
      );
    });

    test('positive timeouts are accepted', () {
      final settings = ResolvedSessionSettings(
        SessionSettings(
          connectTimeout: Duration(seconds: 1),
          queryTimeout: Duration(seconds: 1),
        ),
        null,
      );
      expect(settings.connectTimeout, Duration(seconds: 1));
      expect(settings.queryTimeout, Duration(seconds: 1));
    });
  });
}

/// A connector that is equal to another one with the same [id].
final class _Connector extends SocketConnector {
  _Connector(this.id);

  final int id;

  @override
  Future<Socket> connect(SocketConnectorContext context) =>
      throw UnimplementedError();

  @override
  bool operator ==(Object other) => other is _Connector && other.id == id;

  @override
  int get hashCode => id.hashCode;
}
