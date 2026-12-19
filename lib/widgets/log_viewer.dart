import 'package:material_ui/material_ui.dart';

import '../services/transfer_log.dart';

/// Shows a bottom sheet with timestamped transfer log entries.
void showTransferLog(BuildContext context, TransferLog log) {
  showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (ctx) {
      final cs = Theme.of(ctx).colorScheme;
      return DraggableScrollableSheet(
        initialChildSize: 0.55,
        minChildSize: 0.3,
        maxChildSize: 0.85,
        expand: false,
        builder: (ctx, scrollCtrl) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
                child: Row(
                  children: [
                    Icon(Icons.terminal_rounded, size: 20, color: cs.primary),
                    const SizedBox(width: 8),
                    Text(
                      'Transfer Log',
                      style: Theme.of(ctx).textTheme.titleMedium
                          ?.copyWith(fontWeight: FontWeight.w700),
                    ),
                    const Spacer(),
                    Text(
                      '${log.length} entries',
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurface.withValues(alpha: 0.4),
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: log.isEmpty
                    ? Center(
                        child: Text(
                          'No log entries yet.',
                          style: TextStyle(
                            color: cs.onSurface.withValues(alpha: 0.4),
                          ),
                        ),
                      )
                    : ListenableBuilder(
                        listenable: log,
                        builder: (ctx, _) => ListView.builder(
                          controller: scrollCtrl,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 8,
                          ),
                          itemCount: log.entries.length,
                          itemBuilder: (ctx, i) {
                            final e = log.entries[i];
                            return _LogRow(entry: e);
                          },
                        ),
                      ),
              ),
            ],
          );
        },
      );
    },
  );
}

class _LogRow extends StatelessWidget {
  final LogEntry entry;
  const _LogRow({required this.entry});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final color = switch (entry.level) {
      LogLevel.info => cs.onSurface.withValues(alpha: 0.6),
      LogLevel.warn => Colors.orange,
      LogLevel.error => cs.error,
    };
    final icon = switch (entry.level) {
      LogLevel.info => Icons.info_outline,
      LogLevel.warn => Icons.warning_amber_rounded,
      LogLevel.error => Icons.error_outline,
    };
    final ts =
        '${entry.time.hour.toString().padLeft(2, '0')}:${entry.time.minute.toString().padLeft(2, '0')}:${entry.time.second.toString().padLeft(2, '0')}';

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 14, color: color),
          const SizedBox(width: 6),
          Text(
            ts,
            style: TextStyle(
              fontSize: 11,
              fontFamily: 'monospace',
              color: cs.onSurface.withValues(alpha: 0.35),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              entry.message,
              style: TextStyle(fontSize: 12, color: color),
            ),
          ),
        ],
      ),
    );
  }
}
