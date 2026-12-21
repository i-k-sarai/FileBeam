import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:p2p_file_transfer/crypto.dart';
import 'package:p2p_file_transfer/transfer.dart';

class _MemoryTransport implements Transport {
  final frames = <Uint8List>[];

  @override
  Future<void> send(Uint8List data) async => frames.add(data);

  @override
  int get bufferedAmount => 0;

  @override
  set bufferedAmountLowThreshold(int value) {}

  @override
  void onBufferedAmountLow(void Function() callback) {}
}

void main() {
  test(
    'receiver confirms only after files are saved and sender confirms',
    () async {
      final senderKey = SecretKey(List<int>.filled(32, 1));
      final receiverKey = SecretKey(List<int>.filled(32, 2));
      final keys = DerivedKeys(
        senderKey: senderKey,
        receiverKey: receiverKey,
        verificationCode: '123456',
      );
      final transport = _MemoryTransport();
      final receiver = FileReceiver(transport: transport, keys: keys);
      final fileData = Uint8List.fromList([1, 2, 3, 4]);
      final hash = await computeFileHash(fileData);
      var persisted = false;
      var awaitingSender = false;
      var verified = false;

      receiver.onCompleteCb = (_) async {
        persisted = true;
      };
      receiver.onAwaitingConfirmationCb = () => awaitingSender = true;
      receiver.onVerifiedCb = (_) => verified = true;

      final manifest = FileManifestEntry(
        name: 'sample.bin',
        size: fileData.length,
        type: 'bin',
        hash: hash,
      );
      await receiver.handleMessage(
        await encryptFrame(
          senderKey,
          FrameType.manifest,
          0,
          0,
          0,
          Uint8List.fromList(utf8.encode(jsonEncode([manifest.toJson()]))),
        ),
      );
      await receiver.handleMessage(
        await encryptFrame(senderKey, FrameType.fileChunk, 0, 0, 1, fileData),
      );
      await receiver.handleMessage(
        await encryptFrame(senderKey, FrameType.done, 0, 0, 2, Uint8List(0)),
      );

      expect(persisted, isTrue);
      expect(awaitingSender, isTrue);
      expect(verified, isFalse);
      expect(transport.frames, hasLength(1));
      expect(
        (await decryptFrame(receiverKey, transport.frames.single)).type,
        FrameType.transferComplete,
      );

      await receiver.handleMessage(
        await encryptFrame(
          senderKey,
          FrameType.transferCompleteConfirm,
          0,
          0,
          3,
          Uint8List(0),
        ),
      );

      expect(verified, isTrue);
    },
  );

  test('receiver reports a verification failure to the sender', () async {
    final senderKey = SecretKey(List<int>.filled(32, 3));
    final receiverKey = SecretKey(List<int>.filled(32, 4));
    final transport = _MemoryTransport();
    final receiver = FileReceiver(
      transport: transport,
      keys: DerivedKeys(
        senderKey: senderKey,
        receiverKey: receiverKey,
        verificationCode: '123456',
      ),
    );
    final fileData = Uint8List.fromList([9, 8, 7]);
    final manifest = FileManifestEntry(
      name: 'sample.bin',
      size: fileData.length,
      type: 'bin',
      hash: 'incorrect-hash',
    );

    await receiver.handleMessage(
      await encryptFrame(
        senderKey,
        FrameType.manifest,
        0,
        0,
        0,
        Uint8List.fromList(utf8.encode(jsonEncode([manifest.toJson()]))),
      ),
    );
    await receiver.handleMessage(
      await encryptFrame(senderKey, FrameType.fileChunk, 0, 0, 1, fileData),
    );
    await receiver.handleMessage(
      await encryptFrame(senderKey, FrameType.done, 0, 0, 2, Uint8List(0)),
    );

    final result = await decryptFrame(receiverKey, transport.frames.single);
    expect(result.type, FrameType.transferFailed);
    expect(String.fromCharCodes(result.plaintext).toLowerCase(), contains('verification'));
  });
}
