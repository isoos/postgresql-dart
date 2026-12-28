import 'package:postgres/postgres.dart';
import 'package:test/test.dart';

import '../support/docker.dart';

void main() {
  withPostgresServer('numeric arrays', (server) {
    late Connection conn;

    setUp(() async {
      conn = await server.newConnection();
    });

    tearDown(() async {
      await conn.close();
    });

    const precise = '123456789012345678901234567890.0000000001234000';

    test('round-trips as exact decimal strings', () async {
      final result = await conn.execute(
        Sql.named(
          'SELECT @values:_numeric, @empty:_numeric, @missing:_numeric',
        ),
        parameters: {
          'values': [
            [precise, null, '-0.00000500'],
            [42, 1e-7, 'NaN'],
          ],
          'empty': [],
          'missing': null,
        },
      );

      expect(result.single, [
        [
          [precise, null, '-0.00000500'],
          ['42', '0.0000001', 'NaN'],
        ],
        isA<List<String?>>().having((value) => value.isEmpty, 'isEmpty', true),
        null,
      ]);
    });

    test('decodes server-built arrays', () async {
      final result = await conn.execute(
        "SELECT ARRAY[1.5, NULL, -0.10, 'NaN']::numeric[], "
        'ARRAY[[1, 2], [3, 4]]::numeric[], '
        'ARRAY[]::numeric[], '
        'ARRAY[NULL]::numeric[], '
        'ARRAY[0, 10000, 0.0001, 99999999.99999999]::numeric[]',
      );
      expect(result.single, [
        ['1.5', null, '-0.10', 'NaN'],
        [
          ['1', '2'],
          ['3', '4'],
        ],
        isEmpty,
        [null],
        ['0', '10000', '0.0001', '99999999.99999999'],
      ]);
    });

    test('Type.numericArray binds positional parameters', () async {
      final result = await conn.execute(
        r'SELECT $1::numeric[], $1::numeric[]::text',
        parameters: [
          TypedValue(Type.numericArray, ['1.10', null, 3, 0.5]),
        ],
      );
      expect(result.single, [
        ['1.10', null, '3', '0.5'],
        '{1.10,NULL,3,0.5}',
      ]);
    });

    test('values stored by the server match what is read back', () async {
      await conn.execute(
        'CREATE TEMPORARY TABLE numeric_array_values '
        '(id int PRIMARY KEY, v numeric[])',
      );
      final values = <int, List<Object?>?>{
        1: ['1.000', '-2.50', null],
        2: [],
        3: null,
        4: [precise, 'NaN', '0.00000000000001'],
      };
      for (final e in values.entries) {
        await conn.execute(
          Sql.named(
            'INSERT INTO numeric_array_values VALUES (@id, @v:_numeric)',
          ),
          parameters: {'id': e.key, 'v': e.value},
        );
      }

      final text = await conn.execute(
        'SELECT id, v::text FROM numeric_array_values ORDER BY id',
      );
      expect(text.map((r) => r[1]), [
        '{1.000,-2.50,NULL}',
        '{}',
        null,
        '{$precise,NaN,0.00000000000001}',
      ]);

      final binary = await conn.execute(
        'SELECT v FROM numeric_array_values ORDER BY id',
      );
      expect(binary.map((r) => r[0]), [
        ['1.000', '-2.50', null],
        isEmpty,
        null,
        [precise, 'NaN', '0.00000000000001'],
      ]);
    });

    test('works with ANY and unnest', () async {
      final any = await conn.execute(
        Sql.named('SELECT 2.0 = ANY(@v:_numeric)'),
        parameters: {
          'v': ['1', '2.00'],
        },
      );
      expect(any.single.single, true);

      final unnested = await conn.execute(
        Sql.named('SELECT x FROM unnest(@v:_numeric) AS x'),
        parameters: {
          'v': ['1.5', '2.50'],
        },
      );
      expect(unnested.map((r) => r[0]), ['1.5', '2.50']);
    });

    test('rejects ragged and wrongly typed input', () async {
      await expectLater(
        conn.execute(
          Sql.named('SELECT @v:_numeric'),
          parameters: {
            'v': [
              [1, 2],
              [3],
            ],
          },
        ),
        throwsA(isA<FormatException>()),
      );
      await expectLater(
        conn.execute(
          Sql.named('SELECT @v:_numeric'),
          parameters: {'v': 'not a list'},
        ),
        throwsA(isA<FormatException>()),
      );
      // The connection is still usable.
      expect((await conn.execute('SELECT 1')).single.single, 1);
    });

    test('simple query keeps returning undecoded text', () async {
      final result = await conn.execute(
        'SELECT ARRAY[1.5, 2]::numeric[]',
        queryMode: QueryMode.simple,
      );
      expect(result.single.single, isA<UndecodedBytes>());
    });
  });
}
