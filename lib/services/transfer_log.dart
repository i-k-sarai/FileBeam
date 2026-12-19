/// In-memory transfer log for debugging failed transfers.
///
/// Each transfer session gets its own list of timestamped entries.
/// The log viewer (bottom sheet) reads from here.
library;

import 'package:flutter/foundation.dart';

enum LogLevel { info, warn, error }

class LogEntry {
  final DateTime time;
  final LogLevel level;
  final String message;

  LogEntry({required this.level, required this.message})
      : time = DateTime.now();
}

class TransferLog extends ChangeNotifier {
  final List<LogEntry> _entries = [];

  List<LogEntry> get entries => List.unmodifiable(_entries);
  bool get isEmpty => _entries.isEmpty;
  int get length => _entries.length;

  void info(String message) => _add(LogLevel.info, message);
  void warn(String message) => _add(LogLevel.warn, message);
  void error(String message) => _add(LogLevel.error, message);

  void _add(LogLevel level, String message) {
    _entries.add(LogEntry(level: level, message: message));
    notifyListeners();
  }

  void clear() {
    _entries.clear();
    notifyListeners();
  }
}
