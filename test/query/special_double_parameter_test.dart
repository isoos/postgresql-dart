import 'package:postgres/postgres.dart';
import 'package:test/test.dart';

import '../support/docker.dart';

void main() {
  withPostgresServer('untyped NaN and infinity double parameters', (server) {
    late Connection conn;

    setUp(() async {
      conn = await server.newConnection();
      await conn.execute('CREATE TEMPORARY TABLE t (x float8, a float8[])');
    });

    tearDown(() async {
      await conn.close();
    });

    final special = [double.nan, double.infinity, double.negativeInfinity];

    for (final value in special) {
      test('$value as a float8 column value', () async {
        await conn.execute(
          Sql.named('INSERT INTO t (x) VALUES (@x)'),
          parameters: {'x': value},
        );
        final rs = await conn.execute('SELECT x FROM t');
        expect(rs.single.single, isA<double>());
        expect(rs.single.single.toString(), value.toString());
      });

      test('$value inside a float8[] column value', () async {
        await conn.execute(
          Sql.named('INSERT INTO t (a) VALUES (@a)'),
          parameters: {
            'a': [1.5, value, null],
          },
        );
        final rs = await conn.execute('SELECT a FROM t');
        final list = rs.single.single as List;
        expect(list, hasLength(3));
        expect(list[0], 1.5);
        expect(list[1].toString(), value.toString());
        expect(list[2], isNull);
      });

      test('$value as a point coordinate', () async {
        final rs = await conn.execute(
          Sql.named('SELECT @p::point'),
          parameters: {'p': Point(value, 1)},
        );
        final point = rs.single.single as Point;
        expect(point.latitude.toString(), value.toString());
        expect(point.longitude, 1);
      });

      test('$value as a numeric column value', () async {
        final rs = await conn.execute(
          Sql.named('SELECT @n::numeric'),
          parameters: {'n': value},
        );
        expect(
          rs.single.single.toString().toLowerCase(),
          value.isNaN
              ? 'nan'
              : value.isNegative
              ? '-infinity'
              : 'infinity',
        );
      });
    }
  });
}
