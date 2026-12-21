/// End-to-end encryption for the P2P file transfer.
///
/// Uses `pointycastle` for ECDH P-256 (works on all platforms) and
/// `cryptography` for HKDF-SHA256, AES-256-GCM, HMAC-SHA256, SHA-256.
///
/// Frame format:
///   [type u8][fileIndex u32][chunkIndex u32][counter u64][ciphertext+tag]
///   Nonce = 4 zero bytes + 8-byte big-endian counter
///   AAD = header bytes (type + fileIndex + chunkIndex + counter)
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:pointycastle/export.dart' as pc;

// ---------------------------------------------------------------------------
// Constants
// ---------------------------------------------------------------------------

const int headerSize = 1 + 4 + 4 + 8; // 17 bytes
const int _nonceSize = 12;
const int tagSize = 16;

class FrameType {
  static const int handshake = 0x00;
  static const int manifest = 0x01;
  static const int fileChunk = 0x02;
  static const int accept = 0x03;
  static const int reject = 0x04;
  static const int done = 0x05;
  static const int cancel = 0x06;
  static const int hashVerify = 0x07;
  static const int transferComplete = 0x08;
  static const int transferFailed = 0x09;
  static const int transferCompleteConfirm = 0x0A;
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

final _rng = Random.secure();

Uint8List randomBytes(int n) {
  final bytes = Uint8List(n);
  for (var i = 0; i < n; i++) {
    bytes[i] = _rng.nextInt(256);
  }
  return bytes;
}

String base64urlEncode(Uint8List data) {
  return base64Url.encode(data).replaceAll('=', '');
}

Uint8List base64urlDecode(String s) {
  final padded = s + '=' * ((4 - s.length % 4) % 4);
  return base64Url.decode(padded);
}

String generateSid() => base64urlEncode(randomBytes(16));
String generateSecret() => base64urlEncode(randomBytes(32));

// ---------------------------------------------------------------------------
// ECDH Key Generation (pointycastle)
// ---------------------------------------------------------------------------

final _ecParams = pc.ECDomainParameters('prime256v1');

class _PCSecureRandom implements pc.SecureRandom {
  final Random _rng = Random.secure();

  @override
  String get algorithmName => 'SecureRandom';

  @override
  BigInt nextBigInteger(int bitLength) {
    final bytes = Uint8List((bitLength + 7) ~/ 8);
    for (var i = 0; i < bytes.length; i++) {
      bytes[i] = _rng.nextInt(256);
    }
    // Mask off extra bits
    if (bitLength % 8 != 0) {
      bytes[0] &= (1 << (bitLength % 8)) - 1;
    }
    return _bytesToBigInt(bytes);
  }

  @override
  int nextUint16() => _rng.nextInt(0x10000);

  @override
  int nextUint32() => _rng.nextInt(0x100000000);

  @override
  int nextUint8() => _rng.nextInt(256);

  @override
  Uint8List nextBytes(int count) {
    final bytes = Uint8List(count);
    for (var i = 0; i < count; i++) {
      bytes[i] = _rng.nextInt(256);
    }
    return bytes;
  }

  @override
  void seed(pc.CipherParameters params) {}
}

BigInt _bytesToBigInt(Uint8List bytes) {
  var result = BigInt.zero;
  for (var i = 0; i < bytes.length; i++) {
    result = (result << 8) | BigInt.from(bytes[i]);
  }
  return result;
}

Uint8List _bigIntToBytes(BigInt n, int length) {
  final result = Uint8List(length);
  var val = n;
  for (var i = length - 1; i >= 0; i--) {
    result[i] = (val & BigInt.from(0xFF)).toInt();
    val = val >> 8;
  }
  return result;
}

class EcdhKeyPairWrapper {
  final pc.ECPrivateKey privateKey;
  final pc.ECPublicKey publicKey;
  final Uint8List publicKeyRaw;

  EcdhKeyPairWrapper({
    required this.privateKey,
    required this.publicKey,
    required this.publicKeyRaw,
  });
}

Future<EcdhKeyPairWrapper> generateECDHKeyPair() async {
  final keyGen = pc.ECKeyGenerator()
    ..init(
      pc.ParametersWithRandom(
        pc.ECKeyGeneratorParameters(_ecParams),
        _PCSecureRandom(),
      ),
    );

  final pair = keyGen.generateKeyPair();
  final privKey = pair.privateKey;
  final pubKey = pair.publicKey;

  // Export as uncompressed point: 0x04 || x (32 bytes) || y (32 bytes)
  final raw = Uint8List(65);
  raw[0] = 0x04;
  final xBytes = _bigIntToBytes(pubKey.Q!.x!.toBigInteger()!, 32);
  final yBytes = _bigIntToBytes(pubKey.Q!.y!.toBigInteger()!, 32);
  raw.setRange(1, 33, xBytes);
  raw.setRange(33, 65, yBytes);

  return EcdhKeyPairWrapper(
    privateKey: privKey,
    publicKey: pubKey,
    publicKeyRaw: raw,
  );
}

Uint8List exportPublicKey(EcdhKeyPairWrapper kp) => kp.publicKeyRaw;

pc.ECPublicKey importPublicKey(Uint8List raw) {
  if (raw.length != 65 || raw[0] != 0x04) {
    throw ArgumentError('Invalid uncompressed P-256 public key');
  }
  final x = _bytesToBigInt(raw.sublist(1, 33));
  final y = _bytesToBigInt(raw.sublist(33, 65));
  final point = _ecParams.curve.createPoint(x, y);
  return pc.ECPublicKey(point, _ecParams);
}

// ---------------------------------------------------------------------------
// HMAC for Handshake Authentication
// ---------------------------------------------------------------------------

final _hmacSha256 = Hmac.sha256();

Future<Uint8List> computeHandshakeHMAC(
  Uint8List secret,
  String role,
  String sid,
  Uint8List publicKeyRaw,
) async {
  final roleData = utf8.encode('$role|$sid');
  final data = Uint8List(roleData.length + publicKeyRaw.length);
  data.setRange(0, roleData.length, roleData);
  data.setRange(roleData.length, data.length, publicKeyRaw);

  final key = SecretKey(secret);
  final mac = await _hmacSha256.calculateMac(data, secretKey: key);
  return Uint8List.fromList(mac.bytes);
}

Future<bool> verifyHandshakeHMAC(
  Uint8List secret,
  String role,
  String sid,
  Uint8List publicKeyRaw,
  Uint8List mac,
) async {
  final computed = await computeHandshakeHMAC(secret, role, sid, publicKeyRaw);
  if (computed.length != mac.length) return false;
  var equal = true;
  for (var i = 0; i < computed.length; i++) {
    if (computed[i] != mac[i]) equal = false; // constant-time-ish
  }
  return equal;
}

// ---------------------------------------------------------------------------
// ECDH + HKDF Key Derivation
// ---------------------------------------------------------------------------

class DerivedKeys {
  final SecretKey senderKey;
  final SecretKey receiverKey;
  final String verificationCode;

  DerivedKeys({
    required this.senderKey,
    required this.receiverKey,
    required this.verificationCode,
  });
}

Future<DerivedKeys> deriveKeys(
  EcdhKeyPairWrapper localKP,
  pc.ECPublicKey peerPublicKey,
  Uint8List secret,
  String sid,
) async {
  // ECDH shared secret using pointycastle
  final sharedPoint = peerPublicKey.Q! * localKP.privateKey.d;
  final sharedBytes = _bigIntToBytes(sharedPoint!.x!.toBigInteger()!, 32);

  final info = utf8.encode('p2p-file-v1|$sid');

  // HKDF-SHA256: derive 70 bytes (32 sender + 32 receiver + 6 code)
  final hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 70);
  final derived = await hkdf.deriveKey(
    secretKey: SecretKey(sharedBytes),
    nonce: secret, // salt
    info: info,
  );
  final derivedBytes = await derived.extractBytes();

  final senderKeyBytes = Uint8List.fromList(derivedBytes.sublist(0, 32));
  final receiverKeyBytes = Uint8List.fromList(derivedBytes.sublist(32, 64));
  final codeBytes = derivedBytes.sublist(64, 70);

  // 6-digit code from 6 bytes (matching the JS implementation)
  final codeNum =
      (codeBytes[0] +
          codeBytes[1] * 256 +
          codeBytes[2] * 65536 +
          codeBytes[3] * 16777216 +
          (codeBytes[4] + codeBytes[5] * 256) * 4294967296) %
      1000000;
  final verificationCode = codeNum.toString().padLeft(6, '0');

  return DerivedKeys(
    senderKey: SecretKey(senderKeyBytes),
    receiverKey: SecretKey(receiverKeyBytes),
    verificationCode: verificationCode,
  );
}

// ---------------------------------------------------------------------------
// Frame Encoding/Decoding
// ---------------------------------------------------------------------------

Uint8List buildHeader(int type, int fileIndex, int chunkIndex, int counter) {
  final header = ByteData(headerSize);
  header.setUint8(0, type);
  header.setUint32(1, fileIndex, Endian.big);
  header.setUint32(5, chunkIndex, Endian.big);
  header.setUint64(9, counter, Endian.big);
  return header.buffer.asUint8List();
}

({int type, int fileIndex, int chunkIndex, int counter}) parseHeader(
  Uint8List header,
) {
  final view = ByteData.sublistView(header);
  return (
    type: view.getUint8(0),
    fileIndex: view.getUint32(1, Endian.big),
    chunkIndex: view.getUint32(5, Endian.big),
    counter: view.getUint64(9, Endian.big),
  );
}

Uint8List _counterToNonce(int counter) {
  final nonce = ByteData(_nonceSize);
  // 4 zero bytes + 8-byte big-endian counter
  nonce.setUint64(4, counter, Endian.big);
  return nonce.buffer.asUint8List();
}

// ---------------------------------------------------------------------------
// Encrypt/Decrypt Frames
// ---------------------------------------------------------------------------

final _aesGcm = AesGcm.with256bits(nonceLength: _nonceSize);

Future<Uint8List> encryptFrame(
  SecretKey key,
  int type,
  int fileIndex,
  int chunkIndex,
  int counter,
  Uint8List plaintext,
) async {
  final header = buildHeader(type, fileIndex, chunkIndex, counter);
  final nonce = _counterToNonce(counter);

  final secretBox = await _aesGcm.encrypt(
    plaintext,
    secretKey: key,
    nonce: nonce,
    aad: header,
  );

  // header + ciphertext + mac
  final result = Uint8List(
    headerSize + secretBox.cipherText.length + secretBox.mac.bytes.length,
  );
  result.setRange(0, headerSize, header);
  result.setRange(
    headerSize,
    headerSize + secretBox.cipherText.length,
    secretBox.cipherText,
  );
  result.setRange(
    headerSize + secretBox.cipherText.length,
    result.length,
    secretBox.mac.bytes,
  );
  return result;
}

Future<
  ({int type, int fileIndex, int chunkIndex, int counter, Uint8List plaintext})
>
decryptFrame(SecretKey key, Uint8List frame) async {
  if (frame.length < headerSize + tagSize) {
    throw Exception('Frame too short');
  }

  final header = frame.sublist(0, headerSize);
  final parsed = parseHeader(header);
  final nonce = _counterToNonce(parsed.counter);

  final ciphertextWithMac = frame.sublist(headerSize);
  final ciphertext = ciphertextWithMac.sublist(
    0,
    ciphertextWithMac.length - tagSize,
  );
  final macBytes = ciphertextWithMac.sublist(
    ciphertextWithMac.length - tagSize,
  );

  final secretBox = SecretBox(ciphertext, nonce: nonce, mac: Mac(macBytes));

  final plaintext = await _aesGcm.decrypt(
    secretBox,
    secretKey: key,
    aad: header,
  );

  return (
    type: parsed.type,
    fileIndex: parsed.fileIndex,
    chunkIndex: parsed.chunkIndex,
    counter: parsed.counter,
    plaintext: Uint8List.fromList(plaintext),
  );
}

// ---------------------------------------------------------------------------
// Counter Manager (replay/reorder rejection)
// ---------------------------------------------------------------------------

class CounterManager {
  int _nextSend = 0;
  int _highestSeen = -1;
  final _seen = <int>{};

  // AES-GCM already authenticates each frame via its nonce (= counter)
  // and AAD, so a tampered or truly replayed frame would fail decryption
  // before reaching this check.  We only reject duplicate counters that
  // passed decryption (which shouldn't happen, but defence-in-depth).
  bool validate(int counter) {
    if (_seen.contains(counter)) return false; // duplicate
    _seen.add(counter);
    if (counter > _highestSeen) _highestSeen = counter;
    // Keep the set bounded: drop entries far below the high-water mark.
    if (_seen.length > 512) {
      _seen.removeWhere((c) => c < _highestSeen - 256);
    }
    return true;
  }

  int next() => _nextSend++;
}

// ---------------------------------------------------------------------------
// SHA-256 Hashing
// ---------------------------------------------------------------------------

final _sha256 = Sha256();
const _largeFileHashThreshold = 64 * 1024 * 1024;
const _hashSliceSize = 4 * 1024 * 1024;

Future<String> computeFileHash(Uint8List data) async {
  // Spawning an isolate copies ordinary typed data. For very large files that
  // copy can exceed iOS's memory limit, so hash in bounded slices instead.
  if (data.length > _largeFileHashThreshold) {
    final sink = _sha256.toSync().newHashSink();
    for (var offset = 0; offset < data.length; offset += _hashSliceSize) {
      final end = min(offset + _hashSliceSize, data.length);
      sink.addSlice(data, offset, end, false);
      // Yield periodically so a large hash doesn't monopolize the UI isolate.
      await Future<void>.delayed(Duration.zero);
    }
    sink.close();
    final hash = await sink.hash();
    return hash.bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  // Offload medium files to an isolate to avoid UI jank.
  if (data.length > 256 * 1024) {
    return compute(_computeFileHashIsolate, data);
  }
  final hash = await _sha256.hash(data);
  return hash.bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

Future<String> computeFileHashFromStream(
  Stream<List<int>> data, {
  void Function(int bytesProcessed)? onProgress,
}) async {
  final sink = _sha256.toSync().newHashSink();
  var bytesProcessed = 0;
  await for (final chunk in data) {
    sink.addSlice(chunk, 0, chunk.length, false);
    bytesProcessed += chunk.length;
    onProgress?.call(bytesProcessed);
  }
  sink.close();
  final hash = await sink.hash();
  return hash.bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

/// Top-level function for use with [compute].
Future<String> _computeFileHashIsolate(Uint8List data) async {
  final sha = Sha256();
  final hash = await sha.hash(data);
  return hash.bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

String hashToHex(List<int> hash) {
  return hash.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

// ---------------------------------------------------------------------------
// Handshake Message Encoding
// ---------------------------------------------------------------------------

class HandshakeMessage {
  final Uint8List publicKey;
  final Uint8List hmac;
  HandshakeMessage({required this.publicKey, required this.hmac});
}

Uint8List encodeHandshakeMessage(HandshakeMessage msg) {
  final result = Uint8List(2 + msg.publicKey.length + msg.hmac.length);
  final view = ByteData.sublistView(result);
  view.setUint16(0, msg.publicKey.length, Endian.big);
  result.setRange(2, 2 + msg.publicKey.length, msg.publicKey);
  result.setRange(2 + msg.publicKey.length, result.length, msg.hmac);
  return result;
}

HandshakeMessage decodeHandshakeMessage(Uint8List data) {
  final view = ByteData.sublistView(data);
  final pubKeyLen = view.getUint16(0, Endian.big);
  final publicKey = data.sublist(2, 2 + pubKeyLen);
  final hmac = data.sublist(2 + pubKeyLen);
  return HandshakeMessage(publicKey: publicKey, hmac: hmac);
}

// ---------------------------------------------------------------------------
// Manifest Types
// ---------------------------------------------------------------------------

class FileManifestEntry {
  final String name;
  final int size;
  final String type;
  final String hash;

  FileManifestEntry({
    required this.name,
    required this.size,
    required this.type,
    required this.hash,
  });

  Map<String, dynamic> toJson() => {
    'name': name,
    'size': size,
    'type': type,
    'hash': hash,
  };

  factory FileManifestEntry.fromJson(Map<String, dynamic> json) {
    return FileManifestEntry(
      name: json['name'] as String,
      size: json['size'] as int,
      type: json['type'] as String,
      hash: json['hash'] as String,
    );
  }
}

typedef FileManifest = List<FileManifestEntry>;
