import 'history_service.dart';
import 'recycle_bin_service.dart';
import 'vault_service.dart';

class RecycleBinMaintenance {
  static Future<void> purgeHistory() => RecycleBinService.purgeExpired(
    RecycleBinScope.history,
    (id) async {
      final records = await HistoryService.getHistory();
      if (records.any((r) => r.id == id)) await HistoryService.deleteRecord(id);
    },
  );

  static Future<void> purgeVault() =>
      RecycleBinService.purgeExpired(RecycleBinScope.vault, (id) async {
        final items = await VaultService.getItems();
        final itemId = int.tryParse(id);
        if (itemId != null && items.any((item) => item.id == itemId)) {
          await VaultService.deleteItem(itemId);
        }
      });
}
