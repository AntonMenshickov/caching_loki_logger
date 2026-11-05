import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

class FakeLokiServer {
  final HttpServer _server;
  final List<Map<String, dynamic>> _requests = [];
  final List<int> _responseStatuses = [];
  final List<int?> _attemptResponseStatuses = [];
  final Queue<_ResponsePlan> _responsePlans = Queue<_ResponsePlan>();
  final StreamController<int> _attemptCounts =
      StreamController<int>.broadcast();
  final StreamController<int> _responseCounts =
      StreamController<int>.broadcast();
  final Completer<void> _closing = Completer<void>();

  FakeLokiServer._(this._server) {
    _server.listen((request) => unawaited(_handleRequest(request)));
  }

  static Future<FakeLokiServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return FakeLokiServer._(server);
  }

  String get host => 'http://${_server.address.address}:${_server.port}';

  List<Map<String, dynamic>> get requests =>
      List<Map<String, dynamic>>.unmodifiable(_requests);

  List<int> get responseStatuses => List<int>.unmodifiable(_responseStatuses);

  List<int?> get attemptResponseStatuses =>
      List<int?>.unmodifiable(_attemptResponseStatuses);

  List<String> get allMessages => [
        for (var index = 0; index < _requests.length; index++)
          ...messagesForRequest(index),
      ];

  List<String> messagesForRequest(int index) {
    final streams = _requests[index]['streams'] as List<dynamic>;
    return [
      for (final stream in streams)
        for (final value in stream['values'] as List<dynamic>)
          value[1] as String,
    ];
  }

  void respondWith(
    int statusCode, {
    Duration delay = Duration.zero,
  }) {
    _responsePlans.add(_ResponsePlan.respond(statusCode, delay));
  }

  void holdNextResponse() {
    _responsePlans.add(const _ResponsePlan.hold());
  }

  void closeNextConnection() {
    _responsePlans.add(const _ResponsePlan.disconnect());
  }

  Future<void> waitForAttemptCount(
    int count, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    if (_requests.length >= count) return;
    await _attemptCounts.stream
        .firstWhere((currentCount) => currentCount >= count)
        .timeout(timeout);
  }

  Future<void> waitForRequestCount(
    int count, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    if (_responseStatuses.length >= count) return;
    await _responseCounts.stream
        .firstWhere((currentCount) => currentCount >= count)
        .timeout(timeout);
  }

  Future<void> close() async {
    if (!_closing.isCompleted) _closing.complete();
    await _server.close(force: true);
    await _attemptCounts.close();
    await _responseCounts.close();
  }

  Future<void> _handleRequest(HttpRequest request) async {
    if (request.method != 'POST' || request.uri.path != '/loki/api/v1/push') {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }

    final body = await utf8.decoder.bind(request).join();
    final payload = jsonDecode(body) as Map<String, dynamic>;
    final attemptIndex = _requests.length;
    _requests.add(payload);
    _attemptResponseStatuses.add(null);
    _attemptCounts.add(_requests.length);

    final responsePlan = _responsePlans.isEmpty
        ? const _ResponsePlan.respond(HttpStatus.noContent, Duration.zero)
        : _responsePlans.removeFirst();

    if (responsePlan.disconnect) {
      final socket = await request.response.detachSocket(writeHeaders: false);
      socket.destroy();
      return;
    }

    int? statusCode = responsePlan.statusCode;
    if (responsePlan.hold) {
      final releaseResponse = Completer<int>();
      statusCode = await Future.any<int?>([
        releaseResponse.future,
        _closing.future.then((_) => null),
      ]);
      if (statusCode == null) return;
    } else if (responsePlan.delay > Duration.zero) {
      await Future<void>.delayed(responsePlan.delay);
    }

    request.response.statusCode = statusCode!;
    await request.response.close();
    _attemptResponseStatuses[attemptIndex] = statusCode;
    _responseStatuses.add(statusCode);
    _responseCounts.add(_responseStatuses.length);
  }
}

enum _ResponseMode { respond, hold, disconnect }

class _ResponsePlan {
  final _ResponseMode mode;
  final int? statusCode;
  final Duration delay;

  const _ResponsePlan.respond(this.statusCode, this.delay)
      : mode = _ResponseMode.respond;

  const _ResponsePlan.hold()
      : mode = _ResponseMode.hold,
        statusCode = null,
        delay = Duration.zero;

  const _ResponsePlan.disconnect()
      : mode = _ResponseMode.disconnect,
        statusCode = null,
        delay = Duration.zero;

  bool get hold => mode == _ResponseMode.hold;

  bool get disconnect => mode == _ResponseMode.disconnect;
}
