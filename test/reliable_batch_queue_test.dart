import 'dart:io';

import 'package:loki_logger/loki_logger.dart';
import 'package:loki_logger/src/loki_sender.dart';
import 'package:loki_logger/src/model/event_message.dart';
import 'package:test/test.dart';

import 'support/fake_loki_server.dart';

void main() {
  group('ReliableBatchQueue delivery', () {
    test('retries a transient Loki failure without losing the batch', () async {
      final server = await FakeLokiServer.start();
      final tempDirectory = await Directory.systemTemp.createTemp(
        'loki_queue_retry_',
      );
      final options = _options(
        storagePath: tempDirectory.path,
        batchSize: 1,
        maxStoredRecords: 10,
        autoFlush: true,
      );
      final queue = _createQueue(server, options);
      server.respondWith(HttpStatus.serviceUnavailable);

      try {
        await queue.init();
        await queue.addEvent(_event('retry-1'));
        await server.waitForRequestCount(2);

        expect(server.responseStatuses.take(2), [
          HttpStatus.serviceUnavailable,
          HttpStatus.noContent,
        ]);
        expect(server.messagesForRequest(0), ['retry-1']);
        expect(server.messagesForRequest(1), ['retry-1']);
        await _waitForQueueIdle(queue);
      } finally {
        await queue.close();
        await server.close();
        await tempDirectory.delete(recursive: true);
      }
    });

    test('retries after a TCP connection closes without an HTTP response',
        () async {
      final server = await FakeLokiServer.start();
      final tempDirectory = await Directory.systemTemp.createTemp(
        'loki_queue_disconnect_',
      );
      final options = _options(
        storagePath: tempDirectory.path,
        batchSize: 1,
        maxStoredRecords: 10,
        autoFlush: true,
      );
      final queue = _createQueue(server, options);
      server.closeNextConnection();

      try {
        await queue.init();
        await queue.addEvent(_event('disconnect-1'));
        await server.waitForAttemptCount(2);
        await server.waitForRequestCount(1);
        await _waitForQueueIdle(queue);

        expect(server.attemptResponseStatuses, [null, HttpStatus.noContent]);
        expect(server.messagesForRequest(0), ['disconnect-1']);
        expect(server.messagesForRequest(1), ['disconnect-1']);
      } finally {
        await queue.close();
        await server.close();
        await tempDirectory.delete(recursive: true);
      }
    });

    test('retries after a Loki response timeout', () async {
      final server = await FakeLokiServer.start();
      final tempDirectory = await Directory.systemTemp.createTemp(
        'loki_queue_timeout_',
      );
      final options = _options(
        storagePath: tempDirectory.path,
        batchSize: 1,
        maxStoredRecords: 10,
        autoFlush: true,
      );
      final queue = _createQueue(server, options, timeout: 100);
      server.holdNextResponse();

      try {
        await queue.init();
        await queue.addEvent(_event('timeout-1'));
        await server.waitForAttemptCount(2);
        await server.waitForRequestCount(1);
        await _waitForQueueIdle(queue);

        expect(server.attemptResponseStatuses, [null, HttpStatus.noContent]);
        expect(server.messagesForRequest(0), ['timeout-1']);
        expect(server.messagesForRequest(1), ['timeout-1']);
      } finally {
        await queue.close();
        await server.close();
        await tempDirectory.delete(recursive: true);
      }
    });

    test('recovers processing records after restart and retries delivery',
        () async {
      final server = await FakeLokiServer.start();
      final tempDirectory = await Directory.systemTemp.createTemp(
        'loki_queue_recovery_',
      );
      final options = _options(
        storagePath: tempDirectory.path,
        batchSize: 4,
        maxStoredRecords: 10,
      );
      var queue = _createQueue(server, options);
      var queueInitialized = false;
      final expectedMessages = [
        for (var index = 0; index < 4; index++) 'recovery-$index',
      ];

      try {
        await queue.init();
        queueInitialized = true;
        for (final message in expectedMessages) {
          await queue.addEvent(_event(message));
        }
        await queue.saveMemoryBuffer();

        server.respondWith(HttpStatus.internalServerError);
        expect(await queue.flush(), isNotNull);
        await queue.close();
        queueInitialized = false;

        queue = _createQueue(server, options);
        await queue.init();
        queueInitialized = true;
        expect(await queue.flush(), isNull);

        expect(server.responseStatuses, [
          HttpStatus.internalServerError,
          HttpStatus.noContent,
        ]);
        expect(server.messagesForRequest(1), expectedMessages);
      } finally {
        if (queueInitialized) await queue.close();
        await server.close();
        await tempDirectory.delete(recursive: true);
      }
    });

    test('close sends the remaining persisted records', () async {
      final server = await FakeLokiServer.start();
      final tempDirectory = await Directory.systemTemp.createTemp(
        'loki_queue_close_',
      );
      final options = _options(
        storagePath: tempDirectory.path,
        batchSize: 2,
        maxStoredRecords: 10,
        autoFlush: true,
      );
      final queue = _createQueue(server, options);

      try {
        await queue.init();
        await queue.addEvent(_event('close-1'));
        await queue.close();

        expect(server.allMessages, ['close-1']);
      } finally {
        await server.close();
        await tempDirectory.delete(recursive: true);
      }
    });

    for (final strategy in CacheStrategy.values) {
      test('applies ${strategy.name} at the configured queue limit', () async {
        final server = await FakeLokiServer.start();
        final tempDirectory = await Directory.systemTemp.createTemp(
          'loki_queue_limit_',
        );
        final options = _options(
          storagePath: tempDirectory.path,
          batchSize: 3,
          maxStoredRecords: 3,
          cacheStrategy: strategy,
        );
        final queue = _createQueue(server, options);

        try {
          await queue.init();
          for (var index = 0; index < 5; index++) {
            await queue.addEvent(_event('limit-$index'));
          }
          await queue.saveMemoryBuffer();
          expect(await queue.flush(), isNull);

          final expectedMessages = strategy == CacheStrategy.keepOld
              ? ['limit-0', 'limit-1', 'limit-2']
              : ['limit-2', 'limit-3', 'limit-4'];
          expect(server.allMessages, expectedMessages);
        } finally {
          await queue.close();
          await server.close();
          await tempDirectory.delete(recursive: true);
        }
      });
    }
  });
}

ReliableBatchQueueOptions _options({
  required String storagePath,
  required int batchSize,
  required int maxStoredRecords,
  bool autoFlush = false,
  CacheStrategy cacheStrategy = CacheStrategy.replaceByNew,
}) =>
    ReliableBatchQueueOptions(
      storagePath: storagePath,
      batchSize: batchSize,
      maxStoredRecords: maxStoredRecords,
      autoFlush: autoFlush,
      cacheStrategy: cacheStrategy,
      flushInterval: const Duration(hours: 1),
    );

ReliableBatchQueue _createQueue(
  FakeLokiServer server,
  ReliableBatchQueueOptions options, {
  int? timeout,
}) =>
    ReliableBatchQueue(
      options,
      LokiSender(
        config: LokiConfig(
          host: server.host,
          batchQueueOptions: options,
          timeout: timeout,
        ),
      ),
    );

EventMessage _event(String message) => EventMessage(
      timestamp: DateTime.now().microsecondsSinceEpoch * 1000,
      message: message,
      labels: const {'level': 'info'},
    );

Future<void> _waitForQueueIdle(ReliableBatchQueue queue) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    if (await queue.flush() == null) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  throw StateError('Queue did not become idle after successful delivery.');
}
