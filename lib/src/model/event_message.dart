class EventMessage {
  ///Timestamp in nanoseconds
  final int timestamp;
  final String message;
  final Map<String, String> labels;
  final Map<String, String>? metadata;

  EventMessage({
    required this.timestamp,
    required this.message,
    required this.labels,
    Map<String, String>? metadata,
  }) : metadata = metadata == null
            ? null
            : Map<String, String>.unmodifiable(metadata);

  EventMessage clone() => EventMessage(
        timestamp: timestamp,
        message: message,
        labels: labels,
        metadata: metadata,
      );

  Map<String, dynamic> toJson() => {
        "timestamp": timestamp,
        "message": message,
        "labels": labels,
        if (metadata != null) "metadata": Map<String, String>.of(metadata!),
      };

  factory EventMessage.fromJson(Map<String, dynamic> json) => EventMessage(
        timestamp: json['timestamp'] as int,
        message: json['message'] as String,
        labels: Map<String, String>.from(json['labels'] as Map? ?? {}),
        metadata: json['metadata'] == null
            ? null
            : Map<String, String>.from(json['metadata'] as Map),
      );
}
