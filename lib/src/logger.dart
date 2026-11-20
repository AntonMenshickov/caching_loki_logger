import 'dart:async';
import 'dart:isolate';

import 'package:loki_logger/src/log_event.dart';
import 'package:loki_logger/src/log_filter.dart';
import 'package:loki_logger/src/log_level.dart';
import 'package:loki_logger/src/log_output.dart';
import 'package:loki_logger/src/log_printer.dart';
import 'package:loki_logger/src/isolate_logger_connection.dart';
import 'package:loki_logger/src/isolate_name_server.dart';
import 'package:loki_logger/src/loki_client.dart';
import 'package:loki_logger/src/loki_config.dart';

/// Main logger class that brings together filter, printer, and output
class LokiLogger {
  static const _maxNameServerInitializationAttempts = 3;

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

  /// Value added to the Loki `isolate` metadata for logs from this facade.
  final String? isolateLabel;

  /// Configuration for the logger to connect to Loki Server
  /// If set, the logger will send log events to Loki Server
  final LokiConfig? config;

  /// Whether Loki network operations should run in a dedicated isolate.
  ///
  /// Call [init] before logging when this option is enabled.
  final bool multiThreaded;

  /// Registry used to discover a logger isolate from other isolates.
  final LokiIsolateNameServer? isolateNameServer;

  /// Name used to register and find the shared logger isolate.
  final String isolateName;

  SendPort? _connectedSendPort;
  bool _ownsIsolate = false;
  bool _initialized = false;
  IsolateLoggerConnection? _isolateConnection;
  ReceivePort? _registrationPort;
  Future<void>? _initialization;
  final List<Map<String, Object?>> _pendingIsolateMessages = [];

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
    this.multiThreaded = false,
    this.isolateNameServer,
    this.isolateName = 'loki_logger',
  })  : filter = filter ?? LevelFilter(level),
        printer = printer ?? PrettyPrinter(),
        _lokiClient = config != null && !multiThreaded
            ? LokiClient(config: config)
            : null,
        output = output ?? ConsoleOutput(),
        _connectedSendPort = null;

  /// Creates a logger facade that sends Loki operations to an existing logger
  /// isolate. The [sendPort] must be obtained from a logger whose
  /// [multiThreaded] mode has been initialized.
  LokiLogger.connect(
    SendPort sendPort, {
    this.name,
    this.isolateLabel,
    LogFilter? filter,
    LogPrinter? printer,
    LogOutput? output,
    this.isolateNameServer,
    this.isolateName = 'loki_logger',
  })  : config = null,
        multiThreaded = true,
        filter = filter ?? LevelFilter(level),
        printer = printer ?? PrettyPrinter(),
        output = output ?? ConsoleOutput(),
        _lokiClient = null,
        _connectedSendPort = sendPort;

  /// The port that other isolates in the same isolate group can use to connect
  /// to this logger after [init] completes.
  SendPort? get sendPort => _connectedSendPort ?? _isolateConnection?.sendPort;

  Future<void> init() {
    final pendingInitialization = _initialization;
    if (pendingInitialization != null) return pendingInitialization;
    if (_initialized) return Future<void>.value();

    late final Future<void> initialization;
    if (_connectedSendPort != null || config == null) {
      initialization = Future<void>.value();
    } else if (!multiThreaded) {
      initialization = _lokiClient!.init();
    } else {
      initialization = _initializeIsolate();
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

  Future<void> _initializeIsolate() async {
    final server = isolateNameServer;
    if (server != null) {
      for (var attempt = 0;
          attempt < _maxNameServerInitializationAttempts;
          attempt++) {
        final existingPort = server.lookupPortByName(isolateName);
        if (existingPort != null) {
          final isAlive = await IsolateLoggerConnection.ping(existingPort);
          if (isAlive) {
            _connectedSendPort = existingPort;
            _flushPendingMessages();
            return;
          }
          server.removePortNameMappingIfMatches(isolateName, existingPort);
        }

        final registrationPort = ReceivePort();
        if (!server.registerPortWithName(
          registrationPort.sendPort,
          isolateName,
        )) {
          registrationPort.close();
          continue;
        }

        _ownsIsolate = true;
        _registrationPort = registrationPort;
        _connectedSendPort = registrationPort.sendPort;
        final messagesBeforeSpawn = <Map<String, Object?>>[];
        final pendingPings = <SendPort>[];
        var registrationReady = false;
        registrationPort.listen((dynamic rawMessage) {
          final message = Map<String, Object?>.from(rawMessage as Map);
          if (message['type'] == 'ping') {
            final replyTo = message['replyTo'] as SendPort?;
            if (replyTo != null && !registrationReady) {
              pendingPings.add(replyTo);
            } else if (registrationReady) {
              replyTo?.send({
                'ok': true,
                'result': 'pong',
              });
            }
            return;
          }
          final connection = _isolateConnection;
          if (connection == null) {
            messagesBeforeSpawn.add(message);
          } else {
            connection.send(message);
          }
        });

        try {
          final connection = await IsolateLoggerConnection.spawn();
          _isolateConnection = connection;
          await connection.initialize(config!);
          for (final message in messagesBeforeSpawn) {
            connection.send(message);
          }
          registrationReady = true;
          for (final replyTo in pendingPings) {
            replyTo.send({
              'ok': true,
              'result': 'pong',
            });
          }
          pendingPings.clear();
          _flushPendingMessages();
          return;
        } catch (_) {
          _cleanupRegistration();
          _isolateConnection?.terminate();
          _isolateConnection = null;
          _ownsIsolate = false;
          rethrow;
        }
      }

      throw StateError(
        'Failed to establish logger isolate "$isolateName" after '
        '$_maxNameServerInitializationAttempts attempts.',
      );
    }

    _ownsIsolate = true;
    try {
      final connection = await IsolateLoggerConnection.spawn();
      _isolateConnection = connection;
      _connectedSendPort = connection.sendPort;
      await connection.initialize(config!);
      _flushPendingMessages();
    } catch (_) {
      _isolateConnection?.terminate();
      _isolateConnection = null;
      _connectedSendPort = null;
      _ownsIsolate = false;
      rethrow;
    }
  }

  void _cleanupRegistration() {
    _registrationPort?.close();
    _registrationPort = null;
    final server = isolateNameServer;
    final port = _connectedSendPort;
    if (server != null && port != null) {
      server.removePortNameMappingIfMatches(isolateName, port);
    }
    _connectedSendPort = null;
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
    if (config != null && !multiThreaded && !_initialized) {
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
    final lokiMetadata = event.metadata == null && isolateLabel == null
        ? null
        : <String, String>{
            ...?event.metadata,
            if (isolateLabel != null) 'isolate': isolateLabel!,
          };
    if (filter.shouldLog(event)) {
      List<String> lines = printer.log(event);
      output.output(lines);
    }

    if (multiThreaded && config != null) {
      final port = sendPort;
      if (port == null) {
        throw StateError(
          'Call await logger.init() before logging in multi-threaded mode.',
        );
      }
      final logMessage = <String, Object?>{
        'type': 'log',
        'level': level.value,
        'message': message,
        'error': error?.toString(),
        'stackTrace': stackTrace?.toString(),
        'timeMicros': event.time.microsecondsSinceEpoch,
        'loggerName': name,
        'customLabels': event.customLabels,
        'metadata': lokiMetadata,
      };
      _sendIsolateMessage(logMessage);
    } else if (_connectedSendPort != null) {
      _connectedSendPort?.send({
        'type': 'log',
        'level': level.value,
        'message': message,
        'error': error?.toString(),
        'stackTrace': stackTrace?.toString(),
        'timeMicros': event.time.microsecondsSinceEpoch,
        'loggerName': name,
        'customLabels': event.customLabels,
        'metadata': lokiMetadata,
      });
    } else if (_lokiClient != null) {
      _lokiClient.log(
        level: level,
        message: message,
        error: error,
        stackTrace: stackTrace,
        time: event.time,
        loggerName: name,
        customLabels: event.customLabels,
        metadata: lokiMetadata,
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
    if (_connectedSendPort != null) {
      _connectedSendPort?.send({'type': 'addLabels', 'labels': labels});
    } else if (multiThreaded && config != null) {
      _sendIsolateMessage({'type': 'addLabels', 'labels': labels});
    } else {
      _lokiClient?.addLabels(labels);
    }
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
    if (_connectedSendPort != null) {
      _connectedSendPort?.send({'type': 'removeLabel', 'key': key});
    } else if (multiThreaded && config != null) {
      _sendIsolateMessage({'type': 'removeLabel', 'key': key});
    } else {
      _lokiClient?.removeLabel(key);
    }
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
    if (_connectedSendPort != null) {
      _connectedSendPort?.send({'type': 'resetLabels'});
    } else if (multiThreaded && config != null) {
      _sendIsolateMessage({'type': 'resetLabels'});
    } else {
      _lokiClient?.resetLabels();
    }
  }

  /// Adds or updates structured metadata on all subsequent logs sent to Loki.
  void addMetadata(Map<String, String> metadata) {
    if (_connectedSendPort != null) {
      _connectedSendPort?.send({'type': 'addMetadata', 'metadata': metadata});
    } else if (multiThreaded && config != null) {
      _sendIsolateMessage({'type': 'addMetadata', 'metadata': metadata});
    } else {
      _lokiClient?.addMetadata(metadata);
    }
  }

  /// Removes a specific metadata field from subsequent logs.
  void removeMetadata(String key) {
    if (_connectedSendPort != null) {
      _connectedSendPort?.send({'type': 'removeMetadata', 'key': key});
    } else if (multiThreaded && config != null) {
      _sendIsolateMessage({'type': 'removeMetadata', 'key': key});
    } else {
      _lokiClient?.removeMetadata(key);
    }
  }

  /// Removes all configured and runtime metadata from subsequent logs.
  void resetMetadata() {
    if (_connectedSendPort != null) {
      _connectedSendPort?.send({'type': 'resetMetadata'});
    } else if (multiThreaded && config != null) {
      _sendIsolateMessage({'type': 'resetMetadata'});
    } else {
      _lokiClient?.resetMetadata();
    }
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

    if (multiThreaded) {
      final port = sendPort;
      if (port == null) {
        throw StateError(
          'Call await logger.init() before using Loki operations in '
          'multi-threaded mode.',
        );
      }
      return IsolateLoggerConnection.requestPort(port, message);
    }

    final client = _lokiClient;
    if (client == null) {
      throw StateError(
        'Loki is not configured or the logger isolate is not initialized.',
      );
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

  void _sendIsolateMessage(Map<String, Object?> message) {
    final port = sendPort;
    if (port == null) {
      _pendingIsolateMessages.add(message);
      return;
    }
    port.send(message);
  }

  void _flushPendingMessages() {
    final port = sendPort;
    if (port == null) return;
    for (final message in _pendingIsolateMessages) {
      port.send(message);
    }
    _pendingIsolateMessages.clear();
  }

  /// Waits for the logger isolate (or local Loki client) to flush and close.
  Future<void> close() async {
    final initialization = _initialization;
    if (initialization != null) await initialization;
    if (!_initialized) return;
    if (_ownsIsolate) {
      final connection = _isolateConnection;
      try {
        if (connection != null) await connection.close();
      } finally {
        _isolateConnection = null;
        _cleanupRegistration();
        _ownsIsolate = false;
        _initialization = null;
        _initialized = false;
      }
      return;
    }
    if (_connectedSendPort != null) return;
    await _lokiClient?.close();
    _initialized = false;
  }

  /// Disposes resources used by this logger
  ///
  /// This should be called when the logger is no longer needed
  /// to free up resources and prevent memory leaks.
  Future<void> dispose() async {
    if (_ownsIsolate) {
      await _closeAndReportErrors();
    } else if (_connectedSendPort == null && _isolateConnection == null) {
      await _lokiClient?.dispose();
    }
  }

  Future<void> _closeAndReportErrors() async {
    try {
      await close();
    } catch (error, stackTrace) {
      ConsoleOutput().output(
        PrettyPrinter().log(
          LogEvent(
            level: Level.error,
            message: 'Failed to close logger isolate: $error',
            stackTrace: stackTrace,
          ),
        ),
      );
    }
  }
}
