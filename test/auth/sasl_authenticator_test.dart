import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:postgres/messages.dart';
import 'package:postgres/postgres.dart';
import 'package:postgres/src/auth/auth.dart';
import 'package:postgres/src/auth/sasl_authenticator.dart';
import 'package:postgres/src/protocol/buffer.dart';
import 'package:test/test.dart';

List<int> _hmac(List<int> key, List<int> message) =>
    Hmac(sha256, key).convert(message).bytes;

/// The `Hi()` function of RFC 5802, built on `package:crypto` alone.
List<int> _hi(List<int> password, List<int> salt, int iterations) {
  var u = _hmac(password, [...salt, 0, 0, 0, 1]);
  final result = List<int>.from(u);
  for (var i = 1; i < iterations; i++) {
    u = _hmac(password, u);
    for (var j = 0; j < result.length; j++) {
      result[j] ^= u[j];
    }
  }
  return result;
}

AuthenticationMessage _message(int type, List<int> payload) {
  final bytes = ByteData(4)..setUint32(0, type);
  final reader = PgByteDataReader(codecContext: CodecContext.withDefaults())
    ..add(bytes.buffer.asUint8List())
    ..add(Uint8List.fromList(payload));
  return AuthenticationMessage.parse(reader, 4 + payload.length);
}

/// Runs the SCRAM-SHA-256 exchange against the server side computed here, and
/// checks the client proof. Returns the authenticator and the server signature.
(PostgresAuthenticator, String) _exchange({
  required String password,
  required List<int> salt,
  required int iterations,
}) {
  final sent = <ClientMessage>[];
  final authenticator = createAuthenticator(
    PostgresAuthConnection('user', password, sent.add),
    AuthenticationScheme.scramSha256,
  );

  authenticator.onMessage(
    _message(
      AuthenticationMessageType.sasl,
      utf8.encode('SCRAM-SHA-256\x00\x00'),
    ),
  );
  final clientFirst = utf8.decode(
    (sent.single as SaslClientFirstMessage).bytesToSendToServer,
  );
  expect(clientFirst, startsWith('n,,n=user,r='));
  final clientFirstBare = clientFirst.substring(3);
  final clientNonce = clientFirstBare.substring('n=user,r='.length);

  final serverNonce = '${clientNonce}3rfcNHYJY1ZVvWVs7j';
  final serverFirst = 'r=$serverNonce,s=${base64.encode(salt)},i=$iterations';
  authenticator.onMessage(
    _message(AuthenticationMessageType.saslContinue, utf8.encode(serverFirst)),
  );
  expect(sent, hasLength(2));
  final clientFinal = utf8.decode(
    (sent.last as SaslClientLastMessage).bytesToSendToServer,
  );

  final clientFinalWithoutProof = 'c=biws,r=$serverNonce';
  final authMessage = utf8.encode(
    '$clientFirstBare,$serverFirst,$clientFinalWithoutProof',
  );
  final saltedPassword = _hi(utf8.encode(password), salt, iterations);
  final clientKey = _hmac(saltedPassword, utf8.encode('Client Key'));
  final clientSignature = _hmac(sha256.convert(clientKey).bytes, authMessage);
  final clientProof = [
    for (var i = 0; i < 32; i++) clientKey[i] ^ clientSignature[i],
  ];
  expect(
    clientFinal,
    '$clientFinalWithoutProof,p=${base64.encode(clientProof)}',
  );

  final serverKey = _hmac(saltedPassword, utf8.encode('Server Key'));
  return (authenticator, base64.encode(_hmac(serverKey, authMessage)));
}

void main() {
  group('SCRAM-SHA-256 authenticator', () {
    final salt = List<int>.generate(16, (i) => (i * 37 + 11) & 0xFF);

    final cases = [
      ('pencil', 4096),
      ('pencil', 1),
      ('pencil', 2),
      ('', 4096),
      ('pässwörd-пароль', 4096),
      ('a-password-that-is-longer-than-the-hmac-block-size' * 3, 4096),
      ('pencil', 15000),
    ];
    for (final (password, iterations) in cases) {
      test(
        'exchange: ${password.length} characters, $iterations iterations',
        () {
          final (authenticator, serverSignature) = _exchange(
            password: password,
            salt: salt,
            iterations: iterations,
          );
          authenticator.onMessage(
            _message(
              AuthenticationMessageType.saslFinal,
              utf8.encode('v=$serverSignature'),
            ),
          );
        },
      );
    }

    test('rejects a wrong server signature', () {
      final (authenticator, _) = _exchange(
        password: 'pencil',
        salt: salt,
        iterations: 4096,
      );
      final wrong = base64.encode(List<int>.filled(32, 7));
      expect(
        () => authenticator.onMessage(
          _message(
            AuthenticationMessageType.saslFinal,
            utf8.encode('v=$wrong'),
          ),
        ),
        throwsA(
          isA<PgException>().having(
            (e) => e.message,
            'message',
            contains('Server signature verification failed'),
          ),
        ),
      );
    });
  });
}
