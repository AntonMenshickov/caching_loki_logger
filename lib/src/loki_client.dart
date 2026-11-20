import 'dart:async';

import 'package:loki_logger/src/loki_sender.dart';
import 'package:loki_logger/src/log_level.dart';
import 'package:loki_logger/src/model/event_message.dart';
import 'package:loki_logger/src/reliable_batch_queue.dart';

import 'loki_config.dart';

class LokiClient {
  /// Configuration for the logger to connect to Loki Server
  final LokiConfig config;

  late final ReliableBatchQueue _batchQueue;

  /// Map of labels to be added to each log
  final Map<String, String> _labels = {};
  final Map<String, String> _metadata = {};
  Future<void>? _initialization;
  bool _initialized = false;

  LokiClient({required this.config}) {
    _labels.addAll(config.labels ?? {});
    _metadata.addAll(config.metadata ?? {});
    _batchQueue = ReliableBatchQueue(
      config.batchQueueOptions,
      LokiSender(config: config),
    );
  }

  Future<void> init() {
    final pendingInitialization = _initialization;
    if (pendingInitialization != null) return pendingInitialization;
    if (_initialized) return Future<void>.value();

    late final Future<void> trackedInitialization;
    trackedInitialization = _batchQueue.init().then<void>(
      (_) {
        _initialized = true;
      },
      onError: (Object error, StackTrace stackTrace) {
        if (identical(_initialization, trackedInitialization)) {
          _initialization = null;
        }
        Error.throwWithStackTrace(error, stackTrace);
      },
    );
    _initialization = trackedInitialization;
    return trackedInitialization;
  }

  /// Logs a message to Loki
  ///
  /// [level] is the log level (info, warn, error, etc.)
  /// [message] is the log message
  /// [error] is an optional error object
  /// [stackTrace] is an optional stack trace
  /// [time] is an optional timestamp (current time used if not provided)
  /// [loggerName] is an optional logger name
  /// [customLabels] allows adding custom labels to this specific log
  /// [metadata] adds structured metadata to this specific log
  void log({
    required Level level,
    required String message,
    Object? error,
    StackTrace? stackTrace,
    DateTime? time,
    String? loggerName,
    Map<String, String>? customLabels,
    Map<String, String>? metadata,
  }) {
    _ensureInitialized();

    final logFilter = config.logFilter;
    if (logFilter != null && level < logFilter) return;

    final timestamp =
        config.replaceTimestamp ? DateTime.now() : (time ?? DateTime.now());
    final nanoseconds = timestamp.microsecondsSinceEpoch * 1000;

    // Combine message with error and stack trace if present
    String fullMessage = message;
    if (error != null) {
      fullMessage += '\nError: $error';
    }
    if (stackTrace != null) {
      fullMessage += '\nStack Trace: $stackTrace';
    }

    // Prepare log entry
    final entry = EventMessage(
      timestamp: nanoseconds,
      message: fullMessage,
      labels: _prepareLabels(level.toLokiLevel(), loggerName, customLabels),
      metadata: _prepareMetadata(metadata),
    );

    _batchQueue.addEvent(entry);
  }

  /// Prepares the labels for a log entry
  Map<String, String> _prepareLabels(
    String level,
    String? loggerName,
    Map<String, String>? customLabels,
  ) {
    final allLabels = <String, String>{'level': level};

    // Add logger name if provided
    if (loggerName != null) {
      allLabels['logger'] = loggerName;
    }

    // Add global labels
    if (_labels.isNotEmpty) {
      allLabels.addAll(_labels);
    }

    // Add custom labels for this log
    if (customLabels != null) {
      allLabels.addAll(customLabels);
    }

    return allLabels;
  }

  Map<String, String>? _prepareMetadata(Map<String, String>? customMetadata) {
    final allMetadata = <String, String>{..._metadata, ...?customMetadata};
    return allMetadata.isEmpty ? null : allMetadata;
  }

  /// Adds labels to the logger
  void addLabels(Map<String, String> labels) {
    _labels.addAll(labels);
  }

  /// Removes all labels from the logger
  void resetLabels() {
    _labels.clear();
  }

  /// Removes a specific label from the logger
  void removeLabel(String key) {
    _labels.remove(key);
  }

  /// Adds or updates structured metadata on subsequent log entries
  void addMetadata(Map<String, String> metadata) {
    _metadata.addAll(metadata);
  }

  /// Removes all structured metadata
  void resetMetadata() {
    _metadata.clear();
  }

  /// Removes a specific metadata field
  void removeMetadata(String key) {
    _metadata.remove(key);
  }

  ///on fail returns error. on success returns null
  Future<Object?> flush([int? count]) async {
    _ensureInitialized();
    return await _batchQueue.flush(count);
  }

  Future<void> flushMemoryBuffer() async {
    _ensureInitialized();
    await _batchQueue.saveMemoryBuffer();
  }

  Future<void> setAutoFlush({required bool autoFlush}) async {
    _ensureInitialized();
    await _batchQueue.setAutoFlush(autoFlush: autoFlush);
  }

  /// Disposes resources used by this logger
  Future<void> dispose() async {
    await _waitForInitialization();
    if (!_initialized) return;
    _labels.clear();
    _metadata.clear();
    await _batchQueue.close();
    _initialized = false;
  }

  /// Closes the underlying batch queue and its database.
  Future<void> close() async {
    await _waitForInitialization();
    if (!_initialized) return;
    _labels.clear();
    _metadata.clear();
    await _batchQueue.close();
    _initialized = false;
  }

  Future<void> _waitForInitialization() async {
    final initialization = _initialization;
    if (initialization != null) await initialization;
  }

  void _ensureInitialized() {
    if (!_initialized) {
      throw StateError(
        'Call await LokiClient.init() before using the Loki client.',
      );
    }
  }
}
