import 'package:loki_logger/src/log_level.dart';
import 'package:loki_logger/src/model/event_message.dart';
import 'package:loki_logger/src/reliable_batch_queue.dart';

/// Additional Loki labels and structured metadata generated before sending.
class LokiSendContext {
  final Map<String, String>? labels;
  final Map<String, String>? metadata;

  const LokiSendContext({
    this.labels,
    this.metadata,
  });
}

/// Builds labels and metadata for an event immediately before it is sent.
typedef LokiSendContextBuilder = LokiSendContext Function(EventMessage event);

/// Configuration for [LokiLogger] to connect to Loki Server and send logs.
class LokiConfig {
  /// URL for Grafana Loki server
  final String host;

  /// Whether to replace log timestamps with current time
  final bool replaceTimestamp;

  /// Custom labels to attach to all logs
  final Map<String, String>? labels;

  /// Structured metadata to attach to all logs
  final Map<String, String>? metadata;

  /// Minimum log level to send to Loki
  final Level? logFilter;

  /// Timeout for requests to Grafana Loki in milliseconds
  final int? timeout;

  /// Bearer authentication token to access Loki through Grafana’s data source proxy over HTTP
  final String? bearerToken;

  /// Basic authentication credentials to access Loki over HTTP
  final String? basicAuth;

  final ReliableBatchQueueOptions batchQueueOptions;

  /// Optional callback for adding labels and metadata before sending.
  ///
  /// The callback is applied only while preparing an HTTP push. It does not
  /// modify the cached EventMessage or the original Loki timestamp.
  final LokiSendContextBuilder? sendContextBuilder;

  const LokiConfig({
    required this.host,
    required this.batchQueueOptions,
    this.replaceTimestamp = true,
    this.labels,
    this.metadata,
    this.logFilter,
    this.timeout,
    this.basicAuth,
    this.bearerToken,
    this.sendContextBuilder,
  }) : assert(
          bearerToken == null || basicAuth == null,
          'Cannot use both bearer token and basic auth at the same time',
        );
}
