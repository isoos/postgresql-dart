import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:postgres/src/auth/pbkdf2.dart';
import 'package:test/test.dart';

/// PBKDF2-HMAC-SHA256 with one output block, built on `package:crypto` alone.
List<int> _reference(List<int> password, List<int> salt, int iterations) {
  final hmac = Hmac(sha256, password);
  var u = hmac.convert([...salt, 0, 0, 0, 1]).bytes;
  final result = Uint8List.fromList(u);
  for (var i = 1; i < iterations; i++) {
    u = hmac.convert(u).bytes;
    for (var j = 0; j < result.length; j++) {
      result[j] ^= u[j];
    }
  }
  return result;
}

String _hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

void main() {
  group('pbkdf2HmacSha256', () {
    // The first 32 bytes of the published test vectors.
    final vectors = [
      (
        'password',
        'salt',
        1,
        '120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b',
      ),
      (
        'password',
        'salt',
        2,
        'ae4d0c95af6b46d32d0adff928f06dd02a303f8ef3c251dfd6e2d85a95474c43',
      ),
      (
        'password',
        'salt',
        4096,
        'c5e478d59288c841aa530db6845c4c8d962893a001ce4e11a4963873aa98134a',
      ),
      (
        'passwordPASSWORDpassword',
        'saltSALTsaltSALTsaltSALTsaltSALTsalt',
        4096,
        '348c89dbcbd32b2f32d814b8116e84cf2b17347ebc1800181c4e2a1fb8dd53e1',
      ),
      // RFC 7914, section 11.
      (
        'passwd',
        'salt',
        1,
        '55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc',
      ),
    ];
    for (final (password, salt, iterations, expected) in vectors) {
      test('known vector: $password, $salt, $iterations', () {
        final actual = pbkdf2HmacSha256(
          utf8.encode(password),
          utf8.encode(salt),
          iterations,
        );
        expect(_hex(actual), expected);
      });
    }

    test('RFC 7677 example exchange', () {
      const clientFirstBare = 'n=user,r=rOprNGfwEbeRWgbNEkqO';
      const serverFirst =
          r'r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,'
          's=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096';
      const clientFinalWithoutProof =
          r'c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0';
      final authMessage = utf8.encode(
        '$clientFirstBare,$serverFirst,$clientFinalWithoutProof',
      );

      final saltedPassword = pbkdf2HmacSha256(
        utf8.encode('pencil'),
        base64.decode('W22ZaJ0SNY7soEsUEjb6gQ=='),
        4096,
      );

      final clientKey = Hmac(
        sha256,
        saltedPassword,
      ).convert(utf8.encode('Client Key')).bytes;
      final clientSignature = Hmac(
        sha256,
        sha256.convert(clientKey).bytes,
      ).convert(authMessage).bytes;
      final clientProof = [
        for (var i = 0; i < 32; i++) clientKey[i] ^ clientSignature[i],
      ];
      expect(
        base64.encode(clientProof),
        'dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ=',
      );

      final serverKey = Hmac(
        sha256,
        saltedPassword,
      ).convert(utf8.encode('Server Key')).bytes;
      expect(
        base64.encode(Hmac(sha256, serverKey).convert(authMessage).bytes),
        '6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=',
      );
    });

    test('matches an HMAC-based implementation: iteration counts', () {
      final password = utf8.encode('correct horse battery staple');
      final salt = List<int>.generate(16, (i) => (i * 37 + 11) & 0xFF);
      for (final iterations in [1, 2, 3, 10, 1000, 4096, 15000]) {
        expect(
          pbkdf2HmacSha256(password, salt, iterations),
          _reference(password, salt, iterations),
          reason: 'iterations: $iterations',
        );
      }
    });

    test('matches an HMAC-based implementation: password lengths', () {
      final salt = List<int>.generate(16, (i) => (i * 91 + 7) & 0xFF);
      // Around the 64-byte block size: a longer key is hashed first.
      for (final length in [0, 1, 31, 32, 55, 56, 63, 64, 65, 127, 128, 300]) {
        final password = List<int>.generate(length, (i) => (i * 13 + 5) & 0xFF);
        expect(
          pbkdf2HmacSha256(password, salt, 100),
          _reference(password, salt, 100),
          reason: 'password length: $length',
        );
      }
    });

    test('matches an HMAC-based implementation: salt lengths', () {
      final password = utf8.encode('pässwörd-пароль');
      for (final length in [0, 1, 16, 51, 52, 55, 56, 59, 60, 64, 100]) {
        final salt = List<int>.generate(length, (i) => (i * 7 + 3) & 0xFF);
        expect(
          pbkdf2HmacSha256(password, salt, 100),
          _reference(password, salt, 100),
          reason: 'salt length: $length',
        );
      }
    });

    test('rejects a non-positive iteration count', () {
      expect(() => pbkdf2HmacSha256([1], [2], 0), throwsArgumentError);
    });
  });
}
