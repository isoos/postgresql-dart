import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// PBKDF2-HMAC-SHA256 ([RFC 8018][]) with a single 32-byte output block: the
/// `Hi()` function of SCRAM-SHA-256 ([RFC 5802][], [RFC 7677][]).
///
/// Every iteration after the first is an HMAC of a 32-byte message with the
/// same key. `package:crypto` has no way to keep the hash state of the padded
/// key, so an `Hmac` hashes four blocks per iteration and allocates its sinks
/// and digests. Here the two padded key blocks are compressed once, and each
/// iteration compresses the two remaining blocks without allocating.
///
/// [RFC 8018]: https://www.rfc-editor.org/rfc/rfc8018#section-5.2
/// [RFC 5802]: https://www.rfc-editor.org/rfc/rfc5802#section-2.2
/// [RFC 7677]: https://www.rfc-editor.org/rfc/rfc7677
Uint8List pbkdf2HmacSha256(List<int> password, List<int> salt, int iterations) {
  if (iterations < 1) {
    throw ArgumentError.value(iterations, 'iterations', 'must be positive');
  }

  // U1 = HMAC(password, salt + INT(1)): the only message of variable length.
  final first = Hmac(sha256, password).convert([...salt, 0, 0, 0, 1]).bytes;
  final u = Uint32List(8);
  final firstData = ByteData.sublistView(Uint8List.fromList(first));
  for (var i = 0; i < 8; i++) {
    u[i] = firstData.getUint32(i * 4);
  }
  final result = Uint32List.fromList(u);

  if (iterations > 1) {
    // A key longer than the block size is hashed first (RFC 2104).
    final key = Uint8List(64);
    key.setAll(
      0,
      password.length > 64 ? sha256.convert(password).bytes : password,
    );
    final keyData = ByteData.sublistView(key);

    // The message schedule: words 0..15 hold the block to compress.
    final w = Uint32List(64);
    final inner = Uint32List.fromList(_initialState);
    final outer = Uint32List.fromList(_initialState);
    for (var i = 0; i < 16; i++) {
      w[i] = keyData.getUint32(i * 4) ^ 0x36363636;
    }
    _compress(inner, w);
    for (var i = 0; i < 16; i++) {
      w[i] = keyData.getUint32(i * 4) ^ 0x5c5c5c5c;
    }
    _compress(outer, w);

    // Both remaining blocks are a 32-byte value followed by the same padding:
    // the 0x80 byte, zeros, and the length in bits of the key block and the
    // value ((64 + 32) * 8).
    w[8] = 0x80000000;
    w.fillRange(9, 15, 0);
    w[15] = 768;

    final state = Uint32List(8);
    for (var n = 1; n < iterations; n++) {
      state.setAll(0, inner);
      w.setAll(0, u);
      _compress(state, w);

      w.setRange(0, 8, state);
      u.setAll(0, outer);
      _compress(u, w);

      for (var i = 0; i < 8; i++) {
        result[i] ^= u[i];
      }
    }
  }

  final bytes = ByteData(32);
  for (var i = 0; i < 8; i++) {
    bytes.setUint32(i * 4, result[i]);
  }
  return bytes.buffer.asUint8List();
}

const _mask32 = 0xFFFFFFFF;

const _initialState = <int>[
  0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, //
  0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
];

const _roundConstants = <int>[
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, //
  0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
  0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
  0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
  0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
  0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
  0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
  0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
  0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

/// The SHA-256 compression function (FIPS 180-4, section 6.2.2): updates
/// [state] with the block in the first 16 words of [w], using the rest of [w]
/// as the message schedule.
void _compress(Uint32List state, Uint32List w) {
  for (var i = 16; i < 64; i++) {
    final x = w[i - 15];
    final y = w[i - 2];
    final s0 = ((x >> 7) | (x << 25)) ^ ((x >> 18) | (x << 14)) ^ (x >> 3);
    final s1 = ((y >> 17) | (y << 15)) ^ ((y >> 19) | (y << 13)) ^ (y >> 10);
    w[i] = w[i - 16] + (s0 & _mask32) + w[i - 7] + (s1 & _mask32);
  }

  var a = state[0];
  var b = state[1];
  var c = state[2];
  var d = state[3];
  var e = state[4];
  var f = state[5];
  var g = state[6];
  var h = state[7];

  for (var i = 0; i < 64; i++) {
    final s1 =
        ((e >> 6) | (e << 26)) ^
        ((e >> 11) | (e << 21)) ^
        ((e >> 25) | (e << 7));
    final ch = (e & f) ^ (~e & g);
    final t1 = h + (s1 & _mask32) + ch + _roundConstants[i] + w[i];
    final s0 =
        ((a >> 2) | (a << 30)) ^
        ((a >> 13) | (a << 19)) ^
        ((a >> 22) | (a << 10));
    final maj = (a & b) ^ (a & c) ^ (b & c);
    final t2 = (s0 & _mask32) + maj;
    h = g;
    g = f;
    f = e;
    e = (d + t1) & _mask32;
    d = c;
    c = b;
    b = a;
    a = (t1 + t2) & _mask32;
  }

  state[0] += a;
  state[1] += b;
  state[2] += c;
  state[3] += d;
  state[4] += e;
  state[5] += f;
  state[6] += g;
  state[7] += h;
}
