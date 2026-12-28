import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:postgres/postgres.dart';
import 'package:postgres/src/types/binary_codec.dart';
import 'package:postgres/src/types/text_codec.dart';
import 'package:postgres/src/types/type_registry.dart';
import 'package:test/test.dart';

import '../support/docker.dart';

void main() {
  withPostgresServer('Binary encoders with reversible tests', (server) {
    late Connection conn;

    Future expectReversible(
      String typeName,
      List values, {
      String? expectedDartType,
      bool skipNegative = false,
      Object negative = 'non-value',
    }) async {
      await conn.execute(
        'CREATE TEMPORARY TABLE IF NOT EXISTS t (v $typeName)',
      );

      for (final value in values) {
        final explicit = await conn.execute(
          Sql(
            r'SELECT $1',
            types: [TypeRegistry().resolveSubstitution(typeName)!],
          ),
          parameters: [value],
        );
        if (value is! double || !value.isNaN) {
          expect(explicit.single.single, value);
        } else {
          expect((explicit.first.first as double).isNaN, true);
        }

        final named = await conn.execute(
          Sql.named('SELECT @v:$typeName'),
          parameters: {'v': value},
        );
        if (value is! double || !value.isNaN) {
          expect(named.single.single, value);
        } else {
          expect((named.first.first as double).isNaN, true);
        }

        final inserted = await conn.execute(
          Sql.named('INSERT INTO t (v) VALUES (@v:$typeName) RETURNING v'),
          parameters: {'v': value},
        );
        if (value is! double || !value.isNaN) {
          expect(inserted.first.first, equals(value));
        } else {
          expect((inserted.first.first as double).isNaN, true);
        }
      }

      if (!skipNegative) {
        try {
          await conn.execute(
            Sql.named('INSERT INTO t (v) VALUES (@v:$typeName)'),
            parameters: {'v': negative},
          );
          fail('unreachable');
        } on FormatException catch (e) {
          expect(
            e.toString(),
            contains(
              expectedDartType == null
                  ? 'Expected: '
                  : 'Expected: $expectedDartType',
            ),
          );
        }
      }
    }

    setUp(() async {
      conn = await server.newConnection();
    });

    tearDown(() async {
      await conn.close();
    });

    test('bool', () async {
      await expectReversible('boolean', [
        null,
        true,
        false,
      ], expectedDartType: 'bool');
    });

    test('smallint', () async {
      await expectReversible('int2', [null, -1, 0, 1], expectedDartType: 'int');
    });

    test('integer', () async {
      await expectReversible('int4', [null, -1, 0, 1], expectedDartType: 'int');
    });

    test('serial', () async {
      await expectReversible('serial4', [0, 1], expectedDartType: 'int');
    });

    test('bigint', () async {
      await expectReversible('int8', [
        null,
        -1,
        0,
        1,
        999999999999,
      ], expectedDartType: 'int');
    });

    test('bigserial', () async {
      await expectReversible('serial8', [0, 1], expectedDartType: 'int');
    });

    test('text', () async {
      await expectReversible(
        'text',
        [null, '', 'foo', 'foo\n', 'foo\nbar;s'],
        negative: 0,
        expectedDartType: 'String',
      );
    });

    test('real', () async {
      await expectReversible('float4', [
        null,
        -1.0,
        0.0,
        1.0,
        double.nan,
      ], expectedDartType: 'double');
    });

    test('double', () async {
      await expectReversible('float8', [
        null,
        -1.0,
        0.0,
        1.0,
        double.negativeInfinity,
        double.infinity,
      ], expectedDartType: 'double');
    });

    test('date', () async {
      await expectReversible('date', [
        null,
        DateTime.utc(1920, 10, 1),
        DateTime.utc(2120, 10, 5),
        DateTime.utc(2016, 10, 1),
      ], expectedDartType: 'DateTime');
    });

    test('dateArray', () async {
      await expectReversible('_date', [
        null,
        <DateTime>[],
        [
          null,
          DateTime.utc(1920, 10, 1),
          DateTime.utc(2120, 10, 5),
          DateTime.utc(2016, 10, 1),
        ],
      ], expectedDartType: 'List<DateTime?>');
    });

    test('date with a time of day keeps its calendar day', () async {
      final rs = await conn.execute(
        Sql(r'SELECT $1::text, $2::text', types: [Type.date, Type.dateArray]),
        parameters: [
          DateTime.utc(1985, 6, 1, 10, 30),
          [DateTime.utc(1999, 12, 31, 12), DateTime.utc(2024, 3, 15, 18, 30)],
        ],
      );
      expect(rs.single, ['1985-06-01', '{1999-12-31,2024-03-15}']);
    });

    test('timestamp', () async {
      await expectReversible('timestamp', [
        null,
        DateTime.utc(1920, 10, 1),
        DateTime.utc(2120, 10, 5),
        DateTime.utc(2016, 10, 1),
      ], expectedDartType: 'DateTime');
    });

    test('timestamptz', () async {
      await expectReversible('timestamptz', [
        null,
        DateTime.utc(1920, 10, 1),
        DateTime.utc(2120, 10, 5),
        DateTime.utc(2016, 10, 1),
      ], expectedDartType: 'DateTime');
    });

    test('interval', () async {
      await expectReversible('interval', [
        null,
        Interval(microseconds: 12345678),
        Interval(days: 1, microseconds: 15),
        Interval(days: -1, months: 5),
      ], expectedDartType: 'Interval');
    });

    test('numeric', () async {
      await expectReversible('numeric', [
        null,
        '-123400000.20000',
        '-123400001.00002',
        '1000000000000000000000000000.0000000000000000000000000001',
        '3141592653589793238462643383279502.1618033988749894848204586834365638',
        '-3141592653589793238462643383279502.1618033988749894848204586834365638',
        '0',
        '0.0',
        '0.1',
        '0.0001',
        '0.00001',
        '0.000001',
        '0.000000001',
        '1.000000000',
        '1000.000000000',
        '10000.000000000',
        '100000000.00000000',
        'NaN',
        'Infinity',
        '-Infinity',
      ], expectedDartType: 'String');
    });

    test('numeric in exponent notation', () async {
      for (final (value, text) in [
        (1e-7, '0.0000001'),
        (-1.5e-10, '-0.00000000015'),
        (1e21, '1000000000000000000000'),
        ('1.500e1', '15.00'),
      ]) {
        final rs = await conn.execute(
          Sql.named('SELECT @v:numeric::text'),
          parameters: {'v': value},
        );
        expect(rs.single.single, text, reason: '$value');
      }
    });

    test('jsonb', () async {
      await expectReversible('jsonb', [
        null,
        'string',
        2,
        ['foo'],
        {
          'key': 'val',
          'key1': 1,
          'array': ['foo'],
        },
      ], skipNegative: true);

      try {
        await conn.execute(
          Sql.named('INSERT INTO t (v) VALUES (@v:jsonb)'),
          parameters: {'v': DateTime.now()},
        );
        fail('unreachable');
      } on JsonUnsupportedObjectError catch (_) {}
    });

    test('bytea', () async {
      await expectReversible('bytea', [
        null,
        [0],
        [1, 2, 3, 4, 5],
        [255, 254, 253],
      ], expectedDartType: 'List<int>');
    });

    test('uuid', () async {
      await expectReversible(
        'uuid',
        [
          null,
          '00000000-0000-0000-0000-000000000000',
          '12345678-abcd-efab-cdef-012345678901',
        ],
        negative: 0,
        expectedDartType: 'String',
      );
    });

    test('uuidArray', () async {
      await expectReversible('_uuid', [
        null,
        <String>[],
        [
          null,
          '00000000-0000-0000-0000-000000000000',
          '12345678-abcd-efab-cdef-012345678901',
        ],
      ], expectedDartType: 'List<String?>');
    });

    test('Invalid UUID encoding', () async {
      final invalids = [
        'z0000000-0000-0000-0000-000000000000',
        '0000000-0000-0000-0000-000000000000',
        '00000000-0000-0000-0000-000000000000f',
      ];

      await conn.execute('CREATE TEMPORARY TABLE IF NOT EXISTS t (v uuid)');

      for (final value in invalids) {
        try {
          await conn.execute(
            Sql.named('INSERT INTO t (v) VALUES (@v:uuid) RETURNING v'),
            parameters: {'v': value},
          );
          fail('unreachable');
        } on FormatException catch (e) {
          expect(e.toString(), contains('Invalid UUID string'));
        }
      }
    });

    test('char', () async {
      await expectReversible(
        'char',
        [null, 'a'],
        negative: 0,
        expectedDartType: 'String',
      );
    });

    test('varchar', () async {
      await expectReversible(
        'varchar',
        [null, '', 'foo', 'foo\n', 'foo\nbar;s'],
        negative: 0,
        expectedDartType: 'String',
      );
    });

    test('json', () async {
      await expectReversible('json', [
        null,
        'string',
        2,
        ['foo'],
        {
          'key': 'val',
          'key1': 1,
          'array': ['foo'],
        },
      ], skipNegative: true);

      try {
        await conn.execute(
          Sql.named('INSERT INTO t (v) VALUES (@v:jsonb)'),
          parameters: {'v': DateTime.now()},
        );
        fail('unreachable');
      } on JsonUnsupportedObjectError catch (_) {}

      try {
        await conn.execute(
          Sql.named('INSERT INTO t (v) VALUES (@v:json)'),
          parameters: {'v': DateTime.now()},
        );
        fail('unreachable');
      } on JsonUnsupportedObjectError catch (_) {}
    });

    test('point', () async {
      await expectReversible('point', [
        null,
        Point(0, 0),
        Point(100, 123.456),
        Point(0.001, -999),
      ], expectedDartType: 'Point');
    });

    test('booleanArray', () async {
      await expectReversible('_bool', [
        null,
        <bool>[],
        [null, false, true],
        [true],
      ], expectedDartType: 'List<bool?>');
    });

    test('smallIntegerArray', () async {
      await expectReversible('_int2', [
        null,
        <int>[],
        [null, -1, 0, 200],
        [-123],
      ], expectedDartType: 'List<int?>');
    });

    test('integerArray', () async {
      await expectReversible('_int4', [
        null,
        <int>[],
        [null, -1, 0, 200],
        [-123],
      ], expectedDartType: 'List<int?>');
    });

    test('bigIntegerArray', () async {
      await expectReversible('_int8', [
        null,
        <int>[],
        [null, -1, 0, 200],
        [-123],
      ], expectedDartType: 'List<int?>');
    });

    test('timestampArray', () async {
      await expectReversible('_timestamp', [
        null,
        <DateTime>[],
        [
          null,
          DateTime.utc(1970),
          DateTime.fromMicrosecondsSinceEpoch(12345678, isUtc: true),
          DateTime.timestamp(),
        ],
      ], expectedDartType: 'List<DateTime?>');
    });

    test('timestampTzArray', () async {
      await expectReversible('_timestamptz', [
        null,
        <DateTime>[],
        [
          null,
          DateTime.utc(1970),
          DateTime.fromMicrosecondsSinceEpoch(12345678, isUtc: true),
          DateTime.timestamp(),
        ],
      ], expectedDartType: 'List<DateTime?>');
    });

    test('doubleArray', () async {
      await expectReversible('_float8', [
        null,
        <double>[],
        [null, -123.0, 0.0, 1.0],
        [0.001, 45.678],
      ], expectedDartType: 'List<double?>');
    });

    test('varCharArray', () async {
      await expectReversible(
        '_varchar',
        [
          null,
          <String>[],
          [null, '', 'foo', 'foo\n', 'foo\nbar;s'],
        ],
        negative: 0,
        expectedDartType: 'List<String?>',
      );
    });

    test('an array decodes as List<T?> whether or not it is empty or has a '
        'NULL', () async {
      final row = (await conn.execute(
        "SELECT '{}'::text[], '{a}'::text[], '{}'::int4[], '{}'::bool[], "
        "'{1,2}'::int4[], '{1,NULL}'::int4[], '{{1,2},{3,4}}'::int4[]",
      )).single;
      expect(row[0], _isExactly<List<String?>>());
      expect(row[1], _isExactly<List<String?>>());
      expect(row[2], _isExactly<List<int?>>());
      expect(row[3], _isExactly<List<bool?>>());
      expect(row[4], _isExactly<List<int?>>());
      expect(row[5], _isExactly<List<int?>>());
      final nested = row[6] as List;
      expect(nested, _isExactly<List<Object?>>());
      expect(nested.first, _isExactly<List<int?>>());
    });

    test('textArray', () async {
      await expectReversible(
        '_text',
        [
          null,
          <String>[],
          [null, '', 'foo', 'foo\n', 'foo\nbar;s'],
        ],
        negative: 0,
        expectedDartType: 'List<String?>',
      );
    });

    // Postgres array columns aren't dimension-typed: a column declared e.g.
    // `int4[]` can hold a 1-D or N-D array interchangeably, and the same
    // type OID (`_int4`/`_bool`/`_varchar`) is used regardless.
    test(
      '2D/3D integerArray round-trips through binary encode/decode',
      () async {
        await expectReversible('_int4', [
          [
            [1, 2],
            [3, 4],
          ],
          [
            [null, -1],
            [0, 200],
          ],
          [
            [
              [1, 2],
              [3, 4],
            ],
            [
              [5, 6],
              [7, 8],
            ],
          ],
        ], skipNegative: true);
      },
    );

    test('2D booleanArray round-trips through binary encode/decode', () async {
      await expectReversible('_bool', [
        [
          [true, false],
          [false, true],
        ],
      ], skipNegative: true);
    });

    test('2D doubleArray round-trips through binary encode/decode', () async {
      await expectReversible('_float8', [
        [
          [1.5, 2.5],
          [3.5, 4.5],
        ],
      ], skipNegative: true);
    });

    test('2D varCharArray round-trips through binary encode/decode', () async {
      await expectReversible('_varchar', [
        [
          ['a', 'b'],
          ['c', null],
        ],
      ], skipNegative: true);
    });

    test('irregular (non-rectangular) array parameters throw instead of '
        'sending malformed bytes', () async {
      final type = TypeRegistry().resolveSubstitution('_int4')!;
      await expectLater(
        conn.execute(
          Sql(r'SELECT $1', types: [type]),
          parameters: [
            [
              [1, 2],
              [3],
            ],
          ],
        ),
        throwsA(isA<FormatException>()),
      );
    });

    test('jsonbArray', () async {
      await expectReversible('_jsonb', [
        null,
        [],
        ['', 'foo', 'foo\n', 'foo\nbar;s', 2, 0.1, true],
        [
          {'a': false},
          {},
          2,
          ['a'],
          {
            'a': ['b'],
          },
        ],
      ], skipNegative: true);

      try {
        await conn.execute(
          Sql.named('INSERT INTO t (v) VALUES (@v:_jsonb)'),
          parameters: {
            'v': [DateTime.now()],
          },
        );
        fail('unreachable');
      } on JsonUnsupportedObjectError catch (_) {}
    });

    test('void', () async {
      final result = await conn.execute(Sql.named('SELECT NULL::void AS r'));
      expect(result.schema.columns.single.typeOid, TypeOid.voidType);

      expect(result, [
        [null],
      ]);

      await expectLater(
        () => conn.execute(
          Sql(r'SELECT $1 AS r', types: [Type.voidType]),
          parameters: [1],
        ),
        throwsArgumentError,
      );
    });

    test('regtype', () async {
      await expectReversible('regtype', [
        null,
        Type.bigInteger,
        Type.voidType,
      ], skipNegative: true);
    });

    test('issue #22', () async {
      // TODO: investigate
      // await conn.execute(Sql.named('SELECT TO_TIMESTAMP(@ts / 1000)'),
      //     parameters: {'ts': 1640556171599});
      await conn.execute(
        Sql.named('SELECT TO_TIMESTAMP(@ts:int8 / 1000)'),
        parameters: {'ts': 1640556171599},
      );
    });

    test('time', () async {
      await expectReversible('time', [
        null,
        Time(16, 0, 44, 0, 888),
        Time.fromMicroseconds(57644000888),
        Time(0, 0, 0, 0, 86400000000),
        Time(0),
      ], expectedDartType: 'Time');
    });

    test('timeArray', () async {
      await expectReversible('_time', [
        null,
        <Time>[],
        [
          null,
          Time(16, 0, 44, 0, 888),
          Time.fromMicroseconds(57644000888),
          Time(0, 0, 0, 0, 86400000000),
          Time(0),
        ],
      ], expectedDartType: 'List<Time?>');
    });

    test('line', () async {
      await expectReversible('line', [
        null,
        Line(1, 2, 3),
        Line(.0002, .000001, 100000),
      ], expectedDartType: 'Line');
    });

    test('lseg', () async {
      await expectReversible('lseg', [
        null,
        LineSegment(Point(1, 2), Point(3, 4)),
        LineSegment(Point(1, 2), Point(1, 2)),
      ], expectedDartType: 'LineSegment');
    });

    test('box', () async {
      await expectReversible('box', [
        null,
        Box(Point(1.23, 2), Point(3, 4)),
        // Check all box coordinate permutations are reordered correctly
        Box(Point(-1, 1), Point(1, -1)),
        Box(Point(1, -1), Point(-1, 1)),
        Box(Point(1, 1), Point(-1, -1)),
        Box(Point(-1, -1), Point(1, 1)),
        Box(Point(0, 0), Point(-1, 0)),
        Box(Point(0, 0), Point(0, 0)),
      ], expectedDartType: 'Box');
    });

    test('polygon', () async {
      await expectReversible('polygon', [
        null,
        Polygon([Point(0, 0)]),
        Polygon([Point(1, 2), Point(3, 4), Point(5, 6), Point(7, 8.2)]),
        Polygon([Point(1, 2), Point(3, 4), Point(5, 6), Point(-7, -8.2)]),
      ], expectedDartType: 'Polygon');
    });

    test('path', () async {
      await expectReversible('path', [
        null,
        Path([Point(0, 0)], open: false),
        Path([
          Point(1, 2),
          Point(3, 4),
          Point(5, 6),
          Point(7, 8.2),
        ], open: true),
        Path([
          Point(1, 2),
          Point(3, 4),
          Point(5, 6),
          Point(-7, -8.2),
        ], open: true),
      ], expectedDartType: 'Path');
    });

    test('circle', () async {
      await expectReversible('circle', [
        null,
        Circle(Point(0, 0), 0),
        Circle(Point(-1, 1), 1.234),
      ], expectedDartType: 'Circle');
    });

    test('int4range', () async {
      await expectReversible('int4range', [
        null,
        // normal ranges
        IntRange(4, 4, Bounds(Bound.inclusive, Bound.inclusive)),
        IntRange(4, 5, Bounds(Bound.inclusive, Bound.inclusive)),
        IntRange(4, 6, Bounds(Bound.exclusive, Bound.exclusive)),
        // partially unbounded ranges
        IntRange(null, 4, Bounds(Bound.inclusive, Bound.exclusive)),
        IntRange(4, null, Bounds(Bound.inclusive, Bound.exclusive)),
        IntRange(null, 4, Bounds(Bound.exclusive, Bound.inclusive)),
        IntRange(4, null, Bounds(Bound.exclusive, Bound.inclusive)),
        // unbounded ranges
        IntRange(null, null, Bounds(Bound.exclusive, Bound.inclusive)),
        IntRange(null, null, Bounds(Bound.exclusive, Bound.exclusive)),
        IntRange(null, null, Bounds(Bound.inclusive, Bound.exclusive)),
        IntRange(null, null, Bounds(Bound.inclusive, Bound.inclusive)),
        // empty ranges
        IntRange(4, 4, Bounds(Bound.exclusive, Bound.exclusive)),
        IntRange(4, 4, Bounds(Bound.inclusive, Bound.exclusive)),
        IntRange(4, 4, Bounds(Bound.exclusive, Bound.inclusive)),
        IntRange(4, 5, Bounds(Bound.exclusive, Bound.exclusive)),
      ], expectedDartType: 'IntRange');
    });

    test('int8range', () async {
      await expectReversible('int8range', [
        null,
        // normal ranges
        IntRange(4, 4, Bounds(Bound.inclusive, Bound.inclusive)),
        IntRange(4, 5, Bounds(Bound.inclusive, Bound.inclusive)),
        IntRange(4, 6, Bounds(Bound.exclusive, Bound.exclusive)),
        // partially unbounded ranges
        IntRange(null, 4, Bounds(Bound.inclusive, Bound.exclusive)),
        IntRange(4, null, Bounds(Bound.inclusive, Bound.exclusive)),
        IntRange(null, 4, Bounds(Bound.exclusive, Bound.inclusive)),
        IntRange(4, null, Bounds(Bound.exclusive, Bound.inclusive)),
        // unbounded ranges
        IntRange(null, null, Bounds(Bound.exclusive, Bound.inclusive)),
        IntRange(null, null, Bounds(Bound.exclusive, Bound.exclusive)),
        IntRange(null, null, Bounds(Bound.inclusive, Bound.exclusive)),
        IntRange(null, null, Bounds(Bound.inclusive, Bound.inclusive)),
        // empty ranges
        IntRange(4, 4, Bounds(Bound.exclusive, Bound.exclusive)),
        IntRange(4, 4, Bounds(Bound.inclusive, Bound.exclusive)),
        IntRange(4, 4, Bounds(Bound.exclusive, Bound.inclusive)),
        IntRange(4, 5, Bounds(Bound.exclusive, Bound.exclusive)),
      ], expectedDartType: 'IntRange');
    });

    test('daterange', () async {
      await expectReversible('daterange', [
        null,
        // normal ranges
        DateRange(
          DateTime.utc(2000, 4, 4),
          DateTime.utc(2000, 4, 4, 12),
          Bounds(Bound.inclusive, Bound.inclusive),
        ),
        DateRange(
          DateTime.utc(2000, 4, 4),
          DateTime.utc(2000, 4, 5),
          Bounds(Bound.inclusive, Bound.inclusive),
        ),
        DateRange(
          DateTime.utc(2000, 4, 4),
          DateTime.utc(2000, 4, 6),
          Bounds(Bound.exclusive, Bound.exclusive),
        ),
        // partially unbounded ranges
        DateRange(
          null,
          DateTime.utc(2000, 4, 4),
          Bounds(Bound.inclusive, Bound.exclusive),
        ),
        DateRange(
          DateTime.utc(2000, 4, 4),
          null,
          Bounds(Bound.inclusive, Bound.exclusive),
        ),
        DateRange(
          null,
          DateTime.utc(2000, 4, 4),
          Bounds(Bound.exclusive, Bound.inclusive),
        ),
        DateRange(
          DateTime.utc(2000, 4, 4),
          null,
          Bounds(Bound.exclusive, Bound.inclusive),
        ),
        // unbounded ranges
        DateRange(null, null, Bounds(Bound.exclusive, Bound.inclusive)),
        DateRange(null, null, Bounds(Bound.exclusive, Bound.exclusive)),
        DateRange(null, null, Bounds(Bound.inclusive, Bound.exclusive)),
        DateRange(null, null, Bounds(Bound.inclusive, Bound.inclusive)),
        // empty ranges
        DateRange(
          DateTime.utc(2000, 4, 4),
          DateTime.utc(2000, 4, 4, 12),
          Bounds(Bound.exclusive, Bound.exclusive),
        ),
        DateRange(
          DateTime.utc(2000, 4, 4),
          DateTime.utc(2000, 4, 4),
          Bounds(Bound.inclusive, Bound.exclusive),
        ),
        DateRange(
          DateTime.utc(2000, 4, 4),
          DateTime.utc(2000, 4, 4),
          Bounds(Bound.exclusive, Bound.inclusive),
        ),
        DateRange(
          DateTime.utc(2000, 4, 4),
          DateTime.utc(2000, 4, 5),
          Bounds(Bound.exclusive, Bound.exclusive),
        ),
      ], expectedDartType: 'DateRange');
    });

    test('tsrange', () async {
      await expectReversible('tsrange', [
        null,
        // normal ranges
        DateTimeRange(
          DateTime.utc(2000, 4, 4),
          DateTime.utc(2000, 4, 4, 12),
          Bounds(Bound.inclusive, Bound.inclusive),
        ),
        DateTimeRange(
          DateTime.utc(2000, 4, 4),
          DateTime.utc(2000, 4, 5),
          Bounds(Bound.inclusive, Bound.inclusive),
        ),
        DateTimeRange(
          DateTime.utc(2000, 4, 4),
          DateTime.utc(2000, 4, 6),
          Bounds(Bound.exclusive, Bound.exclusive),
        ),
        // partially unbounded ranges
        DateTimeRange(
          null,
          DateTime.utc(2000, 4, 4),
          Bounds(Bound.inclusive, Bound.exclusive),
        ),
        DateTimeRange(
          DateTime.utc(2000, 4, 4),
          null,
          Bounds(Bound.inclusive, Bound.exclusive),
        ),
        DateTimeRange(
          null,
          DateTime.utc(2000, 4, 4),
          Bounds(Bound.exclusive, Bound.inclusive),
        ),
        DateTimeRange(
          DateTime.utc(2000, 4, 4),
          null,
          Bounds(Bound.exclusive, Bound.inclusive),
        ),
        // unbounded ranges
        DateTimeRange(null, null, Bounds(Bound.exclusive, Bound.inclusive)),
        DateTimeRange(null, null, Bounds(Bound.exclusive, Bound.exclusive)),
        DateTimeRange(null, null, Bounds(Bound.inclusive, Bound.exclusive)),
        DateTimeRange(null, null, Bounds(Bound.inclusive, Bound.inclusive)),
        // empty ranges
        DateTimeRange(
          DateTime.utc(2000, 4, 4),
          DateTime.utc(2000, 4, 4),
          Bounds(Bound.exclusive, Bound.exclusive),
        ),
        DateTimeRange(
          DateTime.utc(2000, 4, 4),
          DateTime.utc(2000, 4, 4),
          Bounds(Bound.inclusive, Bound.exclusive),
        ),
        DateTimeRange(
          DateTime.utc(2000, 4, 4),
          DateTime.utc(2000, 4, 4),
          Bounds(Bound.exclusive, Bound.inclusive),
        ),
        DateTimeRange(
          DateTime.utc(2000, 4, 4),
          DateTime.utc(2000, 4, 5),
          Bounds(Bound.exclusive, Bound.exclusive),
        ),
      ], expectedDartType: 'DateTimeRange');
    });

    test('tstzrange', () async {
      await expectReversible('tstzrange', [
        null,
        // normal ranges
        DateTimeRange(
          DateTime.utc(2000, 4, 4),
          DateTime.utc(2000, 4, 4, 12),
          Bounds(Bound.inclusive, Bound.inclusive),
        ),
        DateTimeRange(
          DateTime.utc(2000, 4, 4),
          DateTime.utc(2000, 4, 5),
          Bounds(Bound.inclusive, Bound.inclusive),
        ),
        DateTimeRange(
          DateTime.utc(2000, 4, 4),
          DateTime.utc(2000, 4, 6),
          Bounds(Bound.exclusive, Bound.exclusive),
        ),
        // partially unbounded ranges
        DateTimeRange(
          null,
          DateTime.utc(2000, 4, 4),
          Bounds(Bound.inclusive, Bound.exclusive),
        ),
        DateTimeRange(
          DateTime.utc(2000, 4, 4),
          null,
          Bounds(Bound.inclusive, Bound.exclusive),
        ),
        DateTimeRange(
          null,
          DateTime.utc(2000, 4, 4),
          Bounds(Bound.exclusive, Bound.inclusive),
        ),
        DateTimeRange(
          DateTime.utc(2000, 4, 4),
          null,
          Bounds(Bound.exclusive, Bound.inclusive),
        ),
        // unbounded ranges
        DateTimeRange(null, null, Bounds(Bound.exclusive, Bound.inclusive)),
        DateTimeRange(null, null, Bounds(Bound.exclusive, Bound.exclusive)),
        DateTimeRange(null, null, Bounds(Bound.inclusive, Bound.exclusive)),
        DateTimeRange(null, null, Bounds(Bound.inclusive, Bound.inclusive)),
        // empty ranges
        DateTimeRange(
          DateTime.utc(2000, 4, 4),
          DateTime.utc(2000, 4, 4),
          Bounds(Bound.exclusive, Bound.exclusive),
        ),
        DateTimeRange(
          DateTime.utc(2000, 4, 4),
          DateTime.utc(2000, 4, 4),
          Bounds(Bound.inclusive, Bound.exclusive),
        ),
        DateTimeRange(
          DateTime.utc(2000, 4, 4),
          DateTime.utc(2000, 4, 4),
          Bounds(Bound.exclusive, Bound.inclusive),
        ),
        DateTimeRange(
          DateTime.utc(2000, 4, 4),
          DateTime.utc(2000, 4, 5),
          Bounds(Bound.exclusive, Bound.exclusive),
        ),
      ], expectedDartType: 'DateTimeRange');
    });

    test('ambiguous nulls', () async {
      final statement = await conn.prepare(
        Sql.indexed('SELECT @1:json IS NULL'),
      );

      // By default, null values in Dart are mapped to null values in SQL.
      expect(await statement.run([TypedValue<Object>(Type.json, null)]), [
        [true],
      ]);

      // For JSON types with have their own distinct null representation, we
      // can use that instead:
      expect(
        await statement.run([
          TypedValue<Object>(Type.json, null, isSqlNull: false),
        ]),
        [
          [false],
        ],
      );
    });

    test("can't bind non-null Dart value as null", () async {
      await expectLater(
        () async => await conn.execute(
          Sql.indexed('SELECT @1'),
          parameters: [
            TypedValue(Type.json, {'hello': 'world'}, isSqlNull: true),
          ],
        ),
        throwsArgumentError,
      );
    });
  });

  group('Text encoders', () {
    final encoder = PostgresTextEncoder();

    test('Escape strings', () {
      //                                                       '   b   o    b   '
      expect(
        utf8.encode(encoder.convert('bob')),
        equals([39, 98, 111, 98, 39]),
      );

      //                                                         '   b   o   \n   b   '
      expect(
        utf8.encode(encoder.convert('bo\nb')),
        equals([39, 98, 111, 10, 98, 39]),
      );

      //                                                         '   b   o   \r   b   '
      expect(
        utf8.encode(encoder.convert('bo\rb')),
        equals([39, 98, 111, 13, 98, 39]),
      );

      //                                                         '   b   o  \b   b   '
      expect(
        utf8.encode(encoder.convert('bo\bb')),
        equals([39, 98, 111, 8, 98, 39]),
      );

      //                                                     '   '   '   '
      expect(utf8.encode(encoder.convert("'")), equals([39, 39, 39, 39]));

      //                                                      '   '   '   '   '   '
      expect(
        utf8.encode(encoder.convert("''")),
        equals([39, 39, 39, 39, 39, 39]),
      );

      //                                                       '   '   '   '   '   '
      expect(
        utf8.encode(encoder.convert("''")),
        equals([39, 39, 39, 39, 39, 39]),
      );

      //                                                       sp   E   '   \   \   '   '   '   '   '
      expect(
        utf8.encode(encoder.convert(r"\''")),
        equals([32, 69, 39, 92, 92, 39, 39, 39, 39, 39]),
      );

      //                                                      sp   E   '   \   \   '   '   '
      expect(
        utf8.encode(encoder.convert(r"\'")),
        equals([32, 69, 39, 92, 92, 39, 39, 39]),
      );
    });

    test('Encode Uint8List as bytea, not as an int array literal', () {
      expect(
        encoder.convert(
          Uint8List.fromList([0, 1, 127, 255]),
          escapeStrings: false,
        ),
        r'\x00017fff',
      );

      //  sp   E   '   \   \   x   0   0   f  f   '
      expect(
        utf8.encode(encoder.convert(Uint8List.fromList([0, 255]))),
        equals([32, 69, 39, 92, 92, 120, 48, 48, 102, 102, 39]),
      );

      expect(encoder.convert(Uint8List(0), escapeStrings: false), r'\x');
    });

    test('Encode lists containing null elements', () {
      expect(encoder.convert([null, 1, 2], escapeStrings: false), '{NULL,1,2}');
      expect(
        encoder.convert(['a', null, 'b'], escapeStrings: false),
        '{"a",NULL,"b"}',
      );
      expect(
        encoder.convert([null, null], escapeStrings: false),
        '{NULL,NULL}',
      );
      expect(
        encoder.convert([null, true, false], escapeStrings: false),
        '{NULL,true,false}',
      );
    });

    test('Encode lists of DateTime', () {
      expect(
        encoder.convert([
          DateTime.utc(2020, 1, 1),
          DateTime.utc(2021, 6, 15, 4, 5, 6),
        ], escapeStrings: false),
        '{"2020-01-01T00:00:00.000Z","2021-06-15T04:05:06.000Z"}',
      );
      expect(
        encoder.convert([
          DateTime.utc(2020, 1, 1),
          null,
          DateTime.utc(-10, 6, 15),
        ], escapeStrings: false),
        '{"2020-01-01T00:00:00.000Z",NULL,"0011-06-15T00:00:00.000Z BC"}',
      );
    });

    test('Encode DateTime', () {
      // Get users current timezone
      final tz = DateTime(2001, 2, 3).timeZoneOffset;
      final tzOffsetDelimiter =
          '${tz.isNegative ? '-' : '+'}'
          '${tz.abs().inHours.toString().padLeft(2, '0')}'
          ':${(tz.abs().inMinutes % 60).toString().padLeft(2, '0')}';

      final pairs = {
        '2001-02-03T00:00:00.000$tzOffsetDelimiter': DateTime(
          2001,
          DateTime.february,
          3,
        ),
        '2001-02-03T04:05:06.000$tzOffsetDelimiter': DateTime(
          2001,
          DateTime.february,
          3,
          4,
          5,
          6,
          0,
        ),
        '2001-02-03T04:05:06.999$tzOffsetDelimiter': DateTime(
          2001,
          DateTime.february,
          3,
          4,
          5,
          6,
          999,
        ),
        // Dart's astronomical year numbering (year 0 = 1 BC, year -1 = 2 BC,
        // ...) is the inverse of Postgres's BC year numbering, so the BC
        // year here is `1 - astronomicalYear`: year -10 -> 11 BC.
        '0011-02-03T04:05:06.123$tzOffsetDelimiter BC': DateTime(
          -10,
          DateTime.february,
          3,
          4,
          5,
          6,
          123,
        ),
        '0011-02-03T04:05:06.000$tzOffsetDelimiter BC': DateTime(
          -10,
          DateTime.february,
          3,
          4,
          5,
          6,
          0,
        ),
        '12346-02-03T04:05:06.000$tzOffsetDelimiter BC': DateTime(
          -12345,
          DateTime.february,
          3,
          4,
          5,
          6,
          0,
        ),
        '012345-02-03T04:05:06.000$tzOffsetDelimiter': DateTime(
          12345,
          DateTime.february,
          3,
          4,
          5,
          6,
          0,
        ),
      };

      pairs.forEach((k, v) {
        expect(encoder.convert(v, escapeStrings: false), "'$k'");
      });
    });

    test('Encode local DateTime has exactly one timezone suffix', () {
      // On some platforms toIso8601String() for a local DateTime already includes a
      // timezone suffix (e.g. '+0200'), causing the encoder to produce '...+0200+02:00'.
      // The expected format after encoding is 'YYYY-MM-DDTHH:MM:SS.mmm±HH:MM'
      final localDateTimes = [
        DateTime(2024, 5, 8, 8, 22, 1),
        DateTime(2001, 1, 1, 0, 0, 0),
        DateTime(2024, 12, 31, 23, 59, 59, 999),
      ];
      // Single ±HH:MM at the end, nothing after it.
      final validPattern = RegExp(
        r"^'\d+-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d+[+-]\d{2}:\d{2}'$",
      );
      for (final dt in localDateTimes) {
        final encoded = encoder.convert(dt, escapeStrings: false);
        expect(
          encoded,
          matches(validPattern),
          reason:
              'encoded "$encoded" has unexpected format (possible double timezone suffix)',
        );
      }
    });

    test('Encode Double', () {
      final pairs = {
        'nan': double.nan,
        'infinity': double.infinity,
        '-infinity': double.negativeInfinity,
        '1.7976931348623157e+308': double.maxFinite,
        '5e-324': double.minPositive,
        '-0.0': -0.0,
        '0.0': 0.0,
      };

      pairs.forEach((k, v) {
        expect(encoder.convert(v, escapeStrings: false), k);
      });

      // As an SQL literal, the special values are quoted.
      expect(encoder.convert(double.nan), "'nan'");
      expect(encoder.convert(double.infinity), "'infinity'");
      expect(encoder.convert(double.negativeInfinity), "'-infinity'");
    });

    test('Encode special doubles in lists and points without SQL quotes', () {
      // A parameter value is not SQL: `float8in` rejects `'nan'`.
      expect(
        encoder.convert([
          1.5,
          double.nan,
          double.infinity,
          double.negativeInfinity,
          null,
        ], escapeStrings: false),
        '{1.5,nan,infinity,-infinity,NULL}',
      );
      expect(
        encoder.convert(Point(double.nan, -double.infinity)),
        '(nan, -infinity)',
      );
    });

    test('Encode Int', () {
      expect(encoder.convert(1), '1');
      expect(encoder.convert(1234324323), '1234324323');
      expect(encoder.convert(-1234324323), '-1234324323');
    });

    test('Encode Bool', () {
      expect(encoder.convert(true), 'TRUE');
      expect(encoder.convert(false), 'FALSE');
    });

    test('Encode JSONB', () {
      expect(encoder.convert({'a': 'b'}, escapeStrings: false), '{"a":"b"}');
      expect(encoder.convert({'a': true}, escapeStrings: false), '{"a":true}');
      expect(
        encoder.convert({'b': false}, escapeStrings: false),
        '{"b":false}',
      );
      expect(encoder.convert({'a': true}), '\'{"a":true}\'');
      expect(encoder.convert({'b': false}), '\'{"b":false}\'');
    });

    test('Attempt to infer unknown type throws exception', () {
      try {
        encoder.convert(Object());
        fail('unreachable');
      } on PgException catch (e) {
        expect(e.toString(), contains('Could not infer type'));
      }
    });
  });

  group('Binary decoders', () {
    test('Range with an unrecognized flag byte decodes as empty instead of '
        'throwing', () {
      final context = CodecContext.withDefaults();
      // Flag 32 (`RANGE_LB_NULL`) is a documented-but-"NOT USED" bit and
      // isn't one of the flag combinations this package's range decoder
      // handles.
      final bytes = Uint8List.fromList([32]);
      final result = PostgresBinaryDecoder.convert(
        context,
        TypeOid.integerRange,
        bytes,
      );
      expect(result, IntRange.empty());
    });

    test('Decodes a negative numeric between -1 and 0 with its leading '
        'zero', () {
      final context = CodecContext.withDefaults();
      Uint8List numericBytes(List<int> int16s) => Uint8List.fromList(
        int16s.expand((v) => [(v >> 8) & 0xff, v & 0xff]).toList(),
      );
      // Postgres's wire format for these values: ndigits, weight, sign,
      // dscale, then the base-10000 digits.
      for (final (bytes, text) in [
        (numericBytes([1, -1, 0x4000, 1, 5000]), '-0.5'),
        (numericBytes([1, -1, 0x4000, 4, 1]), '-0.0001'),
        (numericBytes([1, -2, 0x4000, 8, 1234]), '-0.00001234'),
        (numericBytes([2, 0, 0x4000, 1, 1, 5000]), '-1.5'),
        (numericBytes([1, -1, 0x0000, 1, 5000]), '0.5'),
      ]) {
        expect(
          PostgresBinaryDecoder.convert(context, TypeOid.numeric, bytes),
          text,
        );
      }
    });

    Uint8List int32be(int value) =>
        (ByteData(4)..setInt32(0, value)).buffer.asUint8List();
    Uint8List concatInt32s(List<int> values) =>
        Uint8List.fromList(values.expand(int32be).toList());

    test('Decodes a 2-dimensional int4[] (hand-built wire bytes, not '
        'round-tripped through this package\'s own encoder) into nested '
        'lists instead of misreading the second dimension\'s header as '
        'element data', () {
      final context = CodecContext.withDefaults();
      // Postgres's wire format for `'{{1,2},{3,4}}'::int4[]`:
      //   ndim=2, flags=0, elemtype=23 (int4)
      //   dim0: size=2, lowerbound=1
      //   dim1: size=2, lowerbound=1
      //   elements (row-major): len=4,1 len=4,2 len=4,3 len=4,4
      final bytes = concatInt32s([
        2, 0, TypeOid.integer, // header: ndim, flags, elemtype
        2, 1, // dim0: size, lower bound
        2, 1, // dim1: size, lower bound
        4, 1, 4, 2, 4, 3, 4, 4, // elements: (len, value) x4
      ]);
      final result = PostgresBinaryDecoder.convert(
        context,
        TypeOid.integerArray,
        bytes,
      );
      expect(result, [
        [1, 2],
        [3, 4],
      ]);
    });

    test('Decodes an empty array (ndim=0) as an empty list', () {
      final context = CodecContext.withDefaults();
      final bytes = concatInt32s([0, 0, TypeOid.integer]);
      final result = PostgresBinaryDecoder.convert(
        context,
        TypeOid.integerArray,
        bytes,
      );
      expect(result, <int>[]);
      expect(result, _isExactly<List<int?>>());
    });

    test('Decodes an array as List<T?> with or without a NULL', () {
      final context = CodecContext.withDefaults();
      for (final (elements, expected) in [
        ([4, 1, 4, 2], [1, 2]),
        ([4, 1, -1], [1, null]),
      ]) {
        final bytes = concatInt32s([1, 0, TypeOid.integer, 2, 1, ...elements]);
        final result = PostgresBinaryDecoder.convert(
          context,
          TypeOid.integerArray,
          bytes,
        );
        expect(result, expected);
        expect(result, _isExactly<List<int?>>());
      }
    });

    for (final (typeOid, elementOid, matcher) in [
      (TypeOid.integerArray, TypeOid.integer, _isExactly<List<int?>>()),
      (TypeOid.bigIntegerArray, TypeOid.bigInteger, _isExactly<List<int?>>()),
      (TypeOid.textArray, TypeOid.text, _isExactly<List<String?>>()),
      (TypeOid.varCharArray, TypeOid.varChar, _isExactly<List<String?>>()),
      (TypeOid.booleanArray, TypeOid.boolean, _isExactly<List<bool?>>()),
      (TypeOid.doubleArray, TypeOid.double, _isExactly<List<double?>>()),
      (TypeOid.uuidArray, TypeOid.uuid, _isExactly<List<String?>>()),
    ]) {
      test('An empty array (oid $typeOid) decodes as List<T?>', () {
        final context = CodecContext.withDefaults();
        // Empty array: ndim=0, flags=0, elemtype.
        final bytes = concatInt32s([0, 0, elementOid]);
        final result = PostgresBinaryDecoder.convert(context, typeOid, bytes);
        expect(result, matcher);
      });
    }

    Uint8List int64Bytes(int value) =>
        (ByteData(8)..setInt64(0, value)).buffer.asUint8List();
    Uint8List int32Bytes(int value) =>
        (ByteData(4)..setInt32(0, value)).buffer.asUint8List();

    for (final typeOid in [
      TypeOid.timestampWithoutTimezone,
      TypeOid.timestampWithTimezone,
    ]) {
      test('timestamp (oid $typeOid) infinity decodes as UndecodedBytes '
          'instead of throwing', () {
        final context = CodecContext.withDefaults();
        for (final micros in [
          9223372036854775807, // infinity
          -9223372036854775807 - 1, // -infinity
        ]) {
          final result = PostgresBinaryDecoder.convert(
            context,
            typeOid,
            int64Bytes(micros),
          );
          expect(result, isA<UndecodedBytes>());
        }
      });
    }

    test('date infinity decodes as UndecodedBytes instead of silently '
        'returning the wrong date', () {
      final context = CodecContext.withDefaults();
      for (final days in [
        2147483647, // infinity
        -2147483648, // -infinity
      ]) {
        final result = PostgresBinaryDecoder.convert(
          context,
          TypeOid.date,
          int32Bytes(days),
        );
        expect(result, isA<UndecodedBytes>());
      }
    });

    // Postgres's binary array format: ndim, has-null flag, element type,
    // a (size, lower bound) pair per dimension, then each element's length
    // and bytes.
    Uint8List arrayBytes(int elementOid, List<int> dims, List<Uint8List> els) {
      final builder = BytesBuilder()
        ..add(int32Bytes(dims.length))
        ..add(int32Bytes(0))
        ..add(int32Bytes(elementOid));
      for (final size in dims) {
        builder
          ..add(int32Bytes(size))
          ..add(int32Bytes(1));
      }
      for (final element in els) {
        builder
          ..add(int32Bytes(element.length))
          ..add(element);
      }
      return builder.toBytes();
    }

    // Postgres's binary range format: the flags byte, then the length and
    // bytes of each bound that is present.
    Uint8List rangeBytes(int flags, List<Uint8List> bounds) {
      final builder = BytesBuilder()..addByte(flags);
      for (final bound in bounds) {
        builder
          ..add(int32Bytes(bound.length))
          ..add(bound);
      }
      return builder.toBytes();
    }

    Matcher undecoded(Uint8List bytes) =>
        isA<UndecodedBytes>().having((v) => v.bytes, 'bytes', bytes);

    test('date[] with an infinity element decodes as UndecodedBytes instead '
        'of returning a wrong date', () {
      final context = CodecContext.withDefaults();
      for (final days in [2147483647, -2147483648]) {
        for (final bytes in [
          arrayBytes(TypeOid.date, [2], [int32Bytes(0), int32Bytes(days)]),
          arrayBytes(TypeOid.date, [2, 1], [int32Bytes(days), int32Bytes(0)]),
        ]) {
          expect(
            PostgresBinaryDecoder.convert(context, TypeOid.dateArray, bytes),
            undecoded(bytes),
          );
        }
      }
      expect(
        PostgresBinaryDecoder.convert(
          context,
          TypeOid.dateArray,
          arrayBytes(TypeOid.date, [1], [int32Bytes(1)]),
        ),
        [DateTime.utc(2000, 1, 2)],
      );
    });

    for (final (arrayOid, elementOid) in [
      (TypeOid.timestampArray, TypeOid.timestamp),
      (TypeOid.timestampTzArray, TypeOid.timestampTz),
    ]) {
      test('timestamp array (oid $arrayOid) with an infinity element decodes '
          'as UndecodedBytes instead of throwing', () {
        final context = CodecContext.withDefaults();
        for (final micros in [
          9223372036854775807, // infinity
          -9223372036854775807 - 1, // -infinity
        ]) {
          final bytes = arrayBytes(
            elementOid,
            [2],
            [int64Bytes(0), int64Bytes(micros)],
          );
          expect(
            PostgresBinaryDecoder.convert(context, arrayOid, bytes),
            undecoded(bytes),
          );
        }
      });
    }

    test('daterange with an infinity bound decodes as UndecodedBytes instead '
        'of throwing', () {
      final context = CodecContext.withDefaults();
      for (final bytes in [
        // [2000-01-01,infinity)
        rangeBytes(2, [int32Bytes(0), int32Bytes(2147483647)]),
        // [-infinity,2000-01-01)
        rangeBytes(2, [int32Bytes(-2147483648), int32Bytes(0)]),
        // [-infinity,)
        rangeBytes(18, [int32Bytes(-2147483648)]),
        // (,infinity)
        rangeBytes(8, [int32Bytes(2147483647)]),
      ]) {
        expect(
          PostgresBinaryDecoder.convert(context, TypeOid.dateRange, bytes),
          undecoded(bytes),
        );
      }
    });

    for (final typeOid in [TypeOid.timestampRange, TypeOid.timestampTzRange]) {
      test('timestamp range (oid $typeOid) with an infinity bound decodes as '
          'UndecodedBytes instead of throwing', () {
        final context = CodecContext.withDefaults();
        for (final bytes in [
          // [2000-01-01 00:00,infinity)
          rangeBytes(2, [int64Bytes(0), int64Bytes(9223372036854775807)]),
          // [-infinity,2000-01-01 00:00)
          rangeBytes(2, [int64Bytes(-9223372036854775807 - 1), int64Bytes(0)]),
          // [-infinity,)
          rangeBytes(18, [int64Bytes(-9223372036854775807 - 1)]),
          // (,infinity)
          rangeBytes(8, [int64Bytes(9223372036854775807)]),
        ]) {
          expect(
            PostgresBinaryDecoder.convert(context, typeOid, bytes),
            undecoded(bytes),
          );
        }
      });
    }
  });

  group('Binary numeric encoder', () {
    Uint8List encode(Object value) =>
        PostgresBinaryEncoder(TypeOid.numeric).convert(value, utf8);
    Object? decode(Uint8List bytes) => PostgresBinaryDecoder.convert(
      CodecContext.withDefaults(),
      TypeOid.numeric,
      bytes,
    );

    test('Encodes doubles that print in exponent notation', () {
      for (final (value, digits) in [
        (1e-7, '0.0000001'),
        (1.5e-10, '0.00000000015'),
        (1e21, '1000000000000000000000'),
        (1.2345678901234569e+23, '123456789012345690000000'),
      ]) {
        expect(encode(value), encode(digits), reason: '$value');
        expect(decode(encode(value)), digits, reason: '$value');
      }
    });

    test('Encodes strings in exponent notation as Postgres reads them', () {
      // What `SELECT '<input>'::numeric` gives in PostgreSQL 17.
      for (final (input, digits) in [
        ('1e-7', '0.0000001'),
        ('1.500e1', '15.00'),
        ('1.50e2', '150'),
        ('-2.5E3', '-2500'),
        ('+1.5e+10', '15000000000'),
        ('.5e1', '5'),
        ('5.e-1', '0.5'),
      ]) {
        expect(encode(input), encode(digits), reason: input);
      }
    });

    test('Encodes the limits of numeric in exponent notation', () {
      expect(decode(encode('1e131071')), '1${'0' * 131071}');
      expect(decode(encode('1e-16383')), '0.${'0' * 16382}1');
    });

    test('Rejects malformed exponent notation', () {
      for (final input in [
        'e5',
        '.e5',
        '1e',
        '1e5.5',
        '1e131072',
        '1e131073',
        '1e-16384',
        '1e-32768',
      ]) {
        expect(
          () => encode(input),
          throwsA(isA<FormatException>()),
          reason: input,
        );
      }
    });
  });

  group('Text decoders', () {
    for (final typeOid in [
      TypeOid.timestampWithoutTimezone,
      TypeOid.timestampWithTimezone,
      TypeOid.date,
    ]) {
      test('date/timestamp (oid $typeOid) infinity decodes as UndecodedBytes '
          'instead of throwing', () {
        final context = CodecContext.withDefaults();
        for (final text in ['infinity', '-infinity']) {
          final result = PostgresTextDecoder.convert(
            context,
            typeOid,
            Uint8List.fromList(utf8.encode(text)),
          );
          expect(result, isA<UndecodedBytes>());
        }
      });
    }
  });
}

/// Matches a list whose runtime type is exactly [T] (e.g. not a `CastList`).
Matcher _isExactly<T extends List>() => predicate<Object?>(
  (v) => v.runtimeType.toString() == T.toString(),
  'has runtime type $T',
);
