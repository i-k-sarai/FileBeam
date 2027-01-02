import 'package:material_ui/material_ui.dart';

import '../transfer.dart';
import 'filebeam_design.dart';

class TransferProgressFile {
  final String name;
  final int size;

  const TransferProgressFile({required this.name, required this.size});
}

class TransferProgressPanel extends StatelessWidget {
  final String title;
  final double progress;
  final int totalBytesTransferred;
  final int totalBytes;
  final double speedBps;
  final double etaSeconds;
  final String currentFileName;
  final int currentFileBytes;
  final int currentFileSize;
  final int currentFileIndex;
  final List<TransferProgressFile> files;

  const TransferProgressPanel({
    super.key,
    required this.title,
    required this.progress,
    required this.totalBytesTransferred,
    required this.totalBytes,
    required this.speedBps,
    required this.etaSeconds,
    required this.currentFileName,
    required this.currentFileBytes,
    required this.currentFileSize,
    required this.currentFileIndex,
    required this.files,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final pct = (progress * 100).clamp(0, 100).round();
    final filePct = currentFileSize > 0
        ? (currentFileBytes / currentFileSize).clamp(0.0, 1.0)
        : 0.0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FileBeamSummary(
          title: title,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8,
            children: [
              Text(
                '$pct%',
                style: Theme.of(context).textTheme.headlineLarge
                    ?.copyWith(fontWeight: FontWeight.w700),
              ),
              LinearProgressIndicator(
                value: progress.clamp(0.0, 1.0),
                minHeight: 7,
                borderRadius: BorderRadius.circular(6),
                backgroundColor: cs.tertiaryContainer,
                color: cs.tertiary,
              ),
              Text(
                '${formatBytes(totalBytesTransferred)} of ${formatBytes(totalBytes)}',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        Card(
          margin: EdgeInsets.zero,
          color: cs.surfaceContainerLow,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.insert_drive_file_outlined, color: cs.primary),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        currentFileName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                    ),
                    Text(
                      'File ${currentFileIndex + 1} of ${files.length}',
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                LinearProgressIndicator(
                  value: filePct,
                  minHeight: 4,
                  color: cs.tertiary,
                  backgroundColor: cs.tertiaryContainer,
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '${formatBytes(currentFileBytes)} of ${formatBytes(currentFileSize)}',
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                    Text(
                      formatSpeed(speedBps),
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.tertiary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Text(
                      formatEta(etaSeconds),
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        if (files.length > 1)
          Card(
            margin: const EdgeInsets.only(top: 8),
            child: Theme(
              data: Theme.of(context).copyWith(
                splashFactory: NoSplash.splashFactory,
                splashColor: Colors.transparent,
                highlightColor: Colors.transparent,
              ),
              child: ExpansionTile(
                tilePadding: const EdgeInsets.symmetric(horizontal: 12),
                childrenPadding: const EdgeInsets.only(bottom: 6),
                shape: const Border(),
                collapsedShape: const Border(),
                title: Text('All files · ${files.length}'),
                children: [
                  for (var i = 0; i < files.length; i++)
                    ListTile(
                      dense: true,
                      leading: Icon(
                        i < currentFileIndex
                            ? Icons.check_circle_outline
                            : i == currentFileIndex
                            ? Icons.sync_rounded
                            : Icons.circle_outlined,
                        color: i <= currentFileIndex
                            ? cs.primary
                            : cs.onSurfaceVariant,
                        size: 19,
                      ),
                      title: Text(
                        files[i].name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: Text(
                        formatBytes(files[i].size),
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}
