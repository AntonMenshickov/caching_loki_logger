# Loki Logger Documentation

## Overview

Loki Logger is a powerful logging solution for Dart and Flutter applications with Grafana Loki integration. It provides a flexible architecture that allows you to use its components together or separately based on your needs.

This documentation covers the two main classes:

1. **LokiLogger**: A complete logging solution that handles local logging with formatting and filtering
2. **LokiClient**: A dedicated client for sending logs to a Grafana Loki server

## LokiLogger Class

`LokiLogger` is the main class that brings together filtering, printing, and output functionality for logging.

### Class Structure

```dart
class LokiLogger {
  static Level level = Level.info;
  final LogFilter filter;
  final LogPrinter printer;
  final LogOutput output;
  final String? name;
  final String? isolateLabel;
  final LokiConfig? config;
  
  // Constructor and methods...
}
```

### Properties

- **level**: Static default threshold used by the local log filter
- **filter**: Determines which events reach the local printer and output
- **printer**: Formats log events into strings
- **output**: Handles where the formatted logs are sent (e.g., console)
- **name**: Optional name for the logger instance
- **isolateLabel**: Optional source name shown in local output and added to
  structured Loki metadata as `isolate`
- **config**: Optional configuration for connecting to a Loki server

The local `filter` only controls printer/output. Loki delivery has an independent
minimum level configured by `LokiConfig.logFilter`.

### Constructor

```dart
LokiLogger({
  String? name,
  String? isolateLabel,
  LokiConfig? config,
  LogFilter? filter,
  LogPrinter? printer,
  LogOutput? output,
});
```

The constructor allows you to customize all aspects of the logger. If not specified, it uses sensible defaults:
- A level filter based on the global level
- A pretty printer for formatted console output
- Console output for displaying logs

### Logging Methods

LokiLogger provides convenient shorthand methods for different log levels:

```dart
void t(String message, [Object? error, StackTrace? stackTrace]) // Trace
void d(String message, [Object? error, StackTrace? stackTrace]) // Debug
void i(String message, [Object? error, StackTrace? stackTrace]) // Info
void w(String message, [Object? error, StackTrace? stackTrace]) // Warning
void e(String message, [Object? error, StackTrace? stackTrace]) // Error
void f(String message, [Object? error, StackTrace? stackTrace]) // Fatal
```

All these methods call the main `log` method with the appropriate level.

### Main Log Method

```dart
void log(
  Level level,
  String message, [
  Object? error,
  StackTrace? stackTrace,
  Map<String, String>? customLabels,
  Map<String, String>? metadata,
])
```

This method:
1. Creates a `LogEvent` with all the provided information
2. Applies the local filter, then formats and sends accepted events to the output
3. If a Loki configuration is provided, forwards the event to Loki independently
   of the local filter; `LokiConfig.logFilter` controls Loki delivery

## LokiClient Class

`LokiClient` is responsible for sending logs to a Grafana Loki server. It can be used independently or as part of the `LokiLogger`.

### Class Structure

```dart
class LokiClient {
  final LokiConfig config;
  late final ReliableBatchQueue _batchQueue;
  final Map<String, String> _labels = {};
  final Map<String, String> _metadata = {};
  
  // Constructor and methods...
}
```

### Properties

- **config**: Configuration for connecting to the Loki server
- **_batchQueue**: Persistent queue for batched logs

### Constructor

```dart
LokiClient({required this.config});
```

Call `init()` to open the persistent queue. Its batch size and flush interval
are configured through `LokiConfig.batchQueueOptions`.

### Log Method

```dart
void log({
  required Level level,
  required String message,
  Object? error,
  StackTrace? stackTrace,
  DateTime? time,
  String? loggerName,
  Map<String, String>? customLabels,
  Map<String, String>? metadata,
})
```

This method:
1. Drops events below `LokiConfig.logFilter`, if configured
2. Formats the message with the error and stack trace, if provided
3. Creates a timestamped entry and adds it to the reliable batch queue

### Other Methods

- **init**: Opens and initializes the persistent batch queue
- **addLabels**, **removeLabel**, **resetLabels**: Manage labels for later entries
- **addMetadata**, **removeMetadata**, **resetMetadata**: Manage metadata for later entries
- **flush**, **flushMemoryBuffer**, **setAutoFlush**: Control queued log delivery
- **close**, **dispose**: Close the queue and its database

## LokiConfig Class

`LokiConfig` contains all the configuration options for connecting to a Loki server.

### Properties

- **host**: URL for the Grafana Loki server (required)
- **batchQueueOptions**: Required queue configuration, including batch size,
  flush interval, storage path, and retry persistence
- **replaceTimestamp**: Whether to replace log timestamps with current time (default: true)
- **labels**: Stream labels to attach to all logs (optional; keep these stable)
- **metadata**: Structured metadata to attach to every log entry (optional)
- **logFilter**: Optional minimum `Level` to send to Loki; it does not affect
  local log output
- **timeout**: Timeout for requests to Grafana Loki in milliseconds (optional)
- **basicAuth**: Basic authentication credentials to access Loki over HTTP (optional)
- **bearerToken**: Bearer token for Loki HTTP authentication (optional)

### Send-time labels and metadata

`sendContextBuilder` receives the cached `EventMessage` immediately before it
is sent. The callback can inspect `event.timestamp` and return additional
labels and metadata:

```dart
typedef LokiSendContextBuilder =
    LokiSendContext Function(EventMessage event);

class LokiSendContext {
  const LokiSendContext({
    this.labels,
    this.metadata,
  });

  final Map<String, String>? labels;
  final Map<String, String>? metadata;
}
```

The callback is useful for offline-cached logs that must be split into
UTC-hour streams:

```dart
const offlineThreshold = Duration(hours: 24);

LokiConfig(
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
);
```

Merging behavior:

- Added labels are merged over labels already stored in `EventMessage`.
- Added metadata is merged over metadata already stored in `EventMessage`.
- If callback labels or metadata contain the same key as the event, callback
  values win.
- `EventMessage.timestamp`, `EventMessage.message`, and the cache record remain
  unchanged.
- One HTTP push may contain separate streams for different UTC hours.
- The callback is not applied while the event is being logged or cached. It is
  applied only while preparing the push request.
- Callback logic should be deterministic because retries prepare the same
  cached event again.

## Usage Scenarios

### Scenario 1: Using LokiLogger for Local Logging Only

If you only need local logging without sending logs to a Loki server:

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

// Log messages at different levels
logger.d('This is a debug message');
logger.i('Application started');
logger.w('Something might be wrong');

try {
  // Simulate an error
  throw Exception('Something went wrong');
} catch (e, stackTrace) {
  // Log the error with stack trace
  logger.e('An error occurred', e, stackTrace);
}
```

In this scenario, logs will only be printed to the console with the specified formatting.

### Scenario 2: Using LokiClient Directly with an Existing Logging System

If you already have a logging system and just want to add Loki integration:

```dart
// Create a Loki client
final lokiClient = LokiClient(
  config: LokiConfig(
    host: 'https://loki.example.com',
    labels: {'app': 'my_app', 'environment': 'production'},
    metadata: {'deviceId': 'device-123'},
    batchQueueOptions: const ReliableBatchQueueOptions(
      storagePath: '/path/to/app/documents',
      batchSize: 500,
      flushInterval: Duration(seconds: 10),
    ),
    basicAuth: 'username:password',
  ),
);

// Log directly to Loki
lokiClient.log(
  level: Level.info,
  message: 'User logged in',
  metadata: {'user_id': '12345'},
);

// Don't forget to dispose when done
await lokiClient.dispose();
```

This approach allows you to integrate Loki with any existing logging framework by calling the `log` method directly.

### Scenario 3: Using LokiLogger with Loki Integration

For a complete solution that handles both local logging and sending to Loki:

```dart
final logger = LokiLogger(
  name: 'AppLogger',
  config: LokiConfig(
    host: 'https://loki.example.com',
    labels: {'app': 'my_app', 'environment': 'production'},
    metadata: {'deviceId': 'device-123'},
    batchQueueOptions: const ReliableBatchQueueOptions(
      storagePath: '/path/to/app/documents',
      batchSize: 500,
      flushInterval: Duration(seconds: 10),
    ),
    basicAuth: 'username:password',
  ),
  printer: PrettyPrinter(
    methodCount: 2,
    errorMethodCount: 8,
    lineLength: 120,
    colors: true,
    printEmojis: true,
    printTime: true,
  ),
);

// Log messages at different levels
logger.d('This is a debug message');
logger.i('Application started');
logger.w('Something might be wrong');

try {
  // Simulate an error
  throw Exception('Something went wrong');
} catch (e, stackTrace) {
  // Log the error with stack trace
  logger.e('An error occurred', e, stackTrace);
}
```

In this scenario, logs will be both printed to the console and sent to the Loki server.

## Best Practices

### 1. Configure Appropriate Log Levels

Set the global log level based on your environment:

```dart
// In development
LokiLogger.level = Level.debug;

// In production
LokiLogger.level = Level.info;
```

### 2. Use Batching for Production

Batching logs is more efficient for production environments:

```dart
final config = LokiConfig(
  host: 'https://loki.example.com',
  batchQueueOptions: const ReliableBatchQueueOptions(
    storagePath: '/path/to/app/documents',
    batchSize: 500,
    flushInterval: Duration(seconds: 10),
  ),
);
```

### 3. Use Labels for Stable Dimensions and Metadata for Changing Context

Use labels to add context to your logs:

```dart
// Global labels for all logs
final config = LokiConfig(
  host: 'https://loki.example.com',
  labels: {'app': 'my_app', 'version': '1.0.0'},
);

// Per-entry metadata for changing identifiers
logger.log(
  Level.info,
  'User action',
  null,
  null,
  null,
  {'user_id': '12345', 'action': 'login'},
);
```

Metadata can also be maintained as logger context and attached to every
subsequent entry:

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

logger.addMetadata({'taskId': 'task-456'});
logger.i('Task started');
logger.removeMetadata('taskId');
logger.resetMetadata(); // Clears configured and runtime metadata
```

`addMetadata()` updates the context for subsequent logs, `removeMetadata()`
removes one field, and `resetMetadata()` clears all fields, including those
initially set in `LokiConfig`. Per-entry metadata overrides matching context
keys. Metadata is sent with each entry and does not add labels to the Loki
stream.

### 4. Properly Handle Errors

Always include error objects and stack traces when logging errors:

```dart
try {
  // Some operation that might fail
} catch (e, stackTrace) {
  logger.e('Operation failed', e, stackTrace);
}
```

### 5. Dispose Resources

If you're using the LokiClient directly, make sure to dispose it when done:

```dart
// When your application is shutting down
lokiClient.dispose();
```

## Conclusion

Loki Logger provides a flexible logging solution that can be adapted to various use cases. Whether you need a simple local logging system or a complete solution with Loki integration, you can configure the components to meet your specific requirements.

By understanding the different components and how they interact, you can create a logging strategy that works best for your application.