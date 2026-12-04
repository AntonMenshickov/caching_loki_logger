# Loki Logger

[![pub package](https://img.shields.io/pub/v/loki_logger.svg)](https://pub.dev/packages/loki_logger)

I added caching logs for batch sending.

A powerful, flexible logging solution for Dart and Flutter applications with Grafana Loki integration. Inspired by [logger](https://pub.dev/packages/logger) for Dart.

## Features

- 📊 **Complete Logging Solution**: Local logging with formatting and filtering
- 🔄 **Grafana Loki Integration**: Send logs directly to your Loki server
- 🧩 **Modular Architecture**: Use components together or separately
- 🎨 **Pretty Printing**: Beautiful, formatted logs in the console
- 🔍 **Customizable Filtering**: Control which logs are processed
- 📦 **Batched Log Sending**: Efficient log transmission to Loki

## Installation

Add this to your package's `pubspec.yaml` file:

```yaml
dependencies:
  loki_logger: ^latest_version
```

Then run:

```bash
$ flutter pub get
```

## Quick Start

```dart
// Create a simple logger
final logger = LokiLogger();

// Start logging!
logger.d("Debug message");
logger.i("Info message");
logger.w("Warning message");
logger.e("Error message", Exception("Something went wrong"));
```

## Usage Scenarios

### Local Logging Only

```dart
final logger = LokiLogger(
  name: 'AppLogger',
  printer: PrettyPrinter(
    methodCount: 2,
    errorMethodCount: 8,
    lineLength: 120,
    colors: true,
    printEmojis: true,
    printTime: true,
  ),
);

logger.i('Application started');
```

### Loki Integration

```dart
final logger = LokiLogger(
  name: 'AppLogger',
  config: LokiConfig(
    host: 'https://loki.example.com',
    labels: {'app': 'my_app', 'environment': 'production'},
    metadata: {'deviceId': 'device-123'},
    batchQueueOptions: const ReliableBatchQueueOptions(
      storagePath: '/path/to/app/documents',
    ),
  ),
);

await logger.init();
logger.i('User logged in');
```

### Using LokiClient Directly

```dart
final lokiClient = LokiClient(
  config: LokiConfig(
    host: 'https://loki.example.com',
    labels: {'app': 'my_app'},
    metadata: {'deviceId': 'device-123'},
    batchQueueOptions: const ReliableBatchQueueOptions(
      storagePath: '/path/to/app/documents',
    ),
  ),
);

await lokiClient.init();
lokiClient.log(
  level: Level.info,
  message: 'User action',
  metadata: {'user_id': '12345'},
);

// Don't forget to dispose when done
await lokiClient.dispose();
```

## Configuration

### Log Levels

Loki Logger supports the following log levels (in order of verbosity):

- `Level.trace`: Detailed tracing information
- `Level.debug`: Debug information
- `Level.info`: General information
- `Level.warning`: Warnings
- `Level.error`: Errors
- `Level.fatal`: Critical errors
- `Level.nothing`: Sentinel threshold that suppresses the standard log methods

`LokiLogger.level` sets the default threshold for local logging. Loki delivery
has a separate threshold configured with `LokiConfig.logFilter`.

```dart
// In development
LokiLogger.level = Level.debug;

// In production
LokiLogger.level = Level.info;
```

### LokiConfig Options

```dart
LokiConfig(
  host: 'https://loki.example.com',  // Required
  batchQueueOptions: ReliableBatchQueueOptions(
    storagePath: '/path/to/app/documents',
    batchSize: 500,
    flushInterval: Duration(seconds: 10),
  ),
  replaceTimestamp: true,             // Replace log timestamps with current time
  labels: {'app': 'my_app'},          // Stable stream labels
  metadata: {'deviceId': 'device-123'}, // Structured metadata for each entry
  logFilter: Level.warning,             // Only send warning and higher to Loki
  timeout: 5000,                      // Request timeout in milliseconds
  basicAuth: 'username:password',     // Basic auth credentials
);
```

### Send-time labels and metadata

`sendContextBuilder` is called for each cached `EventMessage` immediately
before it is added to a Loki HTTP request. It can add stream labels or
structured metadata based on the event timestamp or the application's current
configuration. It does not modify the cached event or replace
`EventMessage.timestamp`.

```dart
final offlineThreshold = Duration(hours: 24);

final logger = LokiLogger(
  config: LokiConfig(
    host: 'https://loki.example.com',
    replaceTimestamp: false,
    batchQueueOptions: const ReliableBatchQueueOptions(
      storagePath: '/path/to/app/documents',
    ),
    sendContextBuilder: (event) {
      final eventTime = DateTime.fromMicrosecondsSinceEpoch(
        event.timestamp ~/ 1000,
        isUtc: true,
      );
      final age = DateTime.now().toUtc().difference(eventTime);

      if (age < offlineThreshold) {
        return const LokiSendContext(labels: {});
      }

      final utcHour =
          '${eventTime.year.toString().padLeft(4, '0')}-'
          '${eventTime.month.toString().padLeft(2, '0')}-'
          '${eventTime.day.toString().padLeft(2, '0')}'
          'T${eventTime.hour.toString().padLeft(2, '0')}Z';

      return LokiSendContext(
        labels: {'offline_hour': utcHour},
        metadata: {'sync_source': 'offline_cache'},
      );
    },
  ),
);
```

For this example, old events are grouped into values such as
`offline_hour="2026-11-27T06Z"` and
`offline_hour="2026-11-27T07Z"`. Records in separate UTC hours are sent as
separate Loki streams in the same push request. The original nanosecond
timestamp is preserved, so Grafana queries can still find the entry by its
event time.

Use `replaceTimestamp: false` when the original event time must be preserved.
Callback labels are merged over `EventMessage.labels`; callback metadata is
merged over `EventMessage.metadata`. Callback results should be deterministic
because a failed or retried HTTP request may prepare the same event again.

### Dynamic Label Management

You can add, remove, or reset labels at runtime. Reserve labels for stable
dimensions; use structured metadata for changing identifiers and context:

```dart
final logger = LokiLogger(
  config: LokiConfig(
    host: 'https://loki.example.com',
    labels: {'app': 'my_app', 'environment': 'production'},
  ),
);

// Add new labels (will be included in all subsequent logs)
logger.addLabels({
  'serverCode': 'irk',
});

logger.i('Server action logged'); // Includes app, environment, and serverCode

// Remove a specific label
logger.removeLabel('serverCode');

logger.i('Another action'); // Includes app and environment

// Reset all labels (removes all labels added via addLabels or config)
logger.resetLabels();

logger.i('Final action'); // No application labels
```

**Note:** Labels added via `addLabels()` persist across all subsequent log calls until removed or reset. You can also add one-time labels to individual log calls using the `customLabels` parameter:

```dart
logger.i('Special event', null, null, {'event_type': 'purchase'});
```

### Persistent structured metadata

Metadata is attached to each log entry, not to the Loki stream's label set. Use
it for values that change often, such as device, driver, or task identifiers.
Initial metadata can be set in `LokiConfig` and changed for subsequent entries:

```dart
final logger = LokiLogger(
  config: LokiConfig(
    host: 'https://loki.example.com',
    metadata: {'deviceId': 'device-123'},
    batchQueueOptions: const ReliableBatchQueueOptions(
      storagePath: '/path/to/app/documents',
    ),
  ),
);

await logger.init();
logger.addMetadata({'taskId': 'task-456'});
logger.i('Task started');

logger.removeMetadata('taskId');
logger.resetMetadata(); // Clears config and runtime metadata
await logger.dispose();
```

`addMetadata()` updates metadata for all later logs; `removeMetadata()` removes
one field. `resetMetadata()` clears all fields, including those from
`LokiConfig`. A per-call metadata map can be passed as the fifth optional
argument to `LokiLogger` shorthand methods, after `customLabels`. When both
global and per-call maps contain a key, the per-call value wins.

## Best Practices

1. **Configure Appropriate Log Levels**: Use different levels for development and production
2. **Use Batching in Production**: More efficient for high-volume logging
3. **Use labels for stable dimensions and metadata for changing context**
4. **Include Error Objects and Stack Traces**: For better debugging
5. **Dispose Resources**: Clean up when using LokiClient directly

## Credits

This package was inspired by the [logger](https://pub.dev/packages/logger) package for Dart, originally created by Simon Choi and further developed by Harm Aarts. Loki Logger extends the functionality with Grafana Loki integration while maintaining a similar API.

## License

This project is licensed under the MIT License - see the LICENSE file for details.