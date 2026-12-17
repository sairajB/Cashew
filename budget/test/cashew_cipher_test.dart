import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:budget/struct/cashewCipher.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List randomBytes(int n) {
  final r = Random(42);
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

void main() {
  final cipher = CashewCipher('correct horse', iterations: 1000);

  test('round trip empty and large data', () async {
    for (final plain in [Uint8List(0), randomBytes(3 * 1024 * 1024)]) {
      final enc = await cipher.encrypt(plain);
      expect(await cipher.decrypt(enc), equals(plain));
    }
  });

  test('output starts with CSHW1 header and has expected length', () async {
    final plain = randomBytes(100);
    final enc = await cipher.encrypt(plain);
    expect(enc.sublist(0, 5), equals(utf8.encode('CSHW1')));
    expect(enc.length, 5 + 16 + 12 + 100 + 16);
  });

  test('fresh salt and nonce each time', () async {
    final plain = randomBytes(50);
    final a = await cipher.encrypt(plain);
    final b = await cipher.encrypt(plain);
    expect(a, isNot(equals(b)));
  });

  test('wrong passphrase throws WrongPassphraseException', () async {
    final enc = await cipher.encrypt(randomBytes(50));
    final other = CashewCipher('wrong', iterations: 1000);
    expect(() => other.decrypt(enc), throwsA(isA<WrongPassphraseException>()));
  });

  test('tampered ciphertext throws WrongPassphraseException', () async {
    final enc = await cipher.encrypt(randomBytes(50));
    enc[40] ^= 0xff;
    expect(
        () => cipher.decrypt(enc), throwsA(isA<WrongPassphraseException>()));
  });

  test('non-Cashew data throws NotCashewFileException', () async {
    expect(
        () => cipher.decrypt(
            Uint8List.fromList(utf8.encode('SQLite format 3\u0000 data'))),
        throwsA(isA<NotCashewFileException>()));
  });
}
