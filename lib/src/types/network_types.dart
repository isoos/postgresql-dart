import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:meta/meta.dart';

/// A PostgreSQL `inet` value: an IPv4 or IPv6 host address with an optional
/// network prefix length.
@immutable
class Inet {
  final Uint8List _bytes;

  /// Defaults to 32 (IPv4) or 128 (IPv6).
  final int prefixLength;

  Inet(List<int> address, {int? prefixLength})
    : _bytes = _checkedAddress(address),
      prefixLength = _checkedPrefix(address.length, prefixLength);

  /// Parses e.g. `10.0.0.1`, `10.0.0.1/8` or `::1`.
  factory Inet.parse(String text) {
    final (address, prefix) = _parseWithPrefix(text, requirePrefix: false);
    return Inet(address, prefixLength: prefix);
  }

  bool get isIPv4 => _bytes.length == 4;
  bool get isIPv6 => _bytes.length == 16;

  Uint8List get address => Uint8List.fromList(_bytes);

  @override
  String toString() {
    final text = _formatAddress(_bytes);
    return prefixLength == _bytes.length * 8 ? text : '$text/$prefixLength';
  }

  @override
  int get hashCode => Object.hash(prefixLength, Object.hashAll(_bytes));

  @override
  bool operator ==(Object other) =>
      other is Inet &&
      other.prefixLength == prefixLength &&
      const ListEquality<int>().equals(other._bytes, _bytes);
}

/// A PostgreSQL `cidr` value: an IPv4 or IPv6 network specification.
@immutable
class Cidr {
  final Uint8List _bytes;

  final int prefixLength;

  /// Throws a [FormatException] if bits are set to the right of the prefix.
  Cidr(List<int> address, int prefixLength)
    : _bytes = _checkedAddress(address),
      prefixLength = _checkedPrefix(address.length, prefixLength) {
    for (var i = this.prefixLength; i < _bytes.length * 8; i++) {
      if (_bytes[i >> 3] & (0x80 >> (i & 7)) != 0) {
        throw FormatException('Value has bits set to right of mask.', _bytes);
      }
    }
  }

  /// Parses e.g. `10.0.0.0/8` or `2001:db8::/32`.
  factory Cidr.parse(String text) {
    final (address, prefix) = _parseWithPrefix(text, requirePrefix: true);
    return Cidr(address, prefix!);
  }

  bool get isIPv4 => _bytes.length == 4;
  bool get isIPv6 => _bytes.length == 16;

  Uint8List get address => Uint8List.fromList(_bytes);

  @override
  String toString() => '${_formatAddress(_bytes)}/$prefixLength';

  @override
  int get hashCode => Object.hash(prefixLength, Object.hashAll(_bytes));

  @override
  bool operator ==(Object other) =>
      other is Cidr &&
      other.prefixLength == prefixLength &&
      const ListEquality<int>().equals(other._bytes, _bytes);
}

/// A PostgreSQL `macaddr` (6 bytes) or `macaddr8` (8 bytes) value.
///
/// The same class is used for both types, the length is only checked when
/// the value is sent as a `Type.macaddr` (6 bytes) or `Type.macaddr8`
/// (8 bytes) parameter, and a mismatch throws a [FormatException].
@immutable
class MacAddress {
  final Uint8List _bytes;

  MacAddress(List<int> bytes) : _bytes = _checkedMac(bytes);

  /// Parses `:` or `-` separated hex bytes, e.g. `08:00:2b:01:02:03`.
  factory MacAddress.parse(String text) {
    final parts = text.split(RegExp('[:-]'));
    final bytes = <int>[];
    for (final part in parts) {
      final value = part.length == 2 ? int.tryParse(part, radix: 16) : null;
      if (value == null) {
        throw FormatException('Invalid MAC address.', text);
      }
      bytes.add(value);
    }
    if (bytes.length != 6 && bytes.length != 8) {
      throw FormatException('Invalid MAC address.', text);
    }
    return MacAddress(bytes);
  }

  Uint8List get bytes => Uint8List.fromList(_bytes);

  @override
  String toString() =>
      _bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join(':');

  @override
  int get hashCode => Object.hashAll(_bytes);

  @override
  bool operator ==(Object other) =>
      other is MacAddress &&
      const ListEquality<int>().equals(other._bytes, _bytes);
}

Uint8List _checkedAddress(List<int> address) {
  if (address.length != 4 && address.length != 16) {
    throw ArgumentError.value(address, 'address', 'Must have 4 or 16 bytes.');
  }
  return Uint8List.fromList(address);
}

int _checkedPrefix(int addressLength, int? prefixLength) {
  final max = addressLength * 8;
  if (prefixLength == null) return max;
  RangeError.checkValueInInterval(prefixLength, 0, max, 'prefixLength');
  return prefixLength;
}

Uint8List _checkedMac(List<int> bytes) {
  if (bytes.length != 6 && bytes.length != 8) {
    throw ArgumentError.value(bytes, 'bytes', 'Must have 6 or 8 bytes.');
  }
  return Uint8List.fromList(bytes);
}

(List<int>, int?) _parseWithPrefix(String text, {required bool requirePrefix}) {
  final slash = text.indexOf('/');
  final addressText = slash < 0 ? text : text.substring(0, slash);
  int? prefix;
  if (slash >= 0) {
    prefix = int.tryParse(text.substring(slash + 1));
    final max = addressText.contains(':') ? 128 : 32;
    if (prefix == null || prefix < 0 || prefix > max) {
      throw FormatException('Invalid prefix length.', text);
    }
  } else if (requirePrefix) {
    throw FormatException('Missing prefix length.', text);
  }
  try {
    final address = addressText.contains(':')
        ? Uri.parseIPv6Address(addressText)
        : Uri.parseIPv4Address(addressText);
    return (address, prefix);
  } on FormatException {
    throw FormatException('Invalid IP address.', text);
  }
}

/// Formats like PostgreSQL does (zero-run compression, dotted IPv4 tail).
String _formatAddress(Uint8List a) {
  if (a.length == 4) return a.join('.');
  final words = [for (var i = 0; i < 16; i += 2) a[i] << 8 | a[i + 1]];
  var bestBase = -1, bestLen = 0, curBase = -1, curLen = 0;
  for (var i = 0; i < 8; i++) {
    if (words[i] == 0) {
      if (curBase == -1) {
        curBase = i;
        curLen = 1;
      } else {
        curLen++;
      }
    } else if (curBase != -1) {
      if (bestBase == -1 || curLen > bestLen) {
        bestBase = curBase;
        bestLen = curLen;
      }
      curBase = -1;
    }
  }
  if (curBase != -1 && (bestBase == -1 || curLen > bestLen)) {
    bestBase = curBase;
    bestLen = curLen;
  }
  if (bestBase != -1 && bestLen < 2) bestBase = -1;

  final out = StringBuffer();
  var i = 0;
  while (i < 8) {
    if (bestBase != -1 && i == bestBase) {
      out.write(':');
      i += bestLen;
      if (i == 8) out.write(':');
      continue;
    }
    if (i != 0) out.write(':');
    if (i == 6 &&
        bestBase == 0 &&
        (bestLen == 6 ||
            (bestLen == 7 && words[7] != 1) ||
            (bestLen == 5 && words[5] == 0xffff))) {
      out.write(a.sublist(12).join('.'));
      break;
    }
    out.write(words[i].toRadixString(16));
    i++;
  }
  return out.toString();
}

// Binary: family (2: IPv4, 3: IPv6), prefix, is_cidr, length, address.

Uint8List encodeInetBinary(Inet value) =>
    _encodeNetwork(value._bytes, value.prefixLength, false);

Uint8List encodeCidrBinary(Cidr value) =>
    _encodeNetwork(value._bytes, value.prefixLength, true);

Uint8List _encodeNetwork(Uint8List address, int prefixLength, bool isCidr) =>
    Uint8List.fromList([
      address.length == 4 ? 2 : 3,
      prefixLength,
      if (isCidr) 1 else 0,
      address.length,
      ...address,
    ]);

Inet decodeInetBinary(Uint8List bytes) =>
    Inet(bytes.sublist(4), prefixLength: bytes[1]);

Cidr decodeCidrBinary(Uint8List bytes) => Cidr(bytes.sublist(4), bytes[1]);
