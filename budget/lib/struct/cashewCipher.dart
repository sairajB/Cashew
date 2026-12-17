import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

/// Thrown when data cannot be decrypted with this passphrase
/// (wrong passphrase, or the file was altered).
class WrongPassphraseException implements Exception {
  @override
  String toString() => "Wrong passphrase, or the file was altered";
}

/// Thrown when the data is not a file encrypted by CashewCipher.
class NotCashewFileException implements Exception {
  @override
  String toString() => "Not an encrypted Cashew file";
}

/// Encrypts files with a passphrase before they leave the device.
///
/// Format: "CSHW1" | salt(16) | nonce(12) | ciphertext | mac(16)
/// AES-256-GCM, key from PBKDF2-HMAC-SHA256 over a random per-file salt.
class CashewCipher {
  CashewCipher(this._passphrase, {int iterations = 210000})
      : _kdf = Pbkdf2(
            macAlgorithm: Hmac.sha256(), iterations: iterations, bits: 256);

  static final List<int> _magic = utf8.encode('CSHW1');
  static const int _saltLength = 16;
  static const int _nonceLength = 12;
  static const int _macLength = 16;

  final String _passphrase;
  final Pbkdf2 _kdf;
  final AesGcm _aes = AesGcm.with256bits();
  final Map<String, SecretKey> _keyCache = {};
  final Random _random = Random.secure();

  Future<SecretKey> _keyFor(List<int> salt) async {
    final cacheKey = base64Encode(salt);
    final cached = _keyCache[cacheKey];
    if (cached != null) return cached;
    final key = await _kdf.deriveKey(
      secretKey: SecretKey(utf8.encode(_passphrase)),
      nonce: salt,
    );
    _keyCache[cacheKey] = key;
    return key;
  }

  List<int> _randomBytes(int n) =>
      List<int>.generate(n, (_) => _random.nextInt(256));

  Future<Uint8List> encrypt(Uint8List plain) async {
    final salt = _randomBytes(_saltLength);
    final nonce = _randomBytes(_nonceLength);
    final box = await _aes.encrypt(plain,
        secretKey: await _keyFor(salt), nonce: nonce);
    final out = BytesBuilder(copy: false)
      ..add(_magic)
      ..add(salt)
      ..add(nonce)
      ..add(box.cipherText)
      ..add(box.mac.bytes);
    return out.toBytes();
  }

  Future<Uint8List> decrypt(Uint8List data) async {
    final headerLength = _magic.length + _saltLength + _nonceLength;
    if (data.length < headerLength + _macLength) throw NotCashewFileException();
    for (int i = 0; i < _magic.length; i++) {
      if (data[i] != _magic[i]) throw NotCashewFileException();
    }
    int offset = _magic.length;
    final salt = data.sublist(offset, offset + _saltLength);
    offset += _saltLength;
    final nonce = data.sublist(offset, offset + _nonceLength);
    offset += _nonceLength;
    final cipherText = data.sublist(offset, data.length - _macLength);
    final mac = Mac(data.sublist(data.length - _macLength));
    try {
      final plain = await _aes.decrypt(
        SecretBox(cipherText, nonce: nonce, mac: mac),
        secretKey: await _keyFor(salt),
      );
      return Uint8List.fromList(plain);
    } on SecretBoxAuthenticationError {
      throw WrongPassphraseException();
    }
  }
}
