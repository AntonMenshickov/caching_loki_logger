import 'package:loki_logger/src/log_level.dart';

/// Represents a log event with all relevant information
class LogEvent {
  final Level level;
  final DateTime time;
  final String message;
  final Object? error;
  final StackTrace? stackTrace;
  final String? loggerName;
  final String? isolateLabel;
  final Map<String, String>? customLabels;
  final Map<String, String>? metadata;

  LogEvent({
    required this.level,
    required this.message,
    this.error,
    this.stackTrace,
    DateTime? time,
    this.loggerName,
    this.isolateLabel,
    this.customLabels,
    this.metadata,
  }) : time = time ?? DateTime.now();

  /// Creates a formatted message including error and stack trace if present
  String get formattedMessage {
    final buffer = StringBuffer(message);
    if (error != null) {
      buffer.writeln('\nError: $error');
    }
    if (stackTrace != null) {
      buffer.writeln('\nStack Trace: $stackTrace');
    }
    return buffer.toString();
  }
}
