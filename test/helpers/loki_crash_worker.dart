import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:loki_logger/loki_logger.dart';

Future<void> main(List<String> arguments) async {
  final mode = arguments[0];
  final host = arguments[1];
  final storagePath = arguments[2];
  final messages = arguments.sublist(3);
  final logger = LokiLogger(
    multiThreaded: true,
    filter: LevelFilter(Level.nothing),
    output: _NoopOutput(),
    config: LokiConfig(
      host: host,
      batchQueueOptions: ReliableBatchQueueOptions(
        storagePath: storagePath,
        batchSize: 100,
        maxStoredRecords: 100,
        autoFlush: false,
        flushInterval: const Duration(hours: 1),
      ),
    ),
  );

  await logger.init();
  try {
    if (mode == 'persist') {
      await _submitFromProducer(logger.sendPort!, messages);
      stdout.writeln('PERSISTED');
      await stdout.flush();
      await stdin.first;
    } else if (mode == 'send') {
      await _submitFromProducer(logger.sendPort!, messages);
      stdout.writeln('PERSISTED');
      await stdout.flush();
      await logger.flush();
      stdout.writeln('SENT');
      await stdout.flush();
    } else if (mode == 'recover') {
      await logger.flush();
      stdout.writeln('RECOVERED');
      await stdout.flush();
    } else {
      throw ArgumentError.value(mode, 'mode', 'Unknown worker mode');
    }
  } finally {
    await logger.close();
  }
}

Future<void> _submitFromProducer(
  SendPort loggerPort,
  List<String> messages,
) async {
  final donePort = ReceivePort();
  try {
    await Isolate.spawn<List<Object?>>(
      _producerEntry,
      [loggerPort, donePort.sendPort, messages],
    );
    final result = Map<String, Object?>.from(
      await donePort.first.timeout(const Duration(seconds: 10)) as Map,
    );
    if (result['ok'] != true) {
      throw StateError('Producer failed: ${result['error']}');
    }
  } finally {
    donePort.close();
  }
}

void _producerEntry(List<Object?> arguments) {
  unawaited(_runProducer(arguments));
}

Future<void> _runProducer(List<Object?> arguments) async {
  final loggerPort = arguments[0] as SendPort;
  final donePort = arguments[1] as SendPort;
  final messages = (arguments[2] as List).cast<String>();
  final logger = LokiLogger.connect(
    loggerPort,
    filter: LevelFilter(Level.nothing),
    output: _NoopOutput(),
  );

  try {
    for (final message in messages) {
      logger.i(message);
    }
    await logger.flushMemoryBuffer();
    donePort.send({'ok': true});
  } catch (error, stackTrace) {
    donePort.send({
      'ok': false,
      'error': error.toString(),
      'stackTrace': stackTrace.toString(),
    });
  }
}

class _NoopOutput extends LogOutput {
  @override
  void output(List<String> lines) {}
}
