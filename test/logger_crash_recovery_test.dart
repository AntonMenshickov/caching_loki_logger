import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/fake_loki_server.dart';

void main() {
  group('multi-threaded logger crash recovery', () {
    test('recovers persisted entries after abrupt process termination',
        () async {
      final server = await FakeLokiServer.start();
      final tempDirectory = await Directory.systemTemp.createTemp(
        'loki_process_recovery_',
      );
      final messages = [
        for (var index = 0; index < 5; index++) 'persisted-$index',
      ];
      _WorkerProcess? originalWorker;
      _WorkerProcess? restartedWorker;

      try {
        originalWorker = await _startWorker(
          mode: 'persist',
          server: server,
          storagePath: tempDirectory.path,
          messages: messages,
        );
        await originalWorker.waitForLine('PERSISTED');
        await originalWorker.terminate();

        restartedWorker = await _startWorker(
          mode: 'recover',
          server: server,
          storagePath: tempDirectory.path,
        );
        await restartedWorker.waitForLine('RECOVERED');
        expect(await restartedWorker.waitForExit(), 0,
            reason: restartedWorker.stderr);

        await server.waitForRequestCount(1);
        expect(server.messagesForRequest(0), messages);
      } finally {
        await originalWorker?.terminate();
        await restartedWorker?.terminate();
        await server.close();
        await tempDirectory.delete(recursive: true);
      }
    });

    test('retries processing entries after termination during Loki push',
        () async {
      final server = await FakeLokiServer.start();
      final tempDirectory = await Directory.systemTemp.createTemp(
        'loki_inflight_recovery_',
      );
      final messages = [
        for (var index = 0; index < 5; index++) 'inflight-$index',
      ];
      _WorkerProcess? originalWorker;
      _WorkerProcess? restartedWorker;

      try {
        server.holdNextResponse();
        originalWorker = await _startWorker(
          mode: 'send',
          server: server,
          storagePath: tempDirectory.path,
          messages: messages,
        );
        await originalWorker.waitForLine('PERSISTED');
        await server.waitForAttemptCount(1);
        await originalWorker.terminate();

        restartedWorker = await _startWorker(
          mode: 'recover',
          server: server,
          storagePath: tempDirectory.path,
        );
        await restartedWorker.waitForLine('RECOVERED');
        expect(await restartedWorker.waitForExit(), 0,
            reason: restartedWorker.stderr);

        await server.waitForRequestCount(1);
        expect(server.attemptResponseStatuses, [null, HttpStatus.noContent]);
        expect(server.messagesForRequest(0), messages);
        expect(server.messagesForRequest(1), messages);
      } finally {
        await originalWorker?.terminate();
        await restartedWorker?.terminate();
        await server.close();
        await tempDirectory.delete(recursive: true);
      }
    });
  });
}

Future<_WorkerProcess> _startWorker({
  required String mode,
  required FakeLokiServer server,
  required String storagePath,
  List<String> messages = const [],
}) async {
  final workerPath = p.join(
    Directory.current.path,
    'test',
    'helpers',
    'loki_crash_worker.dart',
  );
  final process = await Process.start(
    Platform.resolvedExecutable,
    [workerPath, mode, server.host, storagePath, ...messages],
    workingDirectory: Directory.current.path,
  );
  return _WorkerProcess(process);
}

class _WorkerProcess {
  final Process process;
  final StreamIterator<String> _stdoutLines;
  final StringBuffer _stderr = StringBuffer();
  bool _exited = false;

  _WorkerProcess(this.process)
      : _stdoutLines = StreamIterator<String>(
          process.stdout
              .transform(utf8.decoder)
              .transform(const LineSplitter()),
        ) {
    process.stderr.transform(utf8.decoder).listen(_stderr.write);
  }

  String get stderr => _stderr.toString();

  Future<void> waitForLine(String expected) async {
    while (await _stdoutLines.moveNext().timeout(const Duration(seconds: 15))) {
      if (_stdoutLines.current == expected) return;
    }
    throw StateError(
      'Worker exited before writing "$expected". stderr: $stderr',
    );
  }

  Future<int> waitForExit() async {
    final exitCode = await process.exitCode.timeout(
      const Duration(seconds: 15),
    );
    _exited = true;
    await _stdoutLines.cancel();
    return exitCode;
  }

  Future<void> terminate() async {
    if (_exited) return;
    process.kill(
      Platform.isWindows ? ProcessSignal.sigterm : ProcessSignal.sigkill,
    );
    await waitForExit();
  }
}
