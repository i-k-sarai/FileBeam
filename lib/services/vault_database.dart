import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';

import 'vault_paths.dart';

part 'vault_database.g.dart';

// ─── Tables ───

class VaultItems extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get fileName => text()();
  IntColumn get fileSize => integer()();
  TextColumn get direction => text()(); // 'sent' or 'received'
  DateTimeColumn get originalTimestamp => dateTime()();
  DateTimeColumn get addedToVault => dateTime()();
  TextColumn get vaultPath => text()();
}

class VaultConfig extends Table {
  TextColumn get key => text()();
  TextColumn get value => text()();

  @override
  Set<Column> get primaryKey => {key};
}

// ─── Database ───

@DriftDatabase(tables: [VaultItems, VaultConfig])
class VaultDatabase extends _$VaultDatabase {
  VaultDatabase._(super.e);

  static VaultDatabase? _instance;
  static Future<void>? _initialization;

  /// Singleton accessor. Call [initialize] first.
  static VaultDatabase get instance {
    if (_instance == null) {
      throw StateError(
        'VaultDatabase not initialized. Call initialize() first.',
      );
    }
    return _instance!;
  }

  static bool get isInitialized => _instance != null;

  /// Open (or create) the vault database.
  static Future<void> initialize() async {
    if (_instance != null) return;
    final initialization = _initialization ??= _open();
    try {
      await initialization;
    } finally {
      if (identical(_initialization, initialization)) _initialization = null;
    }
  }

  static Future<void> _open() async {
    final directory = await VaultPaths.prepareDirectory();
    _instance = VaultDatabase._(
      NativeDatabase(File('${directory.path}/vault.db')),
    );
  }

  @override
  int get schemaVersion => 1;

  // ─── Vault items CRUD ───

  Future<List<VaultItem>> getAllItems() => (select(
    vaultItems,
  )..orderBy([(t) => OrderingTerm.desc(t.addedToVault)])).get();

  Future<int> insertItem(VaultItemsCompanion entry) =>
      into(vaultItems).insert(entry);

  Future<void> deleteItem(int itemId) =>
      (delete(vaultItems)..where((t) => t.id.equals(itemId))).go();

  Future<void> updateItemPath(int itemId, String path) =>
      (update(vaultItems)..where((t) => t.id.equals(itemId))).write(
        VaultItemsCompanion(vaultPath: Value(path)),
      );

  Future<void> deleteAllItems() => delete(vaultItems).go();

  // ─── Vault config (password hash + salt) ───

  Future<String?> getConfigValue(String configKey) async {
    final row = await (select(
      vaultConfig,
    )..where((t) => t.key.equals(configKey))).getSingleOrNull();
    return row?.value;
  }

  Future<void> setConfigValue(String configKey, String configValue) =>
      into(vaultConfig).insertOnConflictUpdate(
        VaultConfigCompanion(key: Value(configKey), value: Value(configValue)),
      );

  Future<void> deleteConfigValue(String configKey) =>
      (delete(vaultConfig)..where((t) => t.key.equals(configKey))).go();
}
