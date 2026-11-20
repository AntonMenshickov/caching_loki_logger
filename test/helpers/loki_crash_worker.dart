import 'dart:io';

import 'package:loki_logger/loki_logger.dart';

Future<void> main(List<String> arguments) async {
  final mode = arguments[0];
  final host = arguments[1];
  final storagePath = arguments[2];
  final messages = arguments.sublist(3);
  final logger = LokiLogger(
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
      for (final message in messages) {
        logger.i(message);
      }
      await logger.flushMemoryBuffer();
      stdout.writeln('PERSISTED');
      await stdout.flush();
      await stdin.first;
    } else if (mode == 'send') {
      for (final message in messages) {
        logger.i(message);
      }
      await logger.flushMemoryBuffer();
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

class _NoopOutput extends LogOutput {
  @override
  void output(List<String> lines) {}
}
