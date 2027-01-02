import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:p2p_file_transfer/services/vault_database.dart';
import 'package:p2p_file_transfer/services/vault_crypto.dart';
import 'package:p2p_file_transfer/services/vault_paths.dart';
import 'package:p2p_file_transfer/services/vault_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('plugins.flutter.io/path_provider');
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('filebeam-vault-test-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          channel,
          (call) async => switch (call.method) {
            'getApplicationDocumentsDirectory' => '${root.path}/Documents',
            'getApplicationSupportDirectory' => '${root.path}/Support',
            'getTemporaryDirectory' => '${root.path}/Cache',
            _ => throw MissingPluginException(call.method),
          },
        );
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await root.delete(recursive: true);
  });

  test('an unavailable Vault key is never replaced while opening old files', () async {
    FlutterSecureStorage.setMockInitialValues({});
    await expectLater(VaultCrypto.decrypt(Uint8List(28)), throwsStateError);
    await expectLater(
      VaultCrypto.encrypt(Uint8List(16), createIfMissing: false),
      throwsStateError,
    );
    expect(await const FlutterSecureStorage().readAll(), isEmpty);
  });

  test(
    'legacy Vault migration moves files and preserves unrelated Documents',
    () async {
      final legacy = await Directory('${root.path}/Documents/.vault')
          .create(recursive: true);
      await File('${legacy.path}/vault.db').writeAsString('metadata');
      await File('${legacy.path}/old.enc').writeAsBytes([9, 8, 7]);
      await File('${legacy.path}/old.enc.preview').writeAsBytes([3, 2, 1]);
      final unrelated = await File('${legacy.parent.path}/keep.txt')
          .writeAsString('keep');

      final target = await VaultPaths.prepareDirectory();
      expect(target.path, '${root.path}/Support/.vault');
      expect(await legacy.exists(), isFalse);
      expect(await unrelated.readAsString(), 'keep');
      expect(await File('${target.path}/vault.db').readAsString(), 'metadata');
      expect(await File('${target.path}/old.enc').readAsBytes(), [9, 8, 7]);
      expect(await File('${target.path}/old.enc.preview').readAsBytes(), [
        3,
        2,
        1,
      ]);
      expect((await VaultPaths.prepareDirectory()).path, target.path);
    },
  );

  test(
    'Vault imports encrypt files and clean only app-owned readable copies',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      addTearDown(() => VaultDatabase.instance.close());
      final picker = await Directory('${root.path}/Cache').create();
      final source = await File('${picker.path}/private.txt')
          .writeAsString('private text');
      final item = (await VaultService.importFile(
        fileName: '../private.txt',
        sourcePath: source.path,
      ))!;

      expect(item.vaultPath, startsWith('${root.path}/Support/.vault/'));
      expect(item.vaultPath, isNot(contains('private.txt')));
      expect(await source.exists(), isFalse);
      expect(
        await File(item.vaultPath).readAsBytes(),
        isNot('private text'.codeUnits),
      );

      final copy = (await VaultService.decryptToTemp(item))!;
      expect(copy, startsWith('${picker.path}/.vault_tmp/open-'));
      expect(VaultPaths.isVaultPath(copy), isTrue);
      expect(await File(copy).readAsString(), 'private text');
      await VaultService.cleanupTempFile(copy);
      expect(await File(copy).exists(), isFalse);

      final secondCopy = (await VaultService.decryptToTemp(item))!;
      final approvedShare = (await VaultService.decryptToTemp(
        item,
        forSharing: true,
      ))!;
      final history = await File('${picker.path}/unrelated-transfer.txt')
          .writeAsString('keep');
      await VaultService.cleanupPreviewsOnLock();
      expect(await File(secondCopy).exists(), isFalse);
      expect(await File(approvedShare).readAsString(), 'private text');
      expect(await history.readAsString(), 'keep');

      await VaultService.cleanupAllTempFiles();
      expect(await File(approvedShare).exists(), isFalse);
      expect(await history.readAsString(), 'keep');
      expect(await File(secondCopy).exists(), isFalse);
      expect(await File(item.vaultPath).exists(), isTrue);
    },
  );
}
