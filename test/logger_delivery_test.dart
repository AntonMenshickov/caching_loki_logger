import 'dart:async';
import 'dart:io';

import 'package:loki_logger/loki_logger.dart';
import 'package:loki_logger/src/loki_sender.dart';
import 'package:test/test.dart';

import 'support/fake_loki_server.dart';

void main() {
  group('LokiLogger delivery', () {
    test('sendContextBuilder adds labels and metadata before send', () async {
      final server = await FakeLokiServer.start();
      final tempDirectory = await Directory.systemTemp.createTemp(
        'loki_send_context_',
      );
      final sentAt = DateTime.utc(2026, 11, 28, 6, 47);
      final oldHour06 = DateTime.utc(2026, 11, 27, 6, 48);
      final oldHour07 = DateTime.utc(2026, 11, 27, 7, 12);
      final freshHour = DateTime.utc(2026, 11, 28, 6, 30);
      final sender = LokiSender(
        config: LokiConfig(
          host: server.host,
          batchQueueOptions: ReliableBatchQueueOptions(
            storagePath: tempDirectory.path,
            autoFlush: false,
          ),
          sendContextBuilder: (event) {
            final eventTime = DateTime.fromMicrosecondsSinceEpoch(
              event.timestamp ~/ 1000,
              isUtc: true,
            );
            if (sentAt.difference(eventTime) < const Duration(hours: 23)) {
              return const LokiSendContext(labels: {});
            }
            final hour = '${eventTime.year.toString().padLeft(4, '0')}-'
                '${eventTime.month.toString().padLeft(2, '0')}-'
                '${eventTime.day.toString().padLeft(2, '0')}'
                'T${eventTime.hour.toString().padLeft(2, '0')}Z';
            return LokiSendContext(
              labels: {'offline_hour': hour},
              metadata: {'sync_source': 'cache'},
            );
          },
        ),
      );

      try {
        await sender.sendBatch([
          EventMessage(
            timestamp: oldHour06.microsecondsSinceEpoch * 1000,
            message: 'old-06',
            labels: {'level': 'info', 'logger': 'main'},
            metadata: {'original': 'yes'},
          ),
          EventMessage(
            timestamp: oldHour07.microsecondsSinceEpoch * 1000,
            message: 'old-07',
            labels: {'level': 'info', 'logger': 'main'},
          ),
          EventMessage(
            timestamp: freshHour.microsecondsSinceEpoch * 1000,
            message: 'fresh',
            labels: {'level': 'info', 'logger': 'main'},
          ),
        ]);

        await server.waitForRequestCount(1);
        final streams = server.requests.single['streams'] as List<dynamic>;
        expect(streams, hasLength(3));

        final streamsByHour = {
          for (final stream in streams)
            ((stream['stream'] as Map<String, dynamic>)['offline_hour']
                    as String?) ??
                'online': stream,
        };
        expect(
          streamsByHour.keys,
          containsAll([
            '2026-11-27T06Z',
            '2026-11-27T07Z',
            'online',
          ]),
        );

        final old06Stream = streamsByHour['2026-11-27T06Z']!;
        final old06Value =
            (old06Stream['values'] as List<dynamic>).single as List<dynamic>;
        expect(
          old06Value[0],
          (oldHour06.microsecondsSinceEpoch * 1000).toString(),
        );
        expect(
          old06Value[2],
          {'original': 'yes', 'sync_source': 'cache'},
        );

        final freshStream = streamsByHour['online']!;
        expect(
          freshStream['stream'],
          {'level': 'info', 'logger': 'main'},
        );
      } finally {
        await server.close();
        await tempDirectory.delete(recursive: true);
      }
    });

    test('delivers all IDs across batches', () async {
      final server = await FakeLokiServer.start();
      final tempDirectory = await Directory.systemTemp.createTemp(
        'loki_delivery_',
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

    test('LokiConfig logFilter filters Loki delivery', () async {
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
    });
  });
}

LokiLogger _createLogger({
  required FakeLokiServer server,
  required String storagePath,
  required int batchSize,
  required int maxStoredRecords,
  LogFilter? filter,
  Level? logFilter,
  LogOutput? output,
}) =>
    LokiLogger(
      filter: filter ?? LevelFilter(Level.nothing),
      output: output ?? _NoopOutput(),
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
