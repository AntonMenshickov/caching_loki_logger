import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:loki_logger/src/model/event_message.dart';

import 'log_event.dart';
import 'log_level.dart';
import 'log_output.dart';
import 'log_printer.dart';
import 'loki_config.dart';

class LokiSender {
  /// Configuration for the logger to connect to Loki Server
  final LokiConfig config;

  LokiSender({required this.config});

  /// Sends a batch of logs to Loki
  Future<void> sendBatch(Iterable<EventMessage> messages) async {
    if (messages.isEmpty) return;

    await _sendLogs(messages.toList());
  }

  /// Sends logs to Loki server
  Future<void> _sendLogs(List<EventMessage> logs) async {
    if (logs.isEmpty) return;

    try {
      final streams = <String, _LokiStreamBatch>{};
      for (final log in logs) {
        final sendContext = config.sendContextBuilder?.call(log);
        final labels = _canonicalizeLabels({
          ...log.labels,
          ...?sendContext?.labels,
        });
        final streamKey = jsonEncode(labels);
        final stream = streams.putIfAbsent(
          streamKey,
          () => _LokiStreamBatch(labels),
        );
        final value = <Object?>[log.timestamp.toString(), log.message];
        final mergedMetadata = <String, String>{
          ...?log.metadata,
          ...?sendContext?.metadata,
        };
        if (mergedMetadata.isNotEmpty) {
          value.add(Map<String, String>.of(mergedMetadata));
        }
        stream.values.add(value);
      }

      final streamsData = streams.values.map((stream) {
        return {'stream': stream.labels, 'values': stream.values};
      }).toList();

      final payload = {'streams': streamsData};

      // Prepare request
      final headers = <String, String>{'Content-Type': 'application/json'};

      // Authentication headers
      if (config.bearerToken != null) {
        headers['Authorization'] = 'Bearer ${config.bearerToken}';
      }
      if (config.basicAuth != null) {
        final encodedAuth = base64Encode(utf8.encode(config.basicAuth!));
        headers['Authorization'] = 'Basic $encodedAuth';
      }

      // Send to Loki
      final uri = Uri.parse('${config.host}/loki/api/v1/push');
      final response = await http
          .post(uri, headers: headers, body: jsonEncode(payload))
          .timeout(Duration(milliseconds: config.timeout ?? 30000));
      if (response.statusCode >= 400) {
        throw http.ClientException(
          'LokiLogger: Error sending logs: ${response.statusCode} ${response.body}',
          uri,
        );
      }
    } catch (e) {
      _printError('LokiLogger: Error sending logs: $e');
      rethrow;
    }
  }

  void _printError(String error) {
    ConsoleOutput().output(
        PrettyPrinter().log(LogEvent(level: Level.error, message: error)));
  }

  Map<String, String> _canonicalizeLabels(Map<String, String> labels) {
    final entries = labels.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    return Map<String, String>.fromEntries(entries);
  }
}

class _LokiStreamBatch {
  final Map<String, String> labels;
  final List<List<Object?>> values = [];

  _LokiStreamBatch(this.labels);
}
