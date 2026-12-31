import 'dart:convert';

import 'package:postgres/postgres.dart';
import 'package:postgres/src/types/binary_codec.dart';
import 'package:postgres/src/types/type_registry.dart';
import 'package:test/test.dart';

void main() {
  group('integers that do not fit into the parameter type', () {
    const int2Min = -32768, int2Max = 32767;
    const int4Min = -2147483648, int4Max = 2147483647;

    final throwsOutOfRange = throwsA(
      isA<FormatException>().having(
        (e) => e.message,
        'message',
        contains('Out of range'),
      ),
    );

    void expectAccepted(int typeOid, Object value) {
      final bytes = PostgresBinaryEncoder(typeOid).convert(value, utf8);
      final decoded = PostgresBinaryDecoder.convert(
        CodecContext.withDefaults(),
        typeOid,
        bytes,
      );
      expect(decoded, value);
    }

    void expectRejected(int typeOid, Object value) {
      expect(
        () => PostgresBinaryEncoder(typeOid).convert(value, utf8),
        throwsOutOfRange,
      );
    }

    test('smallint', () {
      expectAccepted(TypeOid.smallInteger, int2Min);
      expectAccepted(TypeOid.smallInteger, int2Max);
      expectRejected(TypeOid.smallInteger, int2Min - 1);
      expectRejected(TypeOid.smallInteger, int2Max + 1);
    });

    test('integer', () {
      expectAccepted(TypeOid.integer, int4Min);
      expectAccepted(TypeOid.integer, int4Max);
      expectRejected(TypeOid.integer, int4Min - 1);
      expectRejected(TypeOid.integer, int4Max + 1);
    });

    test('smallint[]', () {
      expectAccepted(TypeOid.smallIntegerArray, [int2Min, null, int2Max]);
      expectRejected(TypeOid.smallIntegerArray, [1, int2Min - 1]);
      expectRejected(TypeOid.smallIntegerArray, [1, int2Max + 1]);
    });

    test('integer[]', () {
      expectAccepted(TypeOid.integerArray, [int4Min, null, int4Max]);
      expectRejected(TypeOid.integerArray, [1, int4Min - 1]);
      expectRejected(TypeOid.integerArray, [
        [1, 2],
        [3, int4Max + 1],
      ]);
    });

    test('int4range', () {
      final bounds = Bounds(Bound.inclusive, Bound.exclusive);
      expectAccepted(TypeOid.integerRange, IntRange(int4Min, int4Max, bounds));
      expectRejected(TypeOid.integerRange, IntRange(0, int4Max + 1, bounds));
    });
  });
}
