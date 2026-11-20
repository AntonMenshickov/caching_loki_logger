import 'dart:async';
import 'dart:io' as io;
import 'dart:math';

import 'package:loki_logger/loki_logger.dart';
import 'package:loki_logger/src/loki_sender.dart';
import 'package:loki_logger/src/model/event_message.dart';
import 'package:path/path.dart';
import 'package:sembast/sembast.dart';
import 'package:sembast/sembast_io.dart';

enum CacheStrategy { keepOld, replaceByNew }

class ReliableBatchQueueOptions {
  ///amount of records that can be sent to server in one time
  final int batchSize;

  ///interval when automatically flush logs to server
  final Duration flushInterval;

  ///Directory when events will be stored
  ///for flutter path_provider.getApplicationDocumentsDirectory can be used
  final String storagePath;

  ///Maximum stored records in queue
  final int maxStoredRecords;

  ///Keep old records and stop adding new or remove oldest records
  ///when stored records count reach limit
  final CacheStrategy cacheStrategy;

  ///Automatically flush logs to server
  final bool autoFlush;

  const ReliableBatchQueueOptions({
    this.batchSize = 1000,
    this.flushInterval = const Duration(seconds: 10),
    required this.storagePath,
    this.maxStoredRecords = 10000,
    this.cacheStrategy = CacheStrategy.replaceByNew,
    this.autoFlush = true,
  })  : assert(maxStoredRecords > 0, 'Max store records size must be > 0'),
        assert(batchSize > 0, 'Batch size must be > 0'),
        assert(
          !(batchSize > maxStoredRecords),
          'Batch size must be greater than maxStoredRecords',
        );
}

class ReliableBatchQueue {
  static const String _queueStoreName = 'queue_store';
  static const String _processingStoreName = 'processing_store';
  static const int _maxRetryDelaySeconds = 300;

  late final LokiSender _sender;
  late final Database _db;
  late final StoreRef<int, Map> _queueStore;
  late final StoreRef<int, Map> _processingStore;

  final int _batchSize;
  final Duration _flushInterval;
  final String _storagePath;
  final int _maxStoredRecords;
  final CacheStrategy _cacheStrategy;
  bool _autoFlush;
  bool _initialized = false;

  int _sequenceKey = 0;
  bool _flushing = false;
  Timer? _flushTimer;

  bool _closing = false;

  bool _flushLocked = false;
  int _retryDelay = 0;
  Timer? _retryTimer;

  // Memory buffer for performance optimization
  static const int _bufferSize = 50;
  final List<EventMessage> _memoryBuffer = [];
  Future<void>? _bufferFlushOperation;
  Future<void>? _activeFlushCompleted;

  ReliableBatchQueue(ReliableBatchQueueOptions options, LokiSender sender)
      : _sender = sender,
        _batchSize = options.batchSize,
        _flushInterval = options.flushInterval,
        _storagePath = options.storagePath,
        _maxStoredRecords = options.maxStoredRecords,
        _cacheStrategy = options.cacheStrategy,
        _autoFlush = options.autoFlush;

  Future<void> init() async {
    try {
      _db = await databaseFactoryIo.openDatabase(
        join(_storagePath, 'loki_logger.db'),
      );
    } catch (e) {
      ConsoleOutput().output(PrettyPrinter().log(LogEvent(
          level: Level.warning,
          message:
              '[$ReliableBatchQueue] Failed to open database: $e. Recreating...')));
      try {
        final dbPath = join(_storagePath, 'loki_logger.db');
        // Delete corrupted database file
        final file = io.File(dbPath);
        if (await file.exists()) {
          await file.delete();
        }
        // Create fresh database
        _db = await databaseFactoryIo.openDatabase(dbPath);
      } catch (e2) {
        ConsoleOutput().output(PrettyPrinter().log(LogEvent(
            level: Level.error,
            message:
                '[$ReliableBatchQueue] Failed to recreate database: $e2')));
        rethrow;
      }
    }
    _queueStore = intMapStoreFactory.store(_queueStoreName);
    _processingStore = intMapStoreFactory.store(_processingStoreName);
    final hasRecords = await _restoreProcessing();
    if (_autoFlush) {
      if (hasRecords) {
        unawaited(_flush());
      }
    }
    _initialized = true;
    if (_autoFlush) {
      _flushTimer ??= Timer.periodic(_flushInterval, (_) => _flush());
    }
  }

  Future<void> setAutoFlush({required bool autoFlush}) async {
    _autoFlush = autoFlush;
    if (!autoFlush) {
      _flushTimer?.cancel();
      _flushTimer = null;
      _retryTimer?.cancel();
      _retryTimer = null;
      _flushLocked = false;
      _retryDelay = 0;
      return;
    }

    if (!_initialized) return;
    _flushTimer ??= Timer.periodic(_flushInterval, (_) => _flush());
    await _processQueue();
  }

  Future<bool> _restoreProcessing() async {
    try {
      final processingRecords = await _processingStore.find(_db);
      int recoveredCount = 0;

      for (var record in processingRecords) {
        try {
          final queueRecord = await _queueStore.record(record.key).get(_db);
          if (queueRecord == null) {
            await _queueStore.record(record.key).put(_db, record.value);
            recoveredCount++;
          }
        } catch (e) {
          ConsoleOutput().output(PrettyPrinter().log(LogEvent(
              level: Level.warning,
              message:
                  '[$ReliableBatchQueue] Failed to restore record with key ${record.key}: $e')));
        }
      }

      if (recoveredCount > 0) {
        ConsoleOutput().output(PrettyPrinter().log(LogEvent(
            level: Level.debug,
            message:
                '[$ReliableBatchQueue] Recovered $recoveredCount records from processing store')));
      }

      try {
        await _processingStore.delete(_db);
      } catch (e) {
        ConsoleOutput().output(PrettyPrinter().log(LogEvent(
            level: Level.warning,
            message:
                '[$ReliableBatchQueue] Failed to clear processing store: $e')));
      }

      final queueRecords = await _queueStore.find(_db);
      if (queueRecords.isNotEmpty) {
        _sequenceKey = queueRecords.map((r) => r.key).reduce(max);
      } else {
        _sequenceKey = 0;
      }
      return queueRecords.isNotEmpty;
    } catch (e) {
      ConsoleOutput().output(PrettyPrinter().log(LogEvent(
          level: Level.error,
          message: '[$ReliableBatchQueue] Error during recovery: $e')));
      rethrow;
    }
  }

  Future<void> addEvent(EventMessage event) async {
    if (!_initialized) {
      throw StateError('ReliableBatchQueue.init() must complete before use.');
    }
    if (_closing) {
      throw StateError('Cannot add an event to a closing queue.');
    }

    _memoryBuffer.add(event);
    if (_memoryBuffer.length >= _bufferSize) {
      await saveMemoryBuffer();
    }
    await _processQueue();
  }

  Future<void> saveMemoryBuffer() async {
    final activeOperation = _bufferFlushOperation;
    if (activeOperation != null) {
      await activeOperation;
      return;
    }
    if (_memoryBuffer.isEmpty) return;

    final operation = _saveMemoryBufferSnapshot();
    _bufferFlushOperation = operation;

    try {
      await operation;
    } finally {
      if (identical(_bufferFlushOperation, operation)) {
        _bufferFlushOperation = null;
      }
    }
  }

  Future<void> _saveMemoryBufferSnapshot() async {
    final buffer = List<EventMessage>.of(_memoryBuffer);

    await _db.transaction((txn) async {
      final queuedKeys =
          (await _queueStore.find(txn)).map((record) => record.key).toList();

      for (var event in buffer) {
        if (queuedKeys.length >= _maxStoredRecords) {
          switch (_cacheStrategy) {
            case CacheStrategy.keepOld:
              continue;
            case CacheStrategy.replaceByNew:
              if (queuedKeys.isNotEmpty) {
                final oldestKey = queuedKeys.reduce(min);
                await _queueStore.record(oldestKey).delete(txn);
                queuedKeys.remove(oldestKey);
              }
          }
        }

        _sequenceKey++;
        await _queueStore.record(_sequenceKey).put(txn, event.toJson());
        queuedKeys.add(_sequenceKey);
      }
    });

    _memoryBuffer.removeRange(0, buffer.length);
  }

  Future<void> _processQueue() async {
    //Do not processing queue if autoFlush is disabled, user will call flush manually
    if (!_autoFlush) return;
    final queueRecords = await _queueStore.query().count(_db);
    final totalSize = _memoryBuffer.length + queueRecords;
    if (totalSize >= _batchSize) {
      await _flush();
    }
  }

  Future<Iterable<EventMessage>> _prepareBatch([int? count]) async {
    // Flush memory buffer to DB first
    await saveMemoryBuffer();

    final List<EventMessage> events = [];
    final processingRecords = await _processingStore.find(_db);

    if (processingRecords.isNotEmpty) {
      events.addAll(processingRecords
          .map((r) => EventMessage.fromJson(Map<String, dynamic>.from(r.value)))
          .toList());
    } else {
      final queueRecords = await _queueStore.find(_db);
      final List<int> keys = (queueRecords.map((r) => r.key).toList()
            ..sort((a, b) => a.compareTo(b)))
          .take(count ?? _batchSize)
          .toList();

      await _db.transaction((txn) async {
        for (int key in keys) {
          final queueRecord = await _queueStore.record(key).get(txn);
          if (queueRecord != null) {
            await _processingStore.record(key).put(txn, queueRecord);
            await _queueStore.record(key).delete(txn);
          }
        }
      });

      final updatedProcessingRecords = await _processingStore.find(_db);
      events.addAll(updatedProcessingRecords
          .map((r) => EventMessage.fromJson(Map<String, dynamic>.from(r.value)))
          .toList());
    }
    return events;
  }

  void _startRetryTimer() {
    _retryTimer?.cancel();
    _retryDelay = min(max(_retryDelay * 2, 1), _maxRetryDelaySeconds);
    _flushLocked = true;
    ConsoleOutput().output(PrettyPrinter().log(LogEvent(
        level: Level.debug,
        message:
            '[$ReliableBatchQueue] Scheduled flush retry in $_retryDelay seconds')));

    _retryTimer = Timer(Duration(seconds: _retryDelay), () {
      _flushLocked = false;
      _retryTimer = null;
      _flush();
    });
  }

  ///Returns error if fails or return null if success
  Future<Object?> flush([int? count]) {
    if (count != null && count <= 0) {
      return Future.value();
    }
    return _flush(count: count, scheduleRetry: false);
  }

  Future<Object?> _flush({
    int? count,
    bool scheduleRetry = true,
    bool closing = false,
  }) async {
    if (_closing && !closing) {
      return StateError('Queue is closing, cannot flush.');
    }
    if (_flushing) return StateError('A flush is already in progress.');
    if (_flushLocked && !closing) {
      return StateError('A flush retry is pending.');
    }
    _flushing = true;
    final flushCompleted = Completer<void>();
    _activeFlushCompleted = flushCompleted.future;

    try {
      final Iterable<EventMessage> batch = await _prepareBatch(count);

      if (batch.isEmpty) {
        _flushing = false;
        return null;
      }
      await _sender.sendBatch(batch).timeout(
            const Duration(seconds: 30),
            onTimeout: () => throw TimeoutException('Batch send timeout'),
          );
      await _processingStore.delete(_db);
      _retryDelay = 0;
      _flushing = false;
      if (!_closing) {
        await _processQueue();
      }
    } catch (err) {
      ConsoleOutput().output(PrettyPrinter().log(LogEvent(
          level: Level.error,
          message: '[$ReliableBatchQueue] Failed to flush messages\n$err')));
      _flushing = false;
      if (_autoFlush && scheduleRetry) {
        _startRetryTimer();
      }
      return err;
    } finally {
      _flushing = false;
      flushCompleted.complete();
      if (identical(_activeFlushCompleted, flushCompleted.future)) {
        _activeFlushCompleted = null;
      }
    }
    return null;
  }

  /// Flushes any remaining events in memory buffer to database and ensures pending batches are sent
  Future<void> close() async {
    _closing = true;
    _flushTimer?.cancel();
    _retryTimer?.cancel();
    await saveMemoryBuffer();

    final activeFlush = _activeFlushCompleted;
    if (activeFlush != null) {
      await activeFlush;
    }

    if (_autoFlush) {
      try {
        while (await _hasStoredRecords()) {
          final result = await _flush(
            scheduleRetry: false,
            closing: true,
          );
          if (result != null) break;
        }
      } catch (e) {
        ConsoleOutput().output(PrettyPrinter().log(LogEvent(
            level: Level.error,
            message: '[$ReliableBatchQueue] Error during final flush: $e')));
      }
    }
    _retryTimer?.cancel();
    _retryTimer = null;
    await _db.close();
  }

  Future<bool> _hasStoredRecords() async {
    final queued = await _queueStore.query().count(_db);
    final processing = await _processingStore.query().count(_db);
    return queued > 0 || processing > 0;
  }
}
