import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:loki_logger/loki_logger.dart';
import 'package:loki_logger/src/isolate_logger_connection.dart';
import 'package:mockito/annotations.dart';
import 'package:mockito/mockito.dart';
import 'package:path/path.dart' as p;
import 'package:sembast/sembast.dart';
import 'package:sembast/sembast_io.dart';
import 'package:test/test.dart';

@GenerateMocks([LogOutput, LogFilter, LokiClient])
import 'logger_test.mocks.dart';

void main() {
  group('LokiLogger', () {
    late MockLogOutput mockOutput;
    late MockLogFilter mockFilter;
    late LokiLogger logger;

    setUp(() {
      mockOutput = MockLogOutput();
      mockFilter = MockLogFilter();
      logger = LokiLogger(
        name: 'TestLogger',
        filter: mockFilter,
        output: mockOutput,
      );
    });

    test('should not log when filter returns false', () {
      // Arrange
      when(mockFilter.shouldLog(any)).thenReturn(false);

      // Act
      logger.d('Test message');

      // Assert
      verifyNever(mockOutput.output(any));
    });

    test('should log when filter returns true', () {
      // Arrange
      when(mockFilter.shouldLog(any)).thenReturn(true);

      // Act
      logger.d('Test message');

      // Assert
      verify(mockOutput.output(any)).called(1);
    });

    test('should log with correct level', () {
      // Arrange
      when(mockFilter.shouldLog(any)).thenReturn(true);

      // Act
      logger.d('Debug message');
      logger.i('Info message');
      logger.w('Warning message');
      logger.e('Error message');
      logger.f('Fatal message');

      // Assert
      verify(mockOutput.output(any)).called(5);

      // Capture the log event to verify level
      final logEventCaptor = verify(mockFilter.shouldLog(captureAny)).captured;
      expect(logEventCaptor[0].level, equals(Level.debug));
      expect(logEventCaptor[1].level, equals(Level.info));
      expect(logEventCaptor[2].level, equals(Level.warning));
      expect(logEventCaptor[3].level, equals(Level.error));
      expect(logEventCaptor[4].level, equals(Level.fatal));
    });

    test('should include error and stack trace in log event', () {
      // Arrange
      when(mockFilter.shouldLog(any)).thenReturn(true);
      final error = Exception('Test error');
      final stackTrace = StackTrace.current;

      // Act
      logger.e('Error occurred', error, stackTrace);

      // Assert
      final logEventCaptor =
          verify(mockFilter.shouldLog(captureAny)).captured.single;
      expect(logEventCaptor.error, equals(error));
      expect(logEventCaptor.stackTrace, equals(stackTrace));
    });

    test('should include custom labels in log event', () {
      // Arrange
      when(mockFilter.shouldLog(any)).thenReturn(true);
      final customLabels = {'key1': 'value1', 'key2': 'value2'};

      // Act
      logger.i('Info with labels', null, null, customLabels);

      // Assert
      final logEventCaptor =
          verify(mockFilter.shouldLog(captureAny)).captured.single;
      expect(logEventCaptor.customLabels, equals(customLabels));
    });

    test('should use LokiClient when config is provided', () async {
      when(mockFilter.shouldLog(any)).thenReturn(true);
      const config = LokiConfig(
        host: 'http://localhost:3100',
        batchQueueOptions: ReliableBatchQueueOptions(
          storagePath: './',
        ),
      );
      final loggerWithConfig = LokiLogger(
        name: 'LoggerWithConfig',
        filter: mockFilter,
        output: mockOutput,
        config: config,
      );

      await loggerWithConfig.init();

      // Just verify it doesn't throw an exception
      expect(() => loggerWithConfig.i('Test with config'), returnsNormally);
    });

    test('requires initialization before single-threaded Loki logging', () {
      final loggerWithConfig = LokiLogger(
        config: const LokiConfig(
          host: 'http://localhost:3100',
          batchQueueOptions: ReliableBatchQueueOptions(
            storagePath: './',
          ),
        ),
      );

      expect(
        () => loggerWithConfig.i('too early'),
        throwsStateError,
      );
    });

    test('requires initialization for direct Loki client logging', () {
      final client = LokiClient(
        config: const LokiConfig(
          host: 'http://localhost:3100',
          batchQueueOptions: ReliableBatchQueueOptions(
            storagePath: './',
          ),
        ),
      );

      expect(
        () => client.log(level: Level.info, message: 'too early'),
        throwsStateError,
      );
    });

    test('reuses the same single-threaded initialization', () async {
      final tempDirectory = await Directory.systemTemp.createTemp(
        'loki_logger_init_',
      );
      final loggerWithConfig = LokiLogger(
        config: LokiConfig(
          host: 'http://localhost:3100',
          batchQueueOptions: ReliableBatchQueueOptions(
            storagePath: tempDirectory.path,
          ),
        ),
      );

      try {
        final firstInitialization = loggerWithConfig.init();
        final secondInitialization = loggerWithConfig.init();

        expect(secondInitialization, same(firstInitialization));
        await Future.wait([firstInitialization, secondInitialization]);
      } finally {
        await loggerWithConfig.close();
        await tempDirectory.delete(recursive: true);
      }
    });

    test('should add labels through logger', () async {
      when(mockFilter.shouldLog(any)).thenReturn(true);
      const config = LokiConfig(
        host: 'http://localhost:3100',
        batchQueueOptions: ReliableBatchQueueOptions(
          storagePath: './',
        ),
      );
      final loggerWithConfig = LokiLogger(
        name: 'LoggerWithConfig',
        filter: mockFilter,
        output: mockOutput,
        config: config,
      );

      await loggerWithConfig.init();

      // Should not throw when adding labels
      expect(
        () => loggerWithConfig.addLabels({'key': 'value'}),
        returnsNormally,
      );
    });

    test('should remove label through logger', () async {
      when(mockFilter.shouldLog(any)).thenReturn(true);
      const config = LokiConfig(
        host: 'http://localhost:3100',
        batchQueueOptions: ReliableBatchQueueOptions(
          storagePath: './',
        ),
      );
      final loggerWithConfig = LokiLogger(
        name: 'LoggerWithConfig',
        filter: mockFilter,
        output: mockOutput,
        config: config,
      );

      await loggerWithConfig.init();

      // Should not throw when removing labels
      expect(() => loggerWithConfig.removeLabel('key'), returnsNormally);
    });

    test('should reset labels through logger', () async {
      when(mockFilter.shouldLog(any)).thenReturn(true);
      const config = LokiConfig(
        host: 'http://localhost:3100',
        batchQueueOptions: ReliableBatchQueueOptions(
          storagePath: './',
        ),
      );
      final loggerWithConfig = LokiLogger(
        name: 'LoggerWithConfig',
        filter: mockFilter,
        output: mockOutput,
        config: config,
      );

      await loggerWithConfig.init();

      // Should not throw when resetting labels
      expect(() => loggerWithConfig.resetLabels(), returnsNormally);
    });

    test('should handle label operations when lokiClient is null', () {
      // Logger without config (no lokiClient)
      expect(() => logger.addLabels({'key': 'value'}), returnsNormally);
      expect(() => logger.removeLabel('key'), returnsNormally);
      expect(() => logger.resetLabels(), returnsNormally);
    });
  });

  group('LevelFilter', () {
    test('should filter based on level', () {
      final infoFilter = LevelFilter(Level.info);

      final traceEvent = LogEvent(level: Level.trace, message: 'Trace');
      final debugEvent = LogEvent(level: Level.debug, message: 'Debug');
      final infoEvent = LogEvent(level: Level.info, message: 'Info');
      final warningEvent = LogEvent(level: Level.warning, message: 'Warning');
      final errorEvent = LogEvent(level: Level.error, message: 'Error');

      expect(infoFilter.shouldLog(traceEvent), isFalse);
      expect(infoFilter.shouldLog(debugEvent), isFalse);
      expect(infoFilter.shouldLog(infoEvent), isTrue);
      expect(infoFilter.shouldLog(warningEvent), isTrue);
      expect(infoFilter.shouldLog(errorEvent), isTrue);
    });
  });

  group('LogPrinter', () {
    test('prints isolate label beside logger name', () {
      final event = LogEvent(
        level: Level.info,
        message: 'Task completed',
        loggerName: 'AppLogger',
        isolateLabel: 'workmanager',
      );

      expect(
        SimplePrinter().log(event).single,
        contains('AppLogger [workmanager]:'),
      );
      expect(
        PrettyPrinter(colors: false).log(event)[1],
        contains('[AppLogger] [workmanager]'),
      );
    });
  });

  group('Loki structured metadata', () {
    test('attaches persistent metadata and applies runtime updates', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final tempDirectory = await Directory.systemTemp.createTemp(
        'loki_logger_metadata_',
      );
      final payloadCompleter = Completer<Map<String, dynamic>>();
      server.listen((request) async {
        final body = await utf8.decoder.bind(request).join();
        request.response.statusCode = HttpStatus.noContent;
        await request.response.close();
        payloadCompleter.complete(jsonDecode(body) as Map<String, dynamic>);
      });
      final logger = LokiLogger(
        output: _NoopOutput(),
        config: LokiConfig(
          host: 'http://${server.address.address}:${server.port}',
          metadata: const {'deviceId': 'device-config'},
          batchQueueOptions: ReliableBatchQueueOptions(
            storagePath: tempDirectory.path,
            autoFlush: false,
          ),
        ),
      );

      try {
        await logger.init();
        logger.i('initial metadata');
        logger.addMetadata({
          'deviceId': 'device-runtime',
          'taskId': 'task-runtime',
        });
        logger.i(
          'runtime metadata',
          null,
          null,
          null,
          {'taskId': 'task-event'},
        );
        logger.removeMetadata('deviceId');
        logger.i('removed metadata');
        logger.resetMetadata();
        logger.i('reset metadata');

        await logger.flushMemoryBuffer();
        await logger.flush();

        final payload = await payloadCompleter.future;
        final stream = (payload['streams'] as List<dynamic>).single;
        final values = stream['values'] as List<dynamic>;

        expect(values[0], hasLength(3));
        expect(values[0][2], {'deviceId': 'device-config'});
        expect(values[1][2], {
          'deviceId': 'device-runtime',
          'taskId': 'task-event',
        });
        expect(values[2][2], {'taskId': 'task-runtime'});
        expect(values[3], hasLength(2));
      } finally {
        await logger.dispose();
        await server.close(force: true);
        await tempDirectory.delete(recursive: true);
      }
    });

    test('groups equivalent labels and preserves special label characters',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final tempDirectory = await Directory.systemTemp.createTemp(
        'loki_logger_stream_key_',
      );
      final payloadCompleter = Completer<Map<String, dynamic>>();
      server.listen((request) async {
        final body = await utf8.decoder.bind(request).join();
        request.response.statusCode = HttpStatus.noContent;
        await request.response.close();
        payloadCompleter.complete(jsonDecode(body) as Map<String, dynamic>);
      });
      final logger = LokiLogger(
        output: _NoopOutput(),
        config: LokiConfig(
          host: 'http://${server.address.address}:${server.port}',
          batchQueueOptions: ReliableBatchQueueOptions(
            storagePath: tempDirectory.path,
            autoFlush: false,
          ),
        ),
      );

      try {
        await logger.init();
        logger.i('first', null, null, {
          'quoted,value': 'a,b=c "value"',
          'second': 'two',
        });
        logger.i('second', null, null, {
          'second': 'two',
          'quoted,value': 'a,b=c "value"',
        });

        await logger.flushMemoryBuffer();
        await logger.flush();

        final payload = await payloadCompleter.future;
        final streams = payload['streams'] as List<dynamic>;
        expect(streams, hasLength(1));
        final stream = streams.single;
        expect(stream['stream'], {
          'level': 'info',
          'quoted,value': 'a,b=c "value"',
          'second': 'two',
        });
        expect(stream['values'], hasLength(2));
      } finally {
        await logger.dispose();
        await server.close(force: true);
        await tempDirectory.delete(recursive: true);
      }
    });

    test('preserves metadata in the persistent queue across restart', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final tempDirectory = await Directory.systemTemp.createTemp(
        'loki_logger_metadata_cache_',
      );
      final payloadCompleter = Completer<Map<String, dynamic>>();
      server.listen((request) async {
        final body = await utf8.decoder.bind(request).join();
        request.response.statusCode = HttpStatus.noContent;
        await request.response.close();
        payloadCompleter.complete(jsonDecode(body) as Map<String, dynamic>);
      });
      final firstLogger = LokiLogger(
        output: _NoopOutput(),
        config: LokiConfig(
          host: 'http://${server.address.address}:${server.port}',
          metadata: const {'deviceId': 'device-before-restart'},
          batchQueueOptions: ReliableBatchQueueOptions(
            storagePath: tempDirectory.path,
            autoFlush: false,
          ),
        ),
      );

      LokiLogger? reopenedLogger;
      try {
        await firstLogger.init();
        firstLogger.i('cached metadata');
        await firstLogger.flushMemoryBuffer();
        await firstLogger.close();

        reopenedLogger = LokiLogger(
          output: _NoopOutput(),
          config: LokiConfig(
            host: 'http://${server.address.address}:${server.port}',
            metadata: const {'deviceId': 'device-after-restart'},
            batchQueueOptions: ReliableBatchQueueOptions(
              storagePath: tempDirectory.path,
              autoFlush: false,
            ),
          ),
        );
        await reopenedLogger.init();
        await reopenedLogger.flush();

        final payload = await payloadCompleter.future;
        final stream = (payload['streams'] as List<dynamic>).single;
        expect(stream['values'].single[2], {
          'deviceId': 'device-before-restart',
        });
      } finally {
        await reopenedLogger?.dispose();
        await server.close(force: true);
        await tempDirectory.delete(recursive: true);
      }
    });

    test('flushes legacy cached records without metadata', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final tempDirectory = await Directory.systemTemp.createTemp(
        'loki_logger_legacy_cache_',
      );
      final payloadCompleter = Completer<Map<String, dynamic>>();
      server.listen((request) async {
        final body = await utf8.decoder.bind(request).join();
        request.response.statusCode = HttpStatus.noContent;
        await request.response.close();
        payloadCompleter.complete(jsonDecode(body) as Map<String, dynamic>);
      });

      final database = await databaseFactoryIo.openDatabase(
        p.join(tempDirectory.path, 'loki_logger.db'),
      );
      await intMapStoreFactory.store('queue_store').record(1).put(database, {
        'timestamp': DateTime.now().microsecondsSinceEpoch * 1000,
        'message': 'legacy cached message',
        'labels': {'level': 'info'},
      });
      await database.close();

      final logger = LokiLogger(
        output: _NoopOutput(),
        config: LokiConfig(
          host: 'http://${server.address.address}:${server.port}',
          batchQueueOptions: ReliableBatchQueueOptions(
            storagePath: tempDirectory.path,
            autoFlush: false,
          ),
        ),
      );

      try {
        await logger.init();
        await logger.flush();

        final payload = await payloadCompleter.future;
        final stream = (payload['streams'] as List<dynamic>).single;
        final value = (stream['values'] as List<dynamic>).single;
        expect(value, hasLength(2));
        expect(value[1], 'legacy cached message');
      } finally {
        await logger.dispose();
        await server.close(force: true);
        await tempDirectory.delete(recursive: true);
      }
    });
  });

  group('multi-threaded LokiLogger', () {
    test('times out when an isolate port never replies', () async {
      final port = ReceivePort();
      final sendPort = port.sendPort;
      port.close();

      await expectLater(
        IsolateLoggerConnection.requestPort(
          sendPort,
          {'type': 'ping'},
          timeout: const Duration(milliseconds: 20),
        ),
        throwsA(isA<TimeoutException>()),
      );
    });

    test('reuses a logger isolate registered by another logger', () async {
      final nameServer = _TestIsolateNameServer();
      final tempDirectory = await Directory.systemTemp.createTemp(
        'loki_logger_isolate_',
      );
      final config = LokiConfig(
        host: 'http://localhost:3100',
        batchQueueOptions: ReliableBatchQueueOptions(
          storagePath: tempDirectory.path,
        ),
      );
      final logger = LokiLogger(
        multiThreaded: true,
        isolateNameServer: nameServer,
        config: config,
      );
      final secondLogger = LokiLogger(
        multiThreaded: true,
        isolateNameServer: nameServer,
        config: config,
      );

      try {
        await Future.wait([
          logger.init(),
          logger.init(),
          secondLogger.init(),
        ]);

        expect(secondLogger.sendPort, same(logger.sendPort));
      } finally {
        await logger.close();
        await tempDirectory.delete(recursive: true);
      }
    });

    test('replaces a stale registered logger port', () async {
      final nameServer = _TestIsolateNameServer();
      final stalePort = ReceivePort();
      final staleSendPort = stalePort.sendPort;
      nameServer.registerPortWithName(staleSendPort, 'loki_logger');
      stalePort.close();

      final tempDirectory = await Directory.systemTemp.createTemp(
        'loki_logger_stale_isolate_',
      );
      final config = LokiConfig(
        host: 'http://localhost:3100',
        batchQueueOptions: ReliableBatchQueueOptions(
          storagePath: tempDirectory.path,
        ),
      );
      final logger = LokiLogger(
        multiThreaded: true,
        isolateNameServer: nameServer,
        config: config,
      );
      final secondLogger = LokiLogger(
        multiThreaded: true,
        isolateNameServer: nameServer,
        config: config,
      );

      try {
        await Future.wait([logger.init(), secondLogger.init()]);

        expect(logger.sendPort, isNot(same(staleSendPort)));
        expect(secondLogger.sendPort, same(logger.sendPort));
      } finally {
        await logger.close();
        await tempDirectory.delete(recursive: true);
      }
    });

    test('sends connected logger levels as primitive values', () async {
      final receivePort = ReceivePort();
      final message = receivePort.first.then((rawMessage) => rawMessage as Map);
      final logger = LokiLogger.connect(
        receivePort.sendPort,
        output: _NoopOutput(),
      );

      try {
        logger.i('connected message');
        expect((await message)['level'], Level.info.value);
      } finally {
        receivePort.close();
      }
    });

    test('routes connected logger facades through the same isolate', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final tempDirectory = await Directory.systemTemp.createTemp(
        'loki_logger_isolate_',
      );
      final requests = List.generate(
        4,
        (_) => Completer<Map<String, dynamic>>(),
      );
      var requestCount = 0;
      server.listen((request) async {
        final body = await utf8.decoder.bind(request).join();
        request.response.statusCode = HttpStatus.noContent;
        await request.response.close();
        final payload = jsonDecode(body) as Map<String, dynamic>;
        if (requestCount < requests.length) {
          requests[requestCount].complete(payload);
        }
        requestCount++;
      });
      final logger = LokiLogger(
        multiThreaded: true,
        config: LokiConfig(
          host: 'http://${server.address.address}:${server.port}',
          metadata: const {'service': 'app'},
          batchQueueOptions: ReliableBatchQueueOptions(
            storagePath: tempDirectory.path,
            batchSize: 1,
            flushInterval: const Duration(hours: 1),
          ),
        ),
      );

      try {
        await logger.init();
        final connectedLogger = LokiLogger.connect(
          logger.sendPort!,
          name: 'background-worker',
          isolateLabel: 'workmanager',
          filter: LevelFilter(Level.trace),
          printer: SimplePrinter(),
          output: _NoopOutput(),
        );
        connectedLogger.addLabels({'worker': 'workmanager'});
        connectedLogger.addMetadata({'taskId': 'task-1'});
        connectedLogger.i(
          'message from background isolate',
          null,
          null,
          null,
          {'isolate': 'custom-value'},
        );

        final secondLogger = LokiLogger.connect(
          logger.sendPort!,
          isolateLabel: 'flutter_background_service',
          filter: LevelFilter(Level.trace),
          printer: SimplePrinter(),
          output: _NoopOutput(),
        );
        secondLogger.i('message from another background isolate');
        connectedLogger.removeMetadata('taskId');
        connectedLogger.i('message after removing metadata');
        connectedLogger.resetMetadata();
        connectedLogger.i('message after resetting metadata');

        final payloads = await Future.wait(
          requests.map((request) => request.future.timeout(
                const Duration(seconds: 5),
              )),
        );
        final firstPayload = payloads[0];
        final secondPayload = payloads[1];
        final thirdPayload = payloads[2];
        final fourthPayload = payloads[3];
        final firstStream = (firstPayload['streams'] as List<dynamic>).single;
        final secondStream = (secondPayload['streams'] as List<dynamic>).single;
        final thirdStream = (thirdPayload['streams'] as List<dynamic>).single;
        final fourthStream = (fourthPayload['streams'] as List<dynamic>).single;
        final firstLabels = firstStream['stream'] as Map<String, dynamic>;
        final secondLabels = secondStream['stream'] as Map<String, dynamic>;

        expect(firstLabels['worker'], 'workmanager');
        expect(firstLabels['logger'], 'background-worker');
        expect(firstLabels.containsKey('isolate'), isFalse);
        expect(secondLabels.containsKey('isolate'), isFalse);
        expect(firstStream['values'].single[2], {
          'service': 'app',
          'taskId': 'task-1',
          'isolate': 'workmanager',
        });
        expect(secondStream['values'].single[2], {
          'service': 'app',
          'taskId': 'task-1',
          'isolate': 'flutter_background_service',
        });
        expect(thirdStream['values'].single[2], {
          'service': 'app',
          'isolate': 'workmanager',
        });
        expect(fourthStream['values'].single[2], {
          'isolate': 'workmanager',
        });
        expect(
          firstStream['values'].single[1],
          'message from background isolate',
        );
      } finally {
        await logger.close();
        await server.close(force: true);
        await tempDirectory.delete(recursive: true);
      }
    });
  });

  group('LokiLogger flush methods', () {
    test('flushes the memory buffer and sends logs', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final tempDirectory = await Directory.systemTemp.createTemp(
        'loki_logger_flush_',
      );
      var requestCount = 0;
      server.listen((request) async {
        await utf8.decoder.bind(request).join();
        requestCount++;
        request.response.statusCode = HttpStatus.noContent;
        await request.response.close();
      });
      final logger = LokiLogger(
        config: LokiConfig(
          host: 'http://${server.address.address}:${server.port}',
          batchQueueOptions: ReliableBatchQueueOptions(
            storagePath: tempDirectory.path,
            autoFlush: false,
          ),
        ),
      );

      try {
        await logger.init();
        logger.i('flush test');

        await logger.flushMemoryBuffer();
        await logger.flush();

        expect(requestCount, 1);
      } finally {
        await logger.dispose();
        await server.close(force: true);
        await tempDirectory.delete(recursive: true);
      }
    });

    test('forwards flush methods through the logger isolate', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final tempDirectory = await Directory.systemTemp.createTemp(
        'loki_logger_flush_',
      );
      var requestCount = 0;
      server.listen((request) async {
        await utf8.decoder.bind(request).join();
        requestCount++;
        request.response.statusCode = HttpStatus.noContent;
        await request.response.close();
      });
      final logger = LokiLogger(
        multiThreaded: true,
        config: LokiConfig(
          host: 'http://${server.address.address}:${server.port}',
          batchQueueOptions: ReliableBatchQueueOptions(
            storagePath: tempDirectory.path,
            autoFlush: false,
          ),
        ),
      );

      try {
        await logger.init();
        logger.i('flush test');

        await logger.flushMemoryBuffer();
        await logger.flush();

        expect(requestCount, 1);
      } finally {
        await logger.dispose();
        await server.close(force: true);
        await tempDirectory.delete(recursive: true);
      }
    });

    test('updates autoFlush through the logger isolate', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final tempDirectory = await Directory.systemTemp.createTemp(
        'loki_logger_auto_flush_',
      );
      var requestCount = 0;
      server.listen((request) async {
        await utf8.decoder.bind(request).join();
        requestCount++;
        request.response.statusCode = HttpStatus.noContent;
        await request.response.close();
      });
      final logger = LokiLogger(
        multiThreaded: true,
        config: LokiConfig(
          host: 'http://${server.address.address}:${server.port}',
          batchQueueOptions: ReliableBatchQueueOptions(
            storagePath: tempDirectory.path,
            batchSize: 1,
            flushInterval: const Duration(milliseconds: 10),
          ),
        ),
      );

      try {
        await logger.init();
        await logger.setAutoFlush(autoFlush: false);
        logger.i('auto flush disabled');
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(requestCount, 0);

        await logger.setAutoFlush(autoFlush: true);
        expect(requestCount, 1);
      } finally {
        await logger.dispose();
        await server.close(force: true);
        await tempDirectory.delete(recursive: true);
      }
    });

    test('throws if the flush returns an error', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final tempDirectory = await Directory.systemTemp.createTemp(
        'loki_logger_flush_',
      );
      server.listen((request) async {
        await utf8.decoder.bind(request).join();
        request.response.statusCode = HttpStatus.internalServerError;
        await request.response.close();
      });
      final logger = LokiLogger(
        config: LokiConfig(
          host: 'http://${server.address.address}:${server.port}',
          batchQueueOptions: ReliableBatchQueueOptions(
            storagePath: tempDirectory.path,
            autoFlush: false,
          ),
        ),
      );

      try {
        await logger.init();
        logger.i('flush error test');

        await expectLater(logger.flush(), throwsA(isA<StateError>()));
      } finally {
        await logger.dispose();
        await server.close(force: true);
        await tempDirectory.delete(recursive: true);
      }
    });

    test('does not schedule an automatic retry after manual flush fails',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final tempDirectory = await Directory.systemTemp.createTemp(
        'loki_logger_flush_',
      );
      var requestCount = 0;
      server.listen((request) async {
        await utf8.decoder.bind(request).join();
        requestCount++;
        request.response.statusCode = HttpStatus.internalServerError;
        await request.response.close();
      });
      final logger = LokiLogger(
        config: LokiConfig(
          host: 'http://${server.address.address}:${server.port}',
          batchQueueOptions: ReliableBatchQueueOptions(
            storagePath: tempDirectory.path,
            flushInterval: const Duration(hours: 1),
          ),
        ),
      );

      try {
        await logger.init();
        logger.i('manual retry test');
        await expectLater(logger.flush(), throwsA(isA<StateError>()));
        await Future<void>.delayed(const Duration(milliseconds: 1200));

        expect(requestCount, 1);
      } finally {
        await logger.dispose();
        await server.close(force: true);
        await tempDirectory.delete(recursive: true);
      }
    });
  });
}

class _NoopOutput extends LogOutput {
  @override
  void output(List<String> lines) {}
}

class _TestIsolateNameServer implements LokiIsolateNameServer {
  final Map<String, SendPort> _ports = {};

  @override
  SendPort? lookupPortByName(String name) => _ports[name];

  @override
  bool registerPortWithName(SendPort port, String name) {
    if (_ports.containsKey(name)) return false;
    _ports[name] = port;
    return true;
  }

  @override
  bool removePortNameMapping(String name) => _ports.remove(name) != null;

  @override
  bool removePortNameMappingIfMatches(String name, SendPort expectedPort) {
    if (_ports[name] != expectedPort) return false;
    _ports.remove(name);
    return true;
  }
}
