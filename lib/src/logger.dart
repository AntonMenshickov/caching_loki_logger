import 'dart:async';

import 'package:loki_logger/src/log_event.dart';
import 'package:loki_logger/src/log_filter.dart';
import 'package:loki_logger/src/log_level.dart';
import 'package:loki_logger/src/log_output.dart';
import 'package:loki_logger/src/log_printer.dart';
import 'package:loki_logger/src/loki_client.dart';
import 'package:loki_logger/src/loki_config.dart';

/// Main logger class that brings together filter, printer, and output
class LokiLogger {
  /// Global logger level
  static Level level = Level.info;

  /// The log filter
  final LogFilter filter;

  /// The log printer
  final LogPrinter printer;

  /// The log output
  final LogOutput output;

  /// The logger name
  final String? name;

  /// Label identifying the source attached to local output and Loki metadata.
  final String? isolateLabel;

  /// Configuration for the logger to connect to Loki Server
  /// If set, the logger will send log events to Loki Server
  final LokiConfig? config;

  bool _initialized = false;
  Future<void>? _initialization;

  /// Loki client to send log events to Loki Server
  final LokiClient? _lokiClient;

  /// Creates a new logger instance.
  LokiLogger({
    this.name,
    this.isolateLabel,
    this.config,
    LogFilter? filter,
    LogPrinter? printer,
    LogOutput? output,
  })  : filter = filter ?? LevelFilter(level),
        printer = printer ?? PrettyPrinter(),
        _lokiClient = config == null ? null : LokiClient(config: config),
        output = output ?? ConsoleOutput(),
        super();

  Future<void> init() {
    final pendingInitialization = _initialization;
    if (pendingInitialization != null) return pendingInitialization;
    if (_initialized) return Future<void>.value();

    late final Future<void> initialization;
    if (config == null) {
      initialization = Future<void>.value();
    } else {
      initialization = _lokiClient!.init();
    }

    late final Future<void> trackedInitialization;
    trackedInitialization = initialization.then<void>(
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

  /// Log a trace message
  void t(
    String message, [
    Object? error,
    StackTrace? stackTrace,
    Map<String, String>? customLabels,
    Map<String, String>? metadata,
  ]) {
    log(Level.trace, message, error, stackTrace, customLabels, metadata);
  }

  /// Log a debug message
  void d(
    String message, [
    Object? error,
    StackTrace? stackTrace,
    Map<String, String>? customLabels,
    Map<String, String>? metadata,
  ]) {
    log(Level.debug, message, error, stackTrace, customLabels, metadata);
  }

  /// Log an info message
  void i(
    String message, [
    Object? error,
    StackTrace? stackTrace,
    Map<String, String>? customLabels,
    Map<String, String>? metadata,
  ]) {
    log(Level.info, message, error, stackTrace, customLabels, metadata);
  }

  /// Log a warning message
  void w(
    String message, [
    Object? error,
    StackTrace? stackTrace,
    Map<String, String>? customLabels,
    Map<String, String>? metadata,
  ]) {
    log(Level.warning, message, error, stackTrace, customLabels, metadata);
  }

  /// Log an error message
  void e(
    String message, [
    Object? error,
    StackTrace? stackTrace,
    Map<String, String>? customLabels,
    Map<String, String>? metadata,
  ]) {
    log(Level.error, message, error, stackTrace, customLabels, metadata);
  }

  /// Log a fatal message
  void f(
    String message, [
    Object? error,
    StackTrace? stackTrace,
    Map<String, String>? customLabels,
    Map<String, String>? metadata,
  ]) {
    log(Level.fatal, message, error, stackTrace, customLabels, metadata);
  }

  /// Log a message at the specified level
  void log(
    Level level,
    String message, [
    Object? error,
    StackTrace? stackTrace,
    Map<String, String>? customLabels,
    Map<String, String>? metadata,
  ]) {
    if (config != null && !_initialized) {
      throw StateError(
        'Call await logger.init() before logging in single-threaded mode.',
      );
    }

    final event = LogEvent(
      level: level,
      message: message,
      error: error,
      stackTrace: stackTrace,
      loggerName: name,
      isolateLabel: isolateLabel,
      customLabels: customLabels,
      metadata: metadata,
    );
    if (filter.shouldLog(event)) {
      List<String> lines = printer.log(event);
      output.output(lines);
    }

    if (_lokiClient != null) {
      _lokiClient.log(
        level: level,
        message: message,
        error: error,
        stackTrace: stackTrace,
        time: event.time,
        loggerName: name,
        customLabels: event.customLabels,
        metadata: event.metadata == null && isolateLabel == null
            ? null
            : <String, String>{
                ...?event.metadata,
                if (isolateLabel != null) 'isolate': isolateLabel!,
              },
      );
    }
  }

  /// Adds labels to the logger
  ///
  /// These labels will be included in all subsequent log messages sent to Loki.
  /// Labels can be used to add contextual information like user IDs, session IDs, etc.
  ///
  /// Example:
  /// ```dart
  /// logger.addLabels({
  ///   'user_id': '12345',
  ///   'session_id': 'abc-def-ghi',
  /// });
  /// ```
  void addLabels(Map<String, String> labels) {
    _lokiClient?.addLabels(labels);
  }

  /// Removes a specific label from the logger
  ///
  /// The removed label will no longer be included in subsequent log messages.
  ///
  /// Example:
  /// ```dart
  /// logger.removeLabel('user_id');
  /// ```
  void removeLabel(String key) {
    _lokiClient?.removeLabel(key);
  }

  /// Removes all labels from the logger
  ///
  /// This clears all labels that were added via [addLabels] or in the config.
  /// Subsequent log messages will only include labels specified in [customLabels] parameter.
  ///
  /// Example:
  /// ```dart
  /// logger.resetLabels();
  /// ```
  void resetLabels() {
    _lokiClient?.resetLabels();
  }

  /// Adds or updates structured metadata on all subsequent logs sent to Loki.
  void addMetadata(Map<String, String> metadata) {
    _lokiClient?.addMetadata(metadata);
  }

  /// Removes a specific metadata field from subsequent logs.
  void removeMetadata(String key) {
    _lokiClient?.removeMetadata(key);
  }

  /// Removes all configured and runtime metadata from subsequent logs.
  void resetMetadata() {
    _lokiClient?.resetMetadata();
  }

  /// Flushes queued logs, throwing if the client reports an error.
  Future<void> flush([int? count]) async {
    final result = await _sendLokiRequest({
      'type': 'flush',
      'count': count,
    });
    if (result != null) {
      throw StateError('Failed to flush Loki logs: $result');
    }
  }

  /// Writes buffered logs to the local cache without sending them.
  Future<void> flushMemoryBuffer() async {
    await _sendLokiRequest({'type': 'flushMemoryBuffer'});
  }

  Future<void> setAutoFlush({required bool autoFlush}) async {
    await _sendLokiRequest({
      'type': 'setAutoFlush',
      'autoFlush': autoFlush,
    });
  }

  Future<Object?> _sendLokiRequest(Map<String, Object?> message) async {
    final initialization = _initialization;
    if (initialization != null) await initialization;

    final client = _lokiClient;
    if (client == null) {
      throw StateError('Loki is not configured.');
    }
    if (message['type'] == 'flush') {
      return client.flush(message['count'] as int?);
    }
    if (message['type'] == 'setAutoFlush') {
      await client.setAutoFlush(autoFlush: message['autoFlush'] as bool);
      return null;
    }
    await client.flushMemoryBuffer();
    return null;
  }

  /// Waits for the Loki client to flush and close.
  Future<void> close() async {
    final initialization = _initialization;
    if (initialization != null) await initialization;
    if (!_initialized) return;
    await _lokiClient?.close();
    _initialized = false;
  }

  /// Disposes resources used by this logger
  ///
  /// This should be called when the logger is no longer needed
  /// to free up resources and prevent memory leaks.
  Future<void> dispose() async {
    await _lokiClient?.dispose();
    _initialized = false;
  }
}
