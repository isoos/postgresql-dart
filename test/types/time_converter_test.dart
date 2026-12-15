import 'dart:convert';

import 'package:postgres/postgres.dart';
import 'package:postgres/src/types/binary_codec.dart';
import 'package:postgres/src/types/time_converters.dart';
import 'package:postgres/src/types/type_registry.dart';
import 'package:test/expect.dart';
import 'package:test/scaffolding.dart';

void main() {
  group('test time conversion from pg to dart and vice versa', () {
    test('pgTimeToDateTime produces correct DateTime', () {
      final timeFromPg = dateTimeFromMicrosecondsSinceY2k(0);

      expect(timeFromPg.year, 2000);
      expect(timeFromPg.month, 1);
      expect(timeFromPg.day, 1);
    });

    test('dateTimeToPgTime produces correct microseconds since 2000-01-01', () {
      // final timeFromPg = pgTimeToDateTime(0);
      final dateTime = DateTime.utc(2000, 1, 1);
      final pgTime = dateTimeToMicrosecondsSinceY2k(dateTime);
      expect(pgTime, 0);
    });
  });

  group('dateTimeToDaysSinceY2k', () {
    test('keeps the calendar day of a time of day after 2000', () {
      expect(dateTimeToDaysSinceY2k(DateTime.utc(2000, 1, 1)), 0);
      expect(dateTimeToDaysSinceY2k(DateTime.utc(2000, 1, 1, 12)), 0);
      expect(dateTimeToDaysSinceY2k(DateTime.utc(2000, 1, 1, 23, 59)), 0);
      expect(dateTimeToDaysSinceY2k(DateTime.utc(2024, 3, 15, 18, 30)), 8840);
    });

    test('keeps the calendar day of a time of day before 2000', () {
      expect(dateTimeToDaysSinceY2k(DateTime.utc(1999, 12, 31)), -1);
      expect(dateTimeToDaysSinceY2k(DateTime.utc(1999, 12, 31, 12)), -1);
      expect(dateTimeToDaysSinceY2k(DateTime.utc(1999, 12, 31, 23, 59)), -1);
      expect(
        dateTimeToDaysSinceY2k(DateTime.utc(1900, 1, 1, 0, 0, 0, 0, 1)),
        -36524,
      );
    });

    test('round-trips dates with a time of day on both sides of 2000', () {
      for (final dateTime in [
        DateTime.utc(1985, 6, 1, 10, 30),
        DateTime.utc(1999, 12, 31, 12),
        DateTime.utc(2000, 1, 1, 12),
        DateTime.utc(2024, 3, 15, 18, 30),
      ]) {
        final days = dateTimeToDaysSinceY2k(dateTime);
        expect(
          dateTimeFromDaysSinceY2k(days),
          DateTime.utc(dateTime.year, dateTime.month, dateTime.day),
          reason: '$dateTime',
        );
      }
    });
  });

  group('binary date encoding with a time of day before 2000', () {
    final context = CodecContext.withDefaults();

    test('date', () {
      final bytes = PostgresBinaryEncoder(
        TypeOid.date,
      ).convert(DateTime.utc(1985, 6, 1, 10, 30), utf8);
      expect(
        PostgresBinaryDecoder.convert(context, TypeOid.date, bytes),
        DateTime.utc(1985, 6, 1),
      );
    });

    test('date[]', () {
      final bytes = PostgresBinaryEncoder(TypeOid.dateArray).convert([
        DateTime.utc(1985, 6, 1, 10, 30),
        DateTime.utc(2024, 3, 15, 18, 30),
      ], utf8);
      expect(PostgresBinaryDecoder.convert(context, TypeOid.dateArray, bytes), [
        DateTime.utc(1985, 6, 1),
        DateTime.utc(2024, 3, 15),
      ]);
    });
  });
}
