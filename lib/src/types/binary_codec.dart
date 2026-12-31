import 'dart:convert' as convert;
import 'dart:convert' hide Codec;
import 'dart:typed_data';

import 'package:buffer/buffer.dart';

import '../protocol/buffer.dart';
import 'codec.dart';
import 'geo_types.dart';
import 'network_types.dart';
import 'range_types.dart';
import 'time_converters.dart';
import 'type_registry.dart';
import 'types.dart';

final _bool0 = Uint8List(1)..[0] = 0;
final _bool1 = Uint8List(1)..[0] = 1;
final _dashUnit = '-'.codeUnits.first;
final _hex = <String>[
  '0',
  '1',
  '2',
  '3',
  '4',
  '5',
  '6',
  '7',
  '8',
  '9',
  'a',
  'b',
  'c',
  'd',
  'e',
  'f',
];
final _numericRegExp = RegExp(r'^(\d*)(\.\d*)?$');
final _numericExponentRegExp = RegExp(r'^(\d*)(?:\.(\d*))?[eE]([+-]?\d+)$');
const _maxNumericIntDigits = 131072;
const _maxNumericScale = 16383;
final _leadingZerosRegExp = RegExp('^0+');
final _trailingZerosRegExp = RegExp(r'0+$');

// The Dart SDK provides an optimized implementation for JSON from and to UTF-8
// that doesn't allocate intermediate strings.
final _jsonUtf8Codec = json.fuse(utf8);

convert.Codec<Object?, List<int>> _jsonFusedEncoding(Encoding encoding) {
  if (encoding == utf8) {
    return _jsonUtf8Codec;
  } else {
    return json.fuse(encoding);
  }
}

class PostgresBinaryEncoder {
  final int _typeOid;

  const PostgresBinaryEncoder(this._typeOid);

  Uint8List convert(Object? input, Encoding encoding) {
    switch (_typeOid) {
      case TypeOid.voidType:
        throw ArgumentError('Cannot encode `$input` into oid($_typeOid).');
      case TypeOid.boolean:
        {
          if (input is bool) {
            return input ? _bool1 : _bool0;
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: bool Got: ${input.runtimeType}',
          );
        }
      case TypeOid.bigInteger:
        {
          if (input is int) {
            final bd = ByteData(8);
            bd.setInt64(0, input);
            return bd.buffer.asUint8List();
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: int Got: ${input.runtimeType}',
          );
        }
      case TypeOid.integer:
        {
          if (input is int) {
            final bd = ByteData(4);
            bd.setInt32(0, _checkIntRange(input, 32));
            return bd.buffer.asUint8List();
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: int Got: ${input.runtimeType}',
          );
        }
      case TypeOid.smallInteger:
        {
          if (input is int) {
            final bd = ByteData(2);
            bd.setInt16(0, _checkIntRange(input, 16));
            return bd.buffer.asUint8List();
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: int Got: ${input.runtimeType}',
          );
        }
      case TypeOid.character:
      case TypeOid.name:
      case TypeOid.text:
      case TypeOid.varChar:
        {
          if (input is String) {
            return castBytes(encoding.encode(input));
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: String Got: ${input.runtimeType}',
          );
        }
      case TypeOid.real:
        {
          if (input is double) {
            final bd = ByteData(4);
            bd.setFloat32(0, input);
            return bd.buffer.asUint8List();
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: double Got: ${input.runtimeType}',
          );
        }
      case TypeOid.double:
        {
          if (input is double) {
            final bd = ByteData(8);
            bd.setFloat64(0, input);
            return bd.buffer.asUint8List();
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: double Got: ${input.runtimeType}',
          );
        }
      case TypeOid.date:
        {
          if (input is DateTime) {
            final bd = ByteData(4);
            bd.setInt32(0, dateTimeToDaysSinceY2k(input));
            return bd.buffer.asUint8List();
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: DateTime Got: ${input.runtimeType}',
          );
        }

      case TypeOid.time:
        {
          if (input is Time) {
            final bd = ByteData(8);
            bd.setInt64(0, input.microseconds);
            return bd.buffer.asUint8List();
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: Time Got: ${input.runtimeType}',
          );
        }

      case TypeOid.timestampWithoutTimezone:
        {
          if (input is DateTime) {
            final bd = ByteData(8);
            bd.setInt64(0, dateTimeToMicrosecondsSinceY2k(input));
            return bd.buffer.asUint8List();
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: DateTime Got: ${input.runtimeType}',
          );
        }

      case TypeOid.timestampWithTimezone:
        {
          if (input is DateTime) {
            final bd = ByteData(8);
            bd.setInt64(0, dateTimeToMicrosecondsSinceY2k(input));
            return bd.buffer.asUint8List();
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: DateTime Got: ${input.runtimeType}',
          );
        }

      case TypeOid.interval:
        {
          if (input is Interval) {
            final bd = ByteData(16);
            bd.setInt64(0, input.microseconds);
            bd.setInt32(8, input.days);
            bd.setInt32(12, input.months);
            return bd.buffer.asUint8List();
          }
          if (input is Duration) {
            final bd = ByteData(16);
            bd.setInt64(0, input.inMicroseconds);
            // ignoring the second 8 bytes
            return bd.buffer.asUint8List();
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: Interval Got: ${input.runtimeType}',
          );
        }

      case TypeOid.numeric:
        {
          Object? source = input;

          if (source is double || source is int) {
            source = input.toString();
          }
          if (source is String) {
            return _encodeNumeric(source, encoding);
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: String|double|int Got: ${input.runtimeType}',
          );
        }

      case TypeOid.jsonb:
        {
          final jsonBytes = _jsonFusedEncoding(encoding).encode(input);
          final writer = PgByteDataWriter(
            bufferLength: jsonBytes.length + 1,
            encoding: encoding,
          );
          writer.writeUint8(1);
          writer.write(jsonBytes);
          return writer.toBytes();
        }

      case TypeOid.json:
        return castBytes(_jsonFusedEncoding(encoding).encode(input));

      case TypeOid.byteArray:
        {
          if (input is List<int>) {
            return castBytes(input);
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: List<int> Got: ${input.runtimeType}',
          );
        }

      case TypeOid.byteArrayArray:
        {
          if (input is List) {
            // Elements are bytea payloads, not nested sub-arrays.
            return _writeListBytes<List<int>>(
              input,
              TypeOid.byteArray,
              (item) => item.length,
              (writer, item) => writer.write(item),
              encoding,
              allowNested: false,
            );
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: List<List<int>?> Got: ${input.runtimeType}',
          );
        }

      case TypeOid.uuid:
        {
          if (input is! String) {
            throw FormatException(
              'Invalid type for parameter value. Expected: String Got: ${input.runtimeType}',
            );
          }
          return _encodeUuid(input);
        }

      case TypeOid.uuidArray:
        {
          if (input is List) {
            return _writeListBytes<String>(
              input,
              TypeOid.uuid,
              (_) => 16,
              (writer, item) => writer.write(_encodeUuid(item)),
              encoding,
            );
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: List<String?> Got: ${input.runtimeType}',
          );
        }

      case TypeOid.inet:
        return encodeInetBinary(_expect<Inet>(input));
      case TypeOid.cidr:
        return encodeCidrBinary(_expect<Cidr>(input));
      case TypeOid.macaddr:
        return _encodeMac(input, 6);
      case TypeOid.macaddr8:
        return _encodeMac(input, 8);
      case TypeOid.inetArray:
        return _writeNetworkArray<Inet>(
          input,
          TypeOid.inet,
          encodeInetBinary,
          encoding,
        );
      case TypeOid.cidrArray:
        return _writeNetworkArray<Cidr>(
          input,
          TypeOid.cidr,
          encodeCidrBinary,
          encoding,
        );
      case TypeOid.macaddrArray:
        return _writeNetworkArray<MacAddress>(
          input,
          TypeOid.macaddr,
          (v) => _encodeMac(v, 6),
          encoding,
        );
      case TypeOid.macaddr8Array:
        return _writeNetworkArray<MacAddress>(
          input,
          TypeOid.macaddr8,
          (v) => _encodeMac(v, 8),
          encoding,
        );

      case TypeOid.point:
        {
          if (input is Point) {
            final bd = ByteData(16);
            bd.setFloat64(0, input.latitude);
            bd.setFloat64(8, input.longitude);
            return bd.buffer.asUint8List();
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: Point Got: ${input.runtimeType}',
          );
        }

      case TypeOid.line:
        if (input is Line) {
          final bd = ByteData(24);
          bd.setFloat64(0, input.a);
          bd.setFloat64(8, input.b);
          bd.setFloat64(16, input.c);
          return bd.buffer.asUint8List();
        }
        throw FormatException(
          'Invalid type for parameter value. Expected: Line Got: ${input.runtimeType}',
        );

      case TypeOid.lineSegment:
        if (input is LineSegment) {
          final bd = ByteData(32);
          bd.setFloat64(0, input.p1.latitude);
          bd.setFloat64(8, input.p1.longitude);
          bd.setFloat64(16, input.p2.latitude);
          bd.setFloat64(24, input.p2.longitude);
          return bd.buffer.asUint8List();
        }
        throw FormatException(
          'Invalid type for parameter value. Expected: LineSegment Got: ${input.runtimeType}',
        );

      case TypeOid.box:
        if (input is Box) {
          final bd = ByteData(32);
          bd.setFloat64(0, input.p1.latitude);
          bd.setFloat64(8, input.p1.longitude);
          bd.setFloat64(16, input.p2.latitude);
          bd.setFloat64(24, input.p2.longitude);
          return bd.buffer.asUint8List();
        }
        throw FormatException(
          'Invalid type for parameter value. Expected: Box Got: ${input.runtimeType}',
        );

      case TypeOid.path:
        if (input is Path) {
          final bd = ByteData(5 + 16 * input.points.length);
          bd.setInt8(0, input.open ? 0 : 1);
          bd.setInt32(1, input.points.length);
          for (int i = 0; i < input.points.length; i++) {
            bd.setFloat64(i * 16 + 5, input.points[i].latitude);
            bd.setFloat64(i * 16 + 13, input.points[i].longitude);
          }
          return bd.buffer.asUint8List();
        }
        throw FormatException(
          'Invalid type for parameter value. Expected: Path Got: ${input.runtimeType}',
        );

      case TypeOid.polygon:
        if (input is Polygon) {
          final bd = ByteData(4 + 16 * input.points.length);
          bd.setInt32(0, input.points.length);
          for (int i = 0; i < input.points.length; i++) {
            bd.setFloat64(i * 16 + 4, input.points[i].latitude);
            bd.setFloat64(i * 16 + 12, input.points[i].longitude);
          }
          return bd.buffer.asUint8List();
        }
        throw FormatException(
          'Invalid type for parameter value. Expected: Polygon Got: ${input.runtimeType}',
        );

      case TypeOid.circle:
        if (input is Circle) {
          final bd = ByteData(24);
          bd.setFloat64(0, input.center.latitude);
          bd.setFloat64(8, input.center.longitude);
          bd.setFloat64(16, input.radius);
          return bd.buffer.asUint8List();
        }
        throw FormatException(
          'Invalid type for parameter value. Expected: Circle Got: ${input.runtimeType}',
        );

      case TypeOid.regtype:
        final oid = input is Type ? input.oid : (input is int ? input : null);
        if (oid == null) {
          throw FormatException(
            'Invalid type for parameter value, expected a data type an int or Type, got $input',
          );
        }

        final outBuffer = Uint8List(4);
        outBuffer.buffer.asByteData().setInt32(0, oid);
        return outBuffer;
      case TypeOid.booleanArray:
        {
          if (input is List) {
            return _writeListBytes<bool>(
              input,
              TypeOid.boolean,
              (_) => 1,
              (writer, item) => writer.writeUint8(item ? 1 : 0),
              encoding,
            );
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: List<bool?> Got: ${input.runtimeType}',
          );
        }

      case TypeOid.smallIntegerArray:
        {
          if (input is List) {
            return _writeListBytes<int>(
              input,
              TypeOid.smallInteger,
              (_) => 2,
              (writer, item) => writer.writeInt16(_checkIntRange(item, 16)),
              encoding,
            );
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: List<int?> Got: ${input.runtimeType}',
          );
        }

      case TypeOid.integerArray:
        {
          if (input is List) {
            return _writeListBytes<int>(
              input,
              TypeOid.integer,
              (_) => 4,
              (writer, item) => writer.writeInt32(_checkIntRange(item, 32)),
              encoding,
            );
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: List<int?> Got: ${input.runtimeType}',
          );
        }

      case TypeOid.bigIntegerArray:
        {
          if (input is List) {
            return _writeListBytes<int>(
              input,
              TypeOid.bigInteger,
              (_) => 8,
              (writer, item) => writer.writeInt64(item),
              encoding,
            );
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: List<int?> Got: ${input.runtimeType}',
          );
        }

      case TypeOid.dateArray:
        {
          if (input is List) {
            return _writeListBytes<DateTime>(
              input,
              TypeOid.date,
              (_) => 4,
              (writer, item) => writer.writeInt32(dateTimeToDaysSinceY2k(item)),
              encoding,
            );
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: List<DateTime?> Got: ${input.runtimeType}',
          );
        }

      case TypeOid.timeArray:
        {
          if (input is List) {
            return _writeListBytes<Time>(
              input,
              TypeOid.time,
              (_) => 8,
              (writer, item) => writer.writeInt64(item.microseconds),
              encoding,
            );
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: List<Time?> Got: ${input.runtimeType}',
          );
        }

      case TypeOid.timestampArray:
        {
          if (input is List) {
            return _writeListBytes<DateTime>(
              input,
              TypeOid.timestamp,
              (_) => 8,
              (writer, item) =>
                  writer.writeInt64(dateTimeToMicrosecondsSinceY2k(item)),
              encoding,
            );
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: List<DateTime?> Got: ${input.runtimeType}',
          );
        }

      case TypeOid.timestampTzArray:
        {
          if (input is List) {
            return _writeListBytes<DateTime>(
              input,
              TypeOid.timestampTz,
              (_) => 8,
              (writer, item) =>
                  writer.writeInt64(dateTimeToMicrosecondsSinceY2k(item)),
              encoding,
            );
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: List<DateTime?> Got: ${input.runtimeType}',
          );
        }

      case TypeOid.varCharArray:
        {
          if (input is List) {
            // Unnest before converting Strings to bytes.
            final unnested = _unnestArray(input);
            final bytesArray = _castOrThrowList<String>(
              unnested.flat,
            ).map((v) => v == null ? null : encoding.encode(v)).toList();
            return _writeFlatListBytes<List<int>>(
              unnested.dimSizes,
              bytesArray,
              TypeOid.varChar,
              (item) => item.length,
              (writer, item) => writer.write(item),
              encoding,
            );
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: List<String?> Got: ${input.runtimeType}',
          );
        }

      case TypeOid.textArray:
        {
          if (input is List) {
            // Unnest before converting Strings to bytes.
            final unnested = _unnestArray(input);
            final bytesArray = _castOrThrowList<String>(
              unnested.flat,
            ).map((v) => v == null ? null : encoding.encode(v)).toList();
            return _writeFlatListBytes<List<int>>(
              unnested.dimSizes,
              bytesArray,
              TypeOid.text,
              (item) => item.length,
              (writer, item) => writer.write(item),
              encoding,
            );
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: List<String?> Got: ${input.runtimeType}',
          );
        }

      case TypeOid.doubleArray:
        {
          if (input is List) {
            return _writeListBytes<double>(
              input,
              TypeOid.double,
              (_) => 8,
              (writer, item) => writer.writeFloat64(item),
              encoding,
            );
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: List<double?> Got: ${input.runtimeType}',
          );
        }

      case TypeOid.numericArray:
        {
          if (input is List) {
            final (:dimSizes, :flat) = _unnestArray(input);
            const encoder = PostgresBinaryEncoder(TypeOid.numeric);
            final elements = flat.map((element) {
              return element == null
                  ? null
                  : encoder.convert(element, encoding);
            }).toList();
            return _writeFlatListBytes<Uint8List>(
              dimSizes,
              elements,
              TypeOid.numeric,
              (item) => item.length,
              (writer, item) => writer.write(item),
              encoding,
            );
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: List Got: ${input.runtimeType}',
          );
        }

      case TypeOid.jsonbArray:
        {
          if (input is List) {
            final encoder = _jsonFusedEncoding(encoding);
            final objectsArray = input.map((item) {
              if (item is TypedValue && item.isSqlNull) return null;
              return encoder.encode(item);
            }).toList();
            // A JSON value may itself be a List; don't treat it as a sub-array.
            return _writeListBytes<List<int>>(
              objectsArray,
              TypeOid.jsonb,
              (item) => item.length + 1,
              (writer, item) {
                writer.writeUint8(1);
                writer.write(item);
              },
              encoding,
              allowNested: false,
            );
          }
          throw FormatException(
            'Invalid type for parameter value. Expected: List Got: ${input.runtimeType}',
          );
        }

      case TypeOid.integerRange:
        if (input is IntRange) {
          return _encodeRange(input, encoding, TypeOid.integer);
        }
        throw FormatException(
          'Invalid type for parameter value. Expected: IntRange Got: ${input.runtimeType}',
        );

      case TypeOid.bigIntegerRange:
        if (input is IntRange) {
          return _encodeRange(input, encoding, TypeOid.bigInteger);
        }
        throw FormatException(
          'Invalid type for parameter value. Expected: IntRange Got: ${input.runtimeType}',
        );

      case TypeOid.dateRange:
        if (input is DateRange) {
          return _encodeRange(input, encoding, TypeOid.date);
        }
        throw FormatException(
          'Invalid type for parameter value. Expected: DateRange Got: ${input.runtimeType}',
        );

      case TypeOid.timestampRange:
        if (input is DateTimeRange) {
          return _encodeRange(
            input,
            encoding,
            TypeOid.timestampWithoutTimezone,
          );
        }
        throw FormatException(
          'Invalid type for parameter value. Expected: DateTimeRange Got: ${input.runtimeType}',
        );

      case TypeOid.timestampTzRange:
        if (input is DateTimeRange) {
          return _encodeRange(input, encoding, TypeOid.timestampWithTimezone);
        }
        throw FormatException(
          'Invalid type for parameter value. Expected: DateTimeRange Got: ${input.runtimeType}',
        );
    }
    // Pass-through of Uint8List instances allows client with custom types to
    // encode their types for efficient binary transport.
    if (input is Uint8List) {
      return input;
    }
    throw ArgumentError('Cannot encode `$input` into oid($_typeOid).');
  }

  /// Returns [value] if it fits into a signed integer of [bits] bits.
  ///
  /// Throws a [FormatException] otherwise: writing it would keep only the low
  /// bits, storing a different number.
  static int _checkIntRange(int value, int bits) {
    if (value != value.toSigned(bits)) {
      throw FormatException(
        'Invalid value for parameter. Out of range for int${bits ~/ 8}: $value',
      );
    }
    return value;
  }

  List<V?> _castOrThrowList<V>(List input) {
    if (input is List<V?>) {
      return input;
    }
    if (input.any((e) => e is! V?)) {
      throw FormatException(
        'Invalid type for parameter value. Expected: List<${V.runtimeType}?> Got: ${input.runtimeType}',
      );
    }
    return input.cast<V?>();
  }

  /// Flattens a (possibly nested) array `List`, returning each dimension's
  /// size (outermost first) and the row-major leaf elements.
  ///
  /// Throws [FormatException] if the array isn't rectangular. [maxDepth]
  /// caps how far to descend, for element types that are themselves `List`s
  /// (e.g. `bytea[]`, `jsonb[]`).
  ({List<int> dimSizes, List<Object?> flat}) _unnestArray(
    List value, {
    int? maxDepth,
  }) {
    final dimSizes = <int>[value.length];
    if (maxDepth == null || maxDepth > 1) {
      var probe = value.isEmpty ? null : value.first;
      while (probe is List &&
          (maxDepth == null || dimSizes.length < maxDepth)) {
        dimSizes.add(probe.length);
        probe = probe.isEmpty ? null : probe.first;
      }
    }

    final flat = <Object?>[];
    void walk(List list, int level) {
      if (list.length != dimSizes[level]) {
        throw FormatException(
          'Irregular (non-rectangular) array: expected ${dimSizes[level]} '
          'element(s) at dimension $level, got ${list.length}.',
        );
      }
      if (level == dimSizes.length - 1) {
        flat.addAll(list);
        return;
      }
      for (final item in list) {
        if (item is! List) {
          throw FormatException(
            'Irregular array: expected a nested list at dimension '
            '${level + 1}.',
          );
        }
        walk(item, level + 1);
      }
    }

    walk(value, 0);
    return (dimSizes: dimSizes, flat: flat);
  }

  /// Writes a Postgres binary array frame from flattened, pre-typed elements
  /// and their dimension sizes.
  Uint8List _writeFlatListBytes<V>(
    List<int> dimSizes,
    List<V?> flat,
    int type,
    int Function(V item) lengthEncoder,
    void Function(PgByteDataWriter writer, V item) valueEncoder,
    Encoding encoding,
  ) {
    final writer = PgByteDataWriter(encoding: encoding);

    writer.writeInt32(dimSizes.length); // ndim
    writer.writeInt32(0); // flags (has-null bit not tracked by this encoder)
    writer.writeInt32(type); // element type
    for (final size in dimSizes) {
      writer.writeInt32(size);
      writer.writeInt32(1); // lower bound
    }

    for (final i in flat) {
      if (i == null) {
        writer.writeInt32(-1);
        continue;
      }
      final len = lengthEncoder(i);
      writer.writeInt32(len);
      valueEncoder(writer, i);
    }

    return writer.toBytes();
  }

  /// Encodes [value] - a flat or nested `List` - as a Postgres binary array.
  /// Set [allowNested] to `false` when `V` is itself a `List` (`bytea[]`,
  /// `jsonb[]`) to treat [value] as always one flat dimension.
  Uint8List _writeListBytes<V>(
    List value,
    int type,
    int Function(V item) lengthEncoder,
    void Function(PgByteDataWriter writer, V item) valueEncoder,
    Encoding encoding, {
    bool allowNested = true,
  }) {
    final unnested = _unnestArray(value, maxDepth: allowNested ? null : 1);
    return _writeFlatListBytes<V>(
      unnested.dimSizes,
      _castOrThrowList<V>(unnested.flat),
      type,
      lengthEncoder,
      valueEncoder,
      encoding,
    );
  }

  static T _expect<T>(Object? input) {
    if (input is T) return input;
    throw FormatException(
      'Invalid type for parameter value. Expected: $T Got: ${input.runtimeType}',
    );
  }

  static Uint8List _encodeMac(Object? input, int length) {
    final bytes = _expect<MacAddress>(input).bytes;
    if (bytes.length != length) {
      throw FormatException('Expected a MAC address of $length bytes.');
    }
    return bytes;
  }

  Uint8List _writeNetworkArray<V>(
    Object? input,
    int elementOid,
    Uint8List Function(V item) encodeItem,
    Encoding encoding,
  ) {
    if (input is! List) {
      throw FormatException(
        'Invalid type for parameter value. Expected: List<$V?> Got: ${input.runtimeType}',
      );
    }
    final encoded = Map<V, Uint8List>.identity();
    Uint8List encode(V item) => encoded[item] ??= encodeItem(item);
    return _writeListBytes<V>(
      input,
      elementOid,
      (item) => encode(item).length,
      (writer, item) => writer.write(encode(item)),
      encoding,
    );
  }

  /// Encode String / double / int to numeric / decimal  without loosing precision.
  /// Compare implementation: https://github.com/frohoff/jdk8u-dev-jdk/blob/da0da73ab82ed714dc5be94acd2f0d00fbdfe2e9/src/share/classes/java/math/BigDecimal.java#L409
  Uint8List _encodeNumeric(String value, Encoding encoding) {
    value = value.trim();
    var signByte = 0x0000;
    final lowerValue = value.toLowerCase();
    if (lowerValue == 'nan') {
      signByte = 0xc000;
      value = '';
    } else if (lowerValue == 'infinity') {
      signByte = 0xd000;
      value = '';
    } else if (lowerValue == '-infinity') {
      signByte = 0xf000;
      value = '';
    } else if (value.startsWith('-')) {
      value = value.substring(1);
      signByte = 0x4000;
    } else if (value.startsWith('+')) {
      value = value.substring(1);
    }
    value = _expandNumericExponent(value);
    if (!_numericRegExp.hasMatch(value)) {
      throw FormatException(
        'Invalid format for parameter value. Expected: String which matches "/^(\\d*)(\\.\\d*)?\$/" Got: $value',
      );
    }
    final parts = value.split('.');

    var intPart = parts[0].replaceAll(_leadingZerosRegExp, '');
    var intWeight = intPart.isEmpty ? -1 : (intPart.length - 1) ~/ 4;
    intPart = intPart.padLeft((intWeight + 1) * 4, '0');

    var fractPart = parts.length > 1 ? parts[1] : '';
    final dScale = fractPart.length;
    fractPart = fractPart.replaceAll(_trailingZerosRegExp, '');
    var fractWeight = fractPart.isEmpty ? -1 : (fractPart.length - 1) ~/ 4;
    fractPart = fractPart.padRight((fractWeight + 1) * 4, '0');

    var weight = intWeight;
    if (intWeight < 0) {
      // If int part has no weight, handle leading zeros in fractional part.
      if (fractPart.isEmpty) {
        // Weight of value 0 or '' is 0;
        weight = 0;
      } else {
        final leadingZeros = _leadingZerosRegExp
            .firstMatch(fractPart)
            ?.group(0);
        if (leadingZeros != null) {
          final leadingZerosWeight =
              leadingZeros.length ~/ 4; // Get count of leading zeros '0000'
          fractPart = fractPart.substring(
            leadingZerosWeight * 4,
          ); // Remove leading zeros '0000'
          fractWeight -= leadingZerosWeight;
          weight = -(leadingZerosWeight + 1); // Ignore leading zeros in weight
        }
      }
    } else if (fractWeight < 0) {
      // If int fract has no weight, handle trailing zeros in int part.
      final trailingZeros = _trailingZerosRegExp.firstMatch(intPart)?.group(0);
      if (trailingZeros != null) {
        final trailingZerosWeight =
            trailingZeros.length ~/ 4; // Get count of trailing zeros '0000'
        intPart = intPart.substring(
          0,
          intPart.length - trailingZerosWeight * 4,
        ); // Remove leading zeros '0000'
        intWeight -= trailingZerosWeight;
      }
    }

    final nDigits = intWeight + fractWeight + 2;

    final writer = PgByteDataWriter(encoding: encoding);
    writer.writeInt16(nDigits);
    writer.writeInt16(weight);
    writer.writeUint16(signByte);
    writer.writeInt16(dScale);
    for (var i = 0; i <= intWeight * 4; i += 4) {
      writer.writeInt16(int.parse(intPart.substring(i, i + 4)));
    }
    for (var i = 0; i <= fractWeight * 4; i += 4) {
      writer.writeInt16(int.parse(fractPart.substring(i, i + 4)));
    }
    return writer.toBytes();
  }

  /// Writes a number in exponent notation, such as `1.5e-7` (how
  /// `double.toString()` prints very small and very large numbers), as plain
  /// digits, such as `0.00000015`. Like Postgres, it keeps the digits written
  /// after the decimal point, moved by the exponent: `1.500e1` is `15.00`.
  String _expandNumericExponent(String value) {
    final match = _numericExponentRegExp.firstMatch(value);
    if (match == null) {
      return value;
    }
    final intDigits = match.group(1)!;
    final fractDigits = match.group(2) ?? '';
    final digits = '$intDigits$fractDigits';
    final exponent = int.tryParse(match.group(3)!);
    if (digits.isEmpty || exponent == null || exponent.abs() > 131072) {
      // Not a number, or out of the range of numeric: leave it to the
      // format check.
      return value;
    }
    final pointIndex = intDigits.length + exponent;
    final String expanded;
    if (pointIndex <= 0) {
      expanded = '0.${'0' * -pointIndex}$digits';
    } else if (pointIndex >= digits.length) {
      expanded = digits.padRight(pointIndex, '0');
    } else {
      expanded =
          '${digits.substring(0, pointIndex)}.${digits.substring(pointIndex)}';
    }
    // The limits of the numeric type: past them Postgres reports an overflow,
    // while the int16 weight and scale of the binary format would wrap.
    final pointPosition = expanded.indexOf('.');
    final intLength =
        (pointPosition < 0 ? expanded : expanded.substring(0, pointPosition))
            .replaceAll(_leadingZerosRegExp, '')
            .length;
    final scale = pointPosition < 0 ? 0 : expanded.length - pointPosition - 1;
    if (intLength > _maxNumericIntDigits || scale > _maxNumericScale) {
      return value;
    }
    return expanded;
  }

  Uint8List _encodeRange<T>(
    Range<T> range,
    Encoding encoding,
    int elementTypeOid,
  ) {
    final buffer = BytesBuffer();
    buffer.add([range.flag]);
    switch ((range.lower == null, range.upper == null)) {
      case (false, false):
        if (range.flag == 1) break;
        _encodeRangeValue(range.lower, encoding, elementTypeOid, buffer);
        _encodeRangeValue(range.upper, encoding, elementTypeOid, buffer);
        break;
      case (false, true) || (true, false):
        final value = range.lower ?? range.upper!;
        _encodeRangeValue(value, encoding, elementTypeOid, buffer);
        break;
      case (true, true):
        break;
    }
    return buffer.toBytes();
  }

  // Adds 4 length bytes followed by the value bytes
  void _encodeRangeValue<T>(
    T value,
    Encoding encoding,
    int elementTypeOid,
    BytesBuffer buffer,
  ) {
    final encoder = PostgresBinaryEncoder(elementTypeOid);
    final valueBytes = encoder.convert(value as Object, encoding);
    final lengthBytes = ByteData(4)..setInt32(0, valueBytes.length);
    buffer.add(lengthBytes.buffer.asUint8List());
    buffer.add(valueBytes);
  }

  Uint8List _encodeUuid(String value) {
    final hexBytes = value
        .toLowerCase()
        .codeUnits
        .where((c) => c != _dashUnit)
        .toList();
    if (hexBytes.length != 32) {
      throw FormatException(
        "Invalid UUID string. There must be exactly 32 hexadecimal (0-9 and a-f) characters and any number of '-' characters.",
      );
    }

    int byteConvert(int charCode) {
      if (charCode >= 48 && charCode <= 57) {
        return charCode - 48;
      } else if (charCode >= 97 && charCode <= 102) {
        return charCode - 87;
      }

      throw FormatException(
        'Invalid UUID string. Contains non-hexadecimal character (0-9 and a-f).',
      );
    }

    final outBuffer = Uint8List(16);
    for (var i = 0, j = 0; i < hexBytes.length; i += 2, j++) {
      final upperByte = byteConvert(hexBytes[i]);
      final lowerByte = byteConvert(hexBytes[i + 1]);

      outBuffer[j] = (upperByte << 4) + lowerByte;
    }
    return outBuffer;
  }
}

/// Thrown while decoding an array or range element that is `infinity` or
/// `-infinity`, which has no `DateTime` equivalent.
class _InfiniteDateTimeElement implements Exception {
  const _InfiniteDateTimeElement();
}

class PostgresBinaryDecoder {
  static Object? convert(CodecContext context, int typeOid, Uint8List input) {
    try {
      return _convert(context, typeOid, input);
    } on _InfiniteDateTimeElement {
      // Like a single `infinity` value: the array or range as a whole has no
      // `DateTime` equivalent.
      return UndecodedBytes(
        typeOid: typeOid,
        bytes: input,
        isBinary: true,
        encoding: context.encoding,
      );
    }
  }

  static Object? _convert(CodecContext context, int typeOid, Uint8List input) {
    late final buffer = ByteData.view(
      input.buffer,
      input.offsetInBytes,
      input.lengthInBytes,
    );

    switch (typeOid) {
      case TypeOid.character:
      case TypeOid.name:
      case TypeOid.text:
      case TypeOid.varChar:
        return context.encoding.decode(input);
      case TypeOid.boolean:
        return (buffer.getInt8(0) != 0);
      case TypeOid.smallInteger:
        return buffer.getInt16(0);
      case TypeOid.integer:
        return buffer.getInt32(0);
      case TypeOid.bigInteger:
        return buffer.getInt64(0);
      case TypeOid.real:
        return buffer.getFloat32(0);
      case TypeOid.double:
        return buffer.getFloat64(0);
      case TypeOid.time:
        return Time.fromMicroseconds(buffer.getInt64(0));
      case TypeOid.timestampWithoutTimezone:
      case TypeOid.timestampWithTimezone:
        final micros = buffer.getInt64(0);
        if (micros == timestampPosInfinityMicros ||
            micros == timestampNegInfinityMicros) {
          // No finite `DateTime` equivalent.
          return UndecodedBytes(
            typeOid: typeOid,
            bytes: input,
            isBinary: true,
            encoding: context.encoding,
          );
        }
        return dateTimeFromMicrosecondsSinceY2k(micros);

      case TypeOid.interval:
        return Interval(
          microseconds: buffer.getInt64(0),
          days: buffer.getInt32(8),
          months: buffer.getInt32(12),
        );

      case TypeOid.numeric:
        return _decodeNumeric(input);

      case TypeOid.date:
        final days = buffer.getInt32(0);
        if (days == datePosInfinityDays || days == dateNegInfinityDays) {
          // No finite `DateTime` equivalent.
          return UndecodedBytes(
            typeOid: typeOid,
            bytes: input,
            isBinary: true,
            encoding: context.encoding,
          );
        }
        return dateTimeFromDaysSinceY2k(days);

      case TypeOid.jsonb:
        {
          // Removes version which is first character and currently always '1'
          final bytes = input.buffer.asUint8List(
            input.offsetInBytes + 1,
            input.lengthInBytes - 1,
          );
          return _jsonFusedEncoding(context.encoding).decode(bytes);
        }

      case TypeOid.json:
        return _jsonFusedEncoding(context.encoding).decode(input);

      case TypeOid.byteArray:
        return input;

      case TypeOid.byteArrayArray:
        return readListBytes<Uint8List>(
          input,
          (reader, length) => reader.read(length),
        ).items;

      case TypeOid.uuid:
        return _decodeUuid(input);
      case TypeOid.uuidArray:
        return readListBytes<String>(
          input,
          (reader, _) => _decodeUuid(reader.read(16)),
        ).items;

      case TypeOid.inet:
        return decodeInetBinary(input);
      case TypeOid.cidr:
        return decodeCidrBinary(input);
      case TypeOid.macaddr:
      case TypeOid.macaddr8:
        return MacAddress(input);
      case TypeOid.inetArray:
        return readListBytes<Inet>(
          input,
          (reader, length) => decodeInetBinary(reader.read(length)),
        ).items;
      case TypeOid.cidrArray:
        return readListBytes<Cidr>(
          input,
          (reader, length) => decodeCidrBinary(reader.read(length)),
        ).items;
      case TypeOid.macaddrArray:
      case TypeOid.macaddr8Array:
        return readListBytes<MacAddress>(
          input,
          (reader, length) => MacAddress(reader.read(length)),
        ).items;

      case TypeOid.regtype:
        final data = input.buffer.asByteData(input.offsetInBytes, input.length);
        final oid = data.getInt32(0);
        return context.typeRegistry.resolveOid(oid);
      case TypeOid.voidType:
        return null;

      case TypeOid.point:
        return Point(buffer.getFloat64(0), buffer.getFloat64(8));

      case TypeOid.line:
        return Line(
          buffer.getFloat64(0),
          buffer.getFloat64(8),
          buffer.getFloat64(16),
        );

      case TypeOid.lineSegment:
        return LineSegment(
          Point(buffer.getFloat64(0), buffer.getFloat64(8)),
          Point(buffer.getFloat64(16), buffer.getFloat64(24)),
        );

      case TypeOid.box:
        return Box(
          Point(buffer.getFloat64(0), buffer.getFloat64(8)),
          Point(buffer.getFloat64(16), buffer.getFloat64(24)),
        );

      case TypeOid.path:
        final open = buffer.getInt8(0) == 0;
        final length = buffer.getInt32(1);
        final points = <Point>[];
        for (int i = 0; i < length; i++) {
          final x = buffer.getFloat64(i * 16 + 5);
          final y = buffer.getFloat64(i * 16 + 13);
          points.add(Point(x, y));
        }
        return Path(points, open: open);

      case TypeOid.polygon:
        final length = buffer.getInt32(0);
        final points = <Point>[];
        for (int i = 0; i < length; i++) {
          final x = buffer.getFloat64(i * 16 + 4);
          final y = buffer.getFloat64(i * 16 + 12);
          points.add(Point(x, y));
        }
        return Polygon(points);

      case TypeOid.circle:
        return Circle(
          Point(buffer.getFloat64(0), buffer.getFloat64(8)),
          buffer.getFloat64(16),
        );

      case TypeOid.booleanArray:
        return readListBytes<bool>(
          input,
          (reader, _) => reader.readUint8() != 0,
        ).items;

      case TypeOid.smallIntegerArray:
        return readListBytes<int>(
          input,
          (reader, _) => reader.readInt16(),
        ).items;
      case TypeOid.integerArray:
        return readListBytes<int>(
          input,
          (reader, _) => reader.readInt32(),
        ).items;
      case TypeOid.bigIntegerArray:
        return readListBytes<int>(
          input,
          (reader, _) => reader.readInt64(),
        ).items;

      case TypeOid.dateArray:
        return readListBytes<DateTime>(input, (reader, _) {
          final days = reader.readInt32();
          if (days == datePosInfinityDays || days == dateNegInfinityDays) {
            throw const _InfiniteDateTimeElement();
          }
          return dateTimeFromDaysSinceY2k(days);
        }).items;
      case TypeOid.timeArray:
        return readListBytes<Time>(
          input,
          (reader, _) => Time.fromMicroseconds(reader.readInt64()),
        ).items;
      case TypeOid.timestampArray:
      case TypeOid.timestampTzArray:
        return readListBytes<DateTime>(input, (reader, _) {
          final micros = reader.readInt64();
          if (micros == timestampPosInfinityMicros ||
              micros == timestampNegInfinityMicros) {
            throw const _InfiniteDateTimeElement();
          }
          return dateTimeFromMicrosecondsSinceY2k(micros);
        }).items;

      case TypeOid.varCharArray:
      case TypeOid.textArray:
        return readListBytes<String>(input, (reader, length) {
          return context.encoding.decode(length > 0 ? reader.read(length) : []);
        }).items;

      case TypeOid.doubleArray:
        return readListBytes<double>(
          input,
          (reader, _) => reader.readFloat64(),
        ).items;

      case TypeOid.numericArray:
        return readListBytes<String>(
          input,
          (reader, length) => _decodeNumeric(reader.read(length)),
        ).items;

      case TypeOid.jsonbArray:
        final (:items, :sqlNulls) = readListBytes<dynamic>(input, (
          reader,
          length,
        ) {
          reader.read(1);
          final bytes = reader.read(length - 1);
          return _jsonFusedEncoding(context.encoding).decode(bytes);
        });
        return JsonbListView(items, sqlNulls);

      case TypeOid.integerRange:
        final range = _decodeRange(context, buffer, input, TypeOid.integer);
        return range == null
            ? IntRange.empty()
            : IntRange(range.$1, range.$2, range.$3);
      case TypeOid.bigIntegerRange:
        final range = _decodeRange(context, buffer, input, TypeOid.bigInteger);
        return range == null
            ? IntRange.empty()
            : IntRange(range.$1, range.$2, range.$3);
      case TypeOid.dateRange:
        final range = _decodeRange(context, buffer, input, TypeOid.date);
        return range == null
            ? DateRange.empty()
            : DateRange(range.$1, range.$2, range.$3);
      case TypeOid.timestampRange:
        final range = _decodeRange(
          context,
          buffer,
          input,
          TypeOid.timestampWithoutTimezone,
        );
        return range == null
            ? DateTimeRange.empty()
            : DateTimeRange(range.$1, range.$2, range.$3);
      case TypeOid.timestampTzRange:
        final range = _decodeRange(
          context,
          buffer,
          input,
          TypeOid.timestampWithTimezone,
        );
        return range == null
            ? DateTimeRange.empty()
            : DateTimeRange(range.$1, range.$2, range.$3);
    }
    return UndecodedBytes(
      typeOid: typeOid,
      bytes: input,
      isBinary: true,
      encoding: context.encoding,
    );
  }

  static ({List<Object?> items, List<bool> sqlNulls}) readListBytes<V>(
    Uint8List data,
    V Function(ByteDataReader reader, int length) valueDecoder,
  ) {
    // Always `List<V?>`, so the runtime type does not depend on the content.
    if (data.length < 12) {
      return (items: <V?>[], sqlNulls: <bool>[]);
    }

    final reader = ByteDataReader()..add(data);
    final ndim = reader.readInt32();
    reader.read(8); // flags (has-null) + element type oid

    if (ndim <= 0) {
      return (items: <V?>[], sqlNulls: <bool>[]);
    }

    // One (size, lower bound) pair per dimension; the lower bound has no
    // Dart `List` equivalent and is discarded.
    final dimSizes = List<int>.generate(ndim, (_) {
      final size = reader.readInt32();
      reader.read(4); // lower bound
      return size;
    });

    final totalCount = dimSizes.fold<int>(1, (acc, s) => acc * s);

    final decoded = <V?>[];
    final sqlNulls = <bool>[];
    for (var i = 0; i < totalCount; i++) {
      final len = reader.readInt32();
      if (len == -1) {
        decoded.add(null);
        sqlNulls.add(true);
      } else {
        final v = valueDecoder(reader, len);
        decoded.add(v);
        sqlNulls.add(false);
      }
    }

    if (ndim == 1) {
      return (items: decoded, sqlNulls: sqlNulls);
    }

    // Fold the flat, row-major elements into nested lists, last dimension
    // first (it varies fastest on the wire).
    List<Object?> grouped = decoded;
    for (var d = dimSizes.length - 1; d > 0; d--) {
      final groupSize = dimSizes[d];
      final next = <Object?>[];
      for (var i = 0; i < grouped.length; i += groupSize) {
        next.add(grouped.sublist(i, i + groupSize));
      }
      grouped = next;
    }

    return (items: grouped, sqlNulls: sqlNulls);
  }

  /// Decode numeric / decimal to String without loosing precision.
  /// See encoding: https://github.com/postgres/postgres/blob/0e39a608ed5545cc6b9d538ac937c3c1ee8cdc36/src/backend/utils/adt/numeric.c#L305
  /// See implementation: https://github.com/charmander/pg-numeric/blob/0c310eeb11dc680dffb7747821e61d542831108b/index.js#L13
  static String _decodeNumeric(Uint8List value) {
    final reader = ByteDataReader()..add(value);
    final nDigits = reader
        .readInt16(); // non-zero digits, data buffer length = 2 * nDigits
    var weight = reader.readInt16(); // weight of first digit
    final signByte = reader
        .readUint16(); // NUMERIC_POS, NEG, NAN, PINF, or NINF
    final dScale = reader.readInt16(); // display scale
    if (signByte == 0xc000) return 'NaN';
    if (signByte == 0xd000) return 'Infinity';
    if (signByte == 0xf000) return '-Infinity';
    final sign = signByte == 0x4000 ? '-' : '';
    // Buffers, not `+=` in the loop, so building the digits stays linear.
    final intPart = StringBuffer();
    final fractPart = StringBuffer();

    final fractOmitted = -(weight + 1);
    if (fractOmitted > 0) {
      // If value < 0, the leading zeros in fractional part were omitted.
      fractPart.write('0000' * fractOmitted);
    }

    for (var i = 0; i < nDigits; i++) {
      final digits = reader.readInt16().toString().padLeft(4, '0');
      if (weight >= 0) {
        intPart.write(digits);
      } else {
        fractPart.write(digits);
      }
      weight--;
    }

    if (weight >= 0) {
      // Trailing zeros were omitted
      intPart.write('0000' * (weight + 1));
    }

    var result = intPart.toString().replaceAll(_leadingZerosRegExp, '');
    if (result.isEmpty) {
      result = '0'; // Show at least 0, if no int value is given.
    }
    result = '$sign$result';
    if (dScale > 0) {
      // Only add fractional digits, if dScale allows
      result +=
          '.${fractPart.toString().padRight(dScale, '0').substring(0, dScale)}';
    }
    return result;
  }

  static (T?, T?, Bounds)? _decodeRange<T>(
    CodecContext context,
    ByteData buffer,
    Uint8List dinput,
    int elementTypeOid,
  ) {
    final flag = buffer.getInt8(0);
    // `Bounds.fromFlag` throws for a flag it doesn't recognize, so it must
    // only be called for the flags handled below - otherwise a malformed or
    // unexpected flag byte would crash decoding instead of hitting the
    // `default: return null` fallback.
    switch (flag) {
      case 0 || 2 || 4 || 6:
        final bounds = Bounds.fromFlag(flag);
        final lowerLength = buffer.getInt32(1);
        final lowerBytes = dinput.sublist(5, 5 + lowerLength);
        final lower = _decodeRangeElement(context, elementTypeOid, lowerBytes);
        final upperLengthOffset = 5 + lowerLength;
        final upperLength = buffer.getInt32(upperLengthOffset);
        final upperStart = upperLengthOffset + 4;
        final upperBytes = dinput.sublist(upperStart, upperStart + upperLength);
        final upper = _decodeRangeElement(context, elementTypeOid, upperBytes);
        return (lower, upper, bounds);
      case 8 || 12:
        final bounds = Bounds.fromFlag(flag);
        final upperLength = buffer.getInt32(1);
        final bytes = dinput.sublist(5, 5 + upperLength);
        final upper = _decodeRangeElement(context, elementTypeOid, bytes);
        return (null, upper, bounds);
      case 16 || 18:
        final bounds = Bounds.fromFlag(flag);
        final lowerLength = buffer.getInt32(1);
        final bytes = dinput.sublist(5, 5 + lowerLength);
        final lower = _decodeRangeElement(context, elementTypeOid, bytes);
        return (lower, null, bounds);
      case 24:
        final bounds = Bounds.fromFlag(flag);
        return (null, null, bounds);
      default:
        return null;
    }
  }

  static T _decodeRangeElement<T>(
    CodecContext context,
    int elementTypeOid,
    Uint8List bytes,
  ) {
    final value = convert(context, elementTypeOid, bytes);
    if (value is UndecodedBytes) {
      // An `infinity` or `-infinity` bound of a `daterange`, `tsrange` or
      // `tstzrange`.
      throw const _InfiniteDateTimeElement();
    }
    return value as T;
  }

  static String _decodeUuid(Uint8List bytes) {
    late final buffer = ByteData.view(
      bytes.buffer,
      bytes.offsetInBytes,
      bytes.lengthInBytes,
    );
    final buf = StringBuffer();
    for (var i = 0; i < buffer.lengthInBytes; i++) {
      final byteValue = buffer.getUint8(i);
      final upperByteValue = byteValue >> 4;
      final lowerByteValue = byteValue & 0x0f;
      final upperByteHex = _hex[upperByteValue];
      final lowerByteHex = _hex[lowerByteValue];
      buf.write(upperByteHex);
      buf.write(lowerByteHex);
      if (i == 3 || i == 5 || i == 7 || i == 9) {
        buf.writeCharCode(_dashUnit);
      }
    }
    return buf.toString();
  }
}
