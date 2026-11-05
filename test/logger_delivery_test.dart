import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:loki_logger/loki_logger.dart';
import 'package:test/test.dart';

import 'support/fake_loki_server.dart';

void main() {
  group('LokiLogger delivery', () {
    test('single-isolate logging delivers all IDs across batches', () async {
      final server = await FakeLokiServer.start();
      final tempDirectory = await Directory.systemTemp.createTemp(
        'loki_single_delivery_',
      );
      const producerCount = 4;
      const messagesPerProducer = 11;
      const batchSize = 13;
      final expectedMessages = {
        for (var producer = 0; producer < producerCount; producer++)
          for (var index = 0; index < messagesPerProducer; index++)
            'single-$producer-$index',
      };
      const totalCount = producerCount * messagesPerProducer;
      final logger = _createLogger(
        server: server,
        storagePath: tempDirectory.path,
        batchSize: batchSize,
        maxStoredRecords: 64,
      );

      try {
        await logger.init();
        Future<void> logProducer(int producer) async {
          for (var index = 0; index < messagesPerProducer; index++) {
            logger.i('single-$producer-$index');
            if (index.isEven) {
              await Future<void>.delayed(Duration.zero);
            }
          }
        }

        await Future.wait([
          for (var producer = 0; producer < producerCount; producer++)
            logProducer(producer),
        ]);

        await logger.flushMemoryBuffer();
        final batchCount = (totalCount / batchSize).ceil();
        for (var index = 0; index < batchCount; index++) {
          await logger.flush(batchSize);
        }

        await server.waitForRequestCount(batchCount);
        expect(server.responseStatuses, everyElement(HttpStatus.noContent));
        expect(server.allMessages, hasLength(totalCount));
        expect(server.allMessages.toSet(), expectedMessages);
      } finally {
        await logger.close();
        await server.close();
        await tempDirectory.delete(recursive: true);
      }
    });

    test('multi-isolate producers deliver all IDs across batches', () async {
      final server = await FakeLokiServer.start();
      final tempDirectory = await Directory.systemTemp.createTemp(
        'loki_multi_delivery_',
      );
      const producerCount = 4;
      const messagesPerProducer = 9;
      const batchSize = 8;
      final expectedMessages = {
        for (var producer = 0; producer < producerCount; producer++)
          for (var index = 0; index < messagesPerProducer; index++)
            'producer-$producer-$index',
      };
      const totalCount = producerCount * messagesPerProducer;
      final batchCount = (totalCount / batchSize).ceil();
      final logger = _createLogger(
        server: server,
        storagePath: tempDirectory.path,
        batchSize: batchSize,
        maxStoredRecords: 64,
        multiThreaded: true,
      );
      final donePort = ReceivePort();
      final workerResults = <Map<String, dynamic>>[];
      final workersDone = Completer<void>();
      final doneSubscription = donePort.listen((dynamic rawMessage) {
        workerResults.add(Map<String, dynamic>.from(rawMessage as Map));
        if (workerResults.length == producerCount && !workersDone.isCompleted) {
          workersDone.complete();
        }
      });

      try {
        await logger.init();
        for (var producer = 0; producer < producerCount; producer++) {
          await Isolate.spawn<List<Object?>>(
            _producerEntry,
            [
              logger.sendPort!,
              donePort.sendPort,
              producer,
              messagesPerProducer,
            ],
          );
        }
        await workersDone.future.timeout(const Duration(seconds: 10));

        expect(
          workerResults.where((result) => result.containsKey('error')),
          isEmpty,
        );
        await logger.flushMemoryBuffer();
        for (var index = 0; index < batchCount; index++) {
          await logger.flush(batchSize);
        }

        await server.waitForRequestCount(batchCount);
        expect(server.responseStatuses, everyElement(HttpStatus.noContent));
        expect(server.allMessages, hasLength(totalCount));
        expect(server.allMessages.toSet(), expectedMessages);
      } finally {
        await doneSubscription.cancel();
        donePort.close();
        await logger.close();
        await server.close();
        await tempDirectory.delete(recursive: true);
      }
    });

    for (final multiThreaded in [false, true]) {
      test(
        'LokiConfig logFilter filters Loki delivery '
        '(multiThreaded: $multiThreaded)',
        () async {
          final server = await FakeLokiServer.start();
          final tempDirectory = await Directory.systemTemp.createTemp(
            'loki_filter_delivery_',
          );
          final output = _RecordingOutput();
          final logger = _createLogger(
            server: server,
            storagePath: tempDirectory.path,
            batchSize: 10,
            maxStoredRecords: 20,
            multiThreaded: multiThreaded,
            filter: LevelFilter(Level.trace),
            logFilter: Level.warning,
            output: output,
          );

          try {
            await logger.init();
            logger.i('drop-this');
            logger.w('send-this');

            expect(output.outputCalls, 2);
            await logger.flushMemoryBuffer();
            await logger.flush();
            await server.waitForRequestCount(1);

            expect(server.allMessages, ['send-this']);
          } finally {
            await logger.close();
            await server.close();
            await tempDirectory.delete(recursive: true);
          }
        },
      );
    }
  });
}

LokiLogger _createLogger({
  required FakeLokiServer server,
  required String storagePath,
  required int batchSize,
  required int maxStoredRecords,
  bool multiThreaded = false,
  LogFilter? filter,
  Level? logFilter,
  LogOutput? output,
}) =>
    LokiLogger(
      filter: filter ?? LevelFilter(Level.nothing),
      output: output ?? _NoopOutput(),
      multiThreaded: multiThreaded,
      config: LokiConfig(
        host: server.host,
        logFilter: logFilter,
        batchQueueOptions: ReliableBatchQueueOptions(
          storagePath: storagePath,
          batchSize: batchSize,
          maxStoredRecords: maxStoredRecords,
          autoFlush: false,
          flushInterval: const Duration(hours: 1),
        ),
      ),
    );

void _producerEntry(List<Object?> arguments) {
  unawaited(_runProducer(arguments));
}

Future<void> _runProducer(List<Object?> arguments) async {
  final loggerPort = arguments[0] as SendPort;
  final donePort = arguments[1] as SendPort;
  final producer = arguments[2] as int;
  final count = arguments[3] as int;
  final logger = LokiLogger.connect(
    loggerPort,
    filter: LevelFilter(Level.nothing),
    output: _NoopOutput(),
  );

  try {
    for (var index = 0; index < count; index++) {
      logger.i('producer-$producer-$index');
    }
    await logger.flushMemoryBuffer();
    donePort.send({'producer': producer});
  } catch (error, stackTrace) {
    donePort.send({
      'producer': producer,
      'error': error.toString(),
      'stackTrace': stackTrace.toString(),
    });
  }
}

class _NoopOutput extends LogOutput {
  @override
  void output(List<String> lines) {}
}

class _RecordingOutput extends LogOutput {
  int outputCalls = 0;

  @override
  void output(List<String> lines) {
    outputCalls++;
  }
}
