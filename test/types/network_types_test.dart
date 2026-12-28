import 'dart:convert';
import 'dart:typed_data';

import 'package:postgres/postgres.dart';
import 'package:postgres/src/types/text_codec.dart';
import 'package:postgres/src/types/type_registry.dart';
import 'package:test/test.dart';

import '../support/docker.dart';

void main() {
  group('Inet', () {
    test('parse and toString', () {
      for (final t in [
        '10.0.0.1',
        '10.0.0.1/8',
        '::1',
        '::',
        '2001:db8::1/64',
        '::ffff:1.2.3.4',
        '2001:db8::1:0:0:1',
        '::1.2.3.4',
      ]) {
        expect(Inet.parse(t).toString(), t, reason: t);
      }
      expect(Inet.parse('10.0.0.1/32').toString(), '10.0.0.1');
    });

    test('properties and equality', () {
      final a = Inet.parse('10.1.2.3/8');
      expect(a.isIPv4, isTrue);
      expect(a.prefixLength, 8);
      expect(a.address, [10, 1, 2, 3]);
      expect(a, Inet([10, 1, 2, 3], prefixLength: 8));
      expect(a.hashCode, Inet.parse('10.1.2.3/8').hashCode);
      expect(a, isNot(Inet.parse('10.1.2.3')));
      expect(Inet.parse('::1').isIPv6, isTrue);
    });

    test('invalid', () {
      expect(() => Inet.parse('10.0.0'), throwsFormatException);
      expect(() => Inet.parse('10.0.0.1/x'), throwsFormatException);
      expect(() => Inet.parse('10.0.0.1/33'), throwsFormatException);
      expect(() => Inet([10, 0, 0, 1], prefixLength: 33), throwsRangeError);
      expect(() => Inet([1, 2, 3]), throwsArgumentError);
    });
  });

  group('Cidr', () {
    test('parse and toString', () {
      expect(Cidr.parse('10.0.0.0/8').toString(), '10.0.0.0/8');
      expect(Cidr.parse('2001:db8::/32').toString(), '2001:db8::/32');
      expect(Cidr.parse('10.0.0.0/8'), Cidr([10, 0, 0, 0], 8));
    });

    test('invalid', () {
      expect(() => Cidr.parse('10.0.0.0'), throwsFormatException);
      expect(() => Cidr.parse('10.0.0.1/8'), throwsFormatException);
    });
  });

  group('MacAddress', () {
    test('parse and toString', () {
      final m = MacAddress.parse('08:00:2B:01:02:03');
      expect(m.toString(), '08:00:2b:01:02:03');
      expect(m.bytes, [8, 0, 0x2b, 1, 2, 3]);
      expect(MacAddress.parse('08-00-2b-01-02-03'), m);
      expect(MacAddress.parse('08:00:2b:01:02:03:04:05').bytes.length, 8);
    });

    test('invalid', () {
      expect(() => MacAddress.parse('08:00:2b'), throwsFormatException);
      expect(
        () => MacAddress.parse('zz:00:2b:01:02:03'),
        throwsFormatException,
      );
    });
  });

  group('text arrays', () {
    final context = CodecContext.withDefaults();
    Object? decode(int oid, String text) => PostgresTextDecoder.convert(
      context,
      oid,
      Uint8List.fromList(utf8.encode(text)),
    );

    test('decode', () {
      expect(decode(TypeOid.inetArray, '{}'), <Inet?>[]);
      expect(decode(TypeOid.inetArray, '{10.0.0.1/8,NULL,"::1"}'), [
        Inet.parse('10.0.0.1/8'),
        null,
        Inet.parse('::1'),
      ]);
      expect(decode(TypeOid.cidrArray, '{10.0.0.0/8}'), <Cidr?>[
        Cidr.parse('10.0.0.0/8'),
      ]);
      expect(decode(TypeOid.macaddrArray, '{08:00:2b:01:02:03}'), <MacAddress?>[
        MacAddress.parse('08:00:2b:01:02:03'),
      ]);
      expect(
        decode(TypeOid.macaddr8Array, '{08:00:2b:01:02:03:04:05}'),
        isA<List<MacAddress?>>(),
      );
    });

    test('multidimensional arrays stay undecoded', () {
      expect(
        decode(TypeOid.inetArray, '{{10.0.0.1},{10.0.0.2}}'),
        isA<UndecodedBytes>(),
      );
    });

    test('encode', () {
      const encoder = PostgresTextEncoder();
      expect(
        encoder.convert([Inet.parse('10.0.0.1/8'), null]),
        '{"10.0.0.1/8",NULL}',
      );
      expect(encoder.convert([Cidr.parse('10.0.0.0/8')]), '{"10.0.0.0/8"}');
      expect(
        encoder.convert([MacAddress.parse('08:00:2b:01:02:03')]),
        '{"08:00:2b:01:02:03"}',
      );
      expect(
        () =>
            encoder.convert([Inet.parse('10.0.0.1'), Cidr.parse('10.0.0.0/8')]),
        throwsA(anything),
      );
    });
  });

  withPostgresServer('network types', (server) {
    late Connection c;
    setUp(() async {
      c = await server.newConnection();
    });
    tearDown(() => c.close());

    Future<Object?> one(Connection conn, String sql) async =>
        (await conn.execute(sql)).first[0];

    test('decode', () async {
      expect(
        await one(c, "select '10.1.2.3/8'::inet"),
        Inet.parse('10.1.2.3/8'),
      );
      expect(await one(c, "select '::1'::inet"), Inet.parse('::1'));
      expect(
        await one(c, "select '10.0.0.0/8'::cidr"),
        Cidr.parse('10.0.0.0/8'),
      );
      expect(
        await one(c, "select '08:00:2b:01:02:03'::macaddr"),
        MacAddress.parse('08:00:2b:01:02:03'),
      );
      expect(
        await one(c, "select '08:00:2b:01:02:03:04:05'::macaddr8"),
        MacAddress.parse('08:00:2b:01:02:03:04:05'),
      );
    });

    test('toString matches the server text', () async {
      for (final e in [
        "'10.0.0.1'::inet",
        "'10.1.2.3/8'::inet",
        "'::'::inet",
        "'2001:db8::1/64'::inet",
        "'::ffff:1.2.3.4'::inet",
        "'2001:db8:0:0:1:0:0:1'::inet",
        "'::1.2.3.4'::inet",
        "'1:0:0:2:0:0:0:3'::inet",
        "'10.0.0.0/8'::cidr",
        "'1:0:0:2::/64'::cidr",
        "'08:00:2b:01:02:03'::macaddr",
        "'08:00:2b:01:02:03:04:05'::macaddr8",
      ]) {
        final text = e.contains('inet') ? 'abbrev($e)' : '$e::text';
        expect(
          (await one(c, 'select $e')).toString(),
          await one(c, 'select $text'),
          reason: e,
        );
      }
    });

    test('arrays decode with nulls', () async {
      expect(await one(c, "select array['10.0.0.1', null]::inet[]"), [
        Inet.parse('10.0.0.1'),
        null,
      ]);
      expect(await one(c, "select array['10.0.0.0/8']::cidr[]"), [
        Cidr.parse('10.0.0.0/8'),
      ]);
      expect(await one(c, "select array['08:00:2b:01:02:03']::macaddr[]"), [
        MacAddress.parse('08:00:2b:01:02:03'),
      ]);
      expect(
        await one(c, "select array['08:00:2b:01:02:03:04:05']::macaddr8[]"),
        [MacAddress.parse('08:00:2b:01:02:03:04:05')],
      );
    });

    test('parameters round trip', () async {
      final inet = Inet.parse('2001:db8::1/64');
      final cidr = Cidr.parse('10.0.0.0/8');
      final mac = MacAddress.parse('08:00:2b:01:02:03');
      final mac8 = MacAddress.parse('08:00:2b:01:02:03:04:05');
      final r = await c.execute(
        r'select $1, $2, $3, $4, $5, $6, $7, $8',
        parameters: [
          TypedValue(Type.inet, inet),
          TypedValue(Type.cidr, cidr),
          TypedValue(Type.macaddr, mac),
          TypedValue(Type.macaddr8, mac8),
          TypedValue(Type.inetArray, [inet, null]),
          TypedValue(Type.cidrArray, [cidr]),
          TypedValue(Type.macaddrArray, [mac]),
          TypedValue(Type.macaddr8Array, [mac8]),
        ],
      );
      expect(r.first.toList(), [
        inet,
        cidr,
        mac,
        mac8,
        [inet, null],
        [cidr],
        [mac],
        [mac8],
      ]);
    });

    test('wrong macaddr length is rejected', () async {
      await expectLater(
        c.execute(
          r'select $1',
          parameters: [
            TypedValue(Type.macaddr8, MacAddress.parse('08:00:2b:01:02:03')),
          ],
        ),
        throwsA(anything),
      );
    });

    test('untyped and named parameters', () async {
      final ip = Inet.parse('10.0.0.1/8');
      final r = await c.execute(r'select $1::inet', parameters: [ip]);
      expect(r.first[0], ip);
      final l = await c.execute(
        r'select $1::inet[]',
        parameters: [
          [ip, null],
        ],
      );
      expect(l.first[0], [ip, null]);
      final n = await c.execute(
        Sql.named('select @a:inet'),
        parameters: {'a': ip},
      );
      expect(n.first[0], ip);
    });

    test('simple query mode', () async {
      final sc = await server.newConnection(queryMode: QueryMode.simple);
      addTearDown(sc.close);
      final r = await sc.execute(
        "select '10.0.0.1/8'::inet, '10.0.0.0/8'::cidr, "
        "'08:00:2b:01:02:03'::macaddr, '08:00:2b:01:02:03:04:05'::macaddr8",
      );
      expect(r.first.toList(), [
        Inet.parse('10.0.0.1/8'),
        Cidr.parse('10.0.0.0/8'),
        MacAddress.parse('08:00:2b:01:02:03'),
        MacAddress.parse('08:00:2b:01:02:03:04:05'),
      ]);
      final a = await sc.execute(
        "select array['10.0.0.1/8', null]::inet[], "
        "array['10.0.0.0/8']::cidr[], array['08:00:2b:01:02:03']::macaddr[], "
        "array['08:00:2b:01:02:03:04:05']::macaddr8[]",
      );
      expect(a.first.toList(), [
        [Inet.parse('10.0.0.1/8'), null],
        [Cidr.parse('10.0.0.0/8')],
        [MacAddress.parse('08:00:2b:01:02:03')],
        [MacAddress.parse('08:00:2b:01:02:03:04:05')],
      ]);
    });
  });
}
