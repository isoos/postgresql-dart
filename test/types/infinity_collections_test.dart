import 'package:postgres/postgres.dart';
import 'package:test/test.dart';

import '../support/docker.dart';

void main() {
  withPostgresServer('infinity inside arrays and ranges', (server) {
    late Connection conn;

    setUp(() async {
      conn = await server.newConnection();
    });

    tearDown(() async {
      await conn.close();
    });

    final queries = [
      "SELECT array['2020-01-01'::date, 'infinity'::date]",
      "SELECT array['-infinity'::date, '2020-01-01'::date]",
      "SELECT array[array['infinity'::date], array['2020-01-01'::date]]",
      "SELECT array['infinity'::timestamp]",
      "SELECT array['-infinity'::timestamp, '2020-01-01'::timestamp]",
      "SELECT array['infinity'::timestamptz]",
      "SELECT array['2020-01-01'::timestamptz, '-infinity'::timestamptz]",
      "SELECT daterange('2020-01-01', 'infinity')",
      "SELECT daterange('-infinity', '2020-01-01')",
      "SELECT daterange('-infinity', NULL)",
      "SELECT tsrange('2020-01-01', 'infinity')",
      "SELECT tsrange('-infinity', '2020-01-01')",
      "SELECT tstzrange('2020-01-01', 'infinity')",
      "SELECT tstzrange(NULL, 'infinity')",
    ];

    for (final mode in [QueryMode.extended, QueryMode.simple]) {
      for (final sql in queries) {
        test('$mode: $sql decodes without closing the connection', () async {
          final rs = await conn.execute(sql, queryMode: mode);
          expect(rs.single.single, isA<UndecodedBytes>());
          // The connection is still usable.
          expect((await conn.execute('SELECT 1')).single.single, 1);
        });
      }
    }

    test('finite arrays and ranges still decode', () async {
      final rs = await conn.execute(
        "SELECT array['2020-01-01'::date, '2020-01-02'::date], "
        "daterange('2020-01-01', '2020-02-01'), "
        "array['2020-01-01 10:00'::timestamp]",
      );
      final row = rs.single;
      expect(row[0], [DateTime.utc(2020, 1, 1), DateTime.utc(2020, 1, 2)]);
      expect(row[1], isA<Range<DateTime>>());
      expect(row[2], [DateTime.utc(2020, 1, 1, 10)]);
    });

    test('NULL elements next to finite dates are kept', () async {
      final rs = await conn.execute("SELECT array['2020-01-01'::date, NULL]");
      expect(rs.single.single, [DateTime.utc(2020, 1, 1), null]);
    });
  });
}
