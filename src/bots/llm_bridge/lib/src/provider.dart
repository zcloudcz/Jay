import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:calltype_bot/calltype_bot.dart' show SteerSupport;

/// An image of the current user turn (spec 2026-11-10-bot-media M4/M7).
/// Never stored: the history keeps only the turn's text placeholder.
class ChatImage {
  const ChatImage({
    required this.bytes,
    required this.mediaType,
    required this.name,
  });

  final Uint8List bytes;

  /// `image/jpeg`, `image/png`, `image/gif` or `image/webp`, from the
  /// magic bytes (see [sniffImageType]).
  final String mediaType;
  final String name;

  String get base64Data => base64Encode(bytes);

  /// File extension for [mediaType] (`png`, `jpg`, ...).
  String get extension => switch (mediaType) {
    'image/jpeg' => 'jpg',
    'image/png' => 'png',
    'image/gif' => 'gif',
    _ => 'webp',
  };

  @override
  String toString() => 'ChatImage($name, $mediaType, ${bytes.length} B)';
}

/// The image types every provider path accepts (Anthropic, OpenAI, Codex,
/// Claude Code all take these four).
const supportedImageTypes = {
  'image/jpeg',
  'image/png',
  'image/gif',
  'image/webp',
};

/// The image type of [bytes] from their magic bytes, or null when they are
/// none of [supportedImageTypes].
///
/// WHY not the declared MIME type: the APIs reject an image whose declared
/// `media_type` does not match its content, and the sender's MIME is only
/// a hint (a renamed file, `application/octet-stream`).
String? sniffImageType(List<int> bytes) {
  bool at(int offset, List<int> sig) {
    if (bytes.length < offset + sig.length) return false;
    for (var i = 0; i < sig.length; i++) {
      if (bytes[offset + i] != sig[i]) return false;
    }
    return true;
  }

  if (at(0, const [0xFF, 0xD8, 0xFF])) return 'image/jpeg';
  if (at(0, const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])) {
    return 'image/png';
  }
  if (at(0, ascii.encode('GIF87a')) || at(0, ascii.encode('GIF89a'))) {
    return 'image/gif';
  }
  if (at(0, ascii.encode('RIFF')) && at(8, ascii.encode('WEBP'))) {
    return 'image/webp';
  }
  return null;
}

/// One message of a conversation as the provider sees it.
class ChatTurn {
  const ChatTurn.user(this.text, {this.images = const []}) : role = 'user';
  const ChatTurn.assistant(this.text) : role = 'assistant', images = const [];

  /// `user` or `assistant` (the wire names of both APIs).
  final String role;
  final String text;

  /// Images of this turn; only the current user turn has any (history
  /// keeps the text placeholder, never the bytes).
  final List<ChatImage> images;

  /// What the history keeps: role and text, never [images].
  Map<String, String> toJson() => {'role': role, 'text': text};

  static ChatTurn? fromJson(Object? json) {
    if (json is! Map) return null;
    final text = json['text'];
    if (text is! String) return null;
    return switch (json['role']) {
      'user' => ChatTurn.user(text),
      'assistant' => ChatTurn.assistant(text),
      _ => null,
    };
  }

  @override
  bool operator ==(Object other) =>
      other is ChatTurn &&
      other.role == role &&
      other.text == text &&
      other.images.length == images.length;

  @override
  int get hashCode => Object.hash(role, text, images.length);

  @override
  String toString() => images.isEmpty
      ? '$role: $text'
      : '$role: $text (+${images.length} image)';
}

/// A provider failed. [message] is safe to show to the owner: it never
/// contains the API key or the request.
class LlmException implements Exception {
  const LlmException(this.message, {this.status, this.retryAfter});
  final String message;

  /// HTTP status, when the failure was an HTTP answer.
  final int? status;

  /// The server's `retry-after`, when it sent one.
  final Duration? retryAfter;

  bool get isRateLimit => status == 429;
  bool get isAuth => status == 401 || status == 403;

  @override
  String toString() => status == null
      ? 'LlmException: $message'
      : 'LlmException($status): $message';
}

/// Where answers come from. One [reply] call per incoming message.
abstract class LlmProvider {
  /// A short name for logs and `/help` ("Anthropic claude-sonnet-5-5").
  String get label;

  /// Answers the last (user) turn of [conversation], given [system] as the
  /// system prompt. Emits text pieces in order; providers that cannot
  /// stream emit the whole answer once. Errors are [LlmException]s.
  ///
  /// Cancelling the subscription aborts the request or kills the process.
  Stream<String> reply(List<ChatTurn> conversation, {required String system});

  Future<void> close();
}

/// One server-sent event.
class SseEvent {
  const SseEvent(this.event, this.data);
  final String? event;
  final String data;
}

/// Parses a `text/event-stream` body (WHATWG rules that matter here:
/// `event:`/`data:` fields, multi-line data joined by `\n`, blank line ends
/// an event, `:` comments ignored).
Stream<SseEvent> parseSse(Stream<List<int>> bytes) async* {
  String? event;
  final data = <String>[];
  await for (final raw
      in bytes
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())) {
    if (raw.isEmpty) {
      if (data.isNotEmpty) yield SseEvent(event, data.join('\n'));
      event = null;
      data.clear();
      continue;
    }
    if (raw.startsWith(':')) continue;
    final colon = raw.indexOf(':');
    final field = colon < 0 ? raw : raw.substring(0, colon);
    var value = colon < 0 ? '' : raw.substring(colon + 1);
    if (value.startsWith(' ')) value = value.substring(1);
    if (field == 'event') event = value;
    if (field == 'data') data.add(value);
  }
  if (data.isNotEmpty) yield SseEvent(event, data.join('\n'));
}

/// The model and effort ONE turn asks for (arch-steering-model.md 3.5),
/// null fields = the provider's configured defaults.
class RunChoice {
  const RunChoice({this.model, this.effort});
  final String? model;
  final String? effort;

  bool get isEmpty => model == null && effort == null;
}

const _runChoiceKey = #llmBridgeRunChoice;
const _steerChannelKey = #llmBridgeSteerChannel;

/// The [RunChoice] of the turn in progress, read by each provider when it
/// builds its request (null = defaults).
///
/// WHY a zone value instead of a parameter of [LlmProvider.reply]: turns of
/// different conversation keys run concurrently on the SAME provider
/// objects, wrappers (fallback chain, first-output guard, scrubbing) must
/// pass it through untouched, and the fallback chain must drop it for every
/// provider after the primary (3.5). A zone value does all three without
/// changing every implementation for one optional field.
RunChoice? get currentRunChoice => Zone.current[_runChoiceKey] as RunChoice?;

/// The [SteerChannel] of the turn in progress, or null.
SteerChannel? get currentSteerChannel =>
    Zone.current[_steerChannelKey] as SteerChannel?;

/// Runs [body] (a turn, or one provider call) with [choice] and [steer] as
/// the turn's values; null clears them for [body].
R withTurnValues<R>(
  R Function() body, {
  RunChoice? choice,
  SteerChannel? steer,
}) => runZoned(
  body,
  zoneValues: {_runChoiceKey: choice, _steerChannelKey: steer},
);

/// Where a provider that can take a further user message while it runs
/// (`native` steering, 3.3) plugs in its writer for the turn in progress.
class SteerChannel {
  Future<bool> Function(String text)? _writer;

  /// Set by the provider while its run can accept input; null after.
  set writer(Future<bool> Function(String text)? value) => _writer = value;

  /// A provider accepts input right now.
  bool get open => _writer != null;

  /// Hands [text] to the running provider; false = nothing accepts input
  /// now (not started, or the run is ending): the runtime queues instead.
  Future<bool> inject(String text) async {
    final w = _writer;
    if (w == null) return false;
    try {
      return await w(text);
    } catch (_) {
      return false;
    }
  }
}

/// A provider that states its steering level (3.3); every other provider
/// is `queue`, the level that is correct for any provider.
abstract interface class SteerCapable {
  SteerSupport get steerSupport;
}

/// What a steer does with [provider] now.
SteerSupport steerSupportOf(LlmProvider provider) => switch (provider) {
  final SteerCapable s => s.steerSupport,
  _ => SteerSupport.queue,
};

/// Shared plumbing of the HTTP providers and the image generator.
///
/// WHY dart:io instead of package:http or dio: a few POSTs with SSE bodies
/// do not justify another dependency in a bundle that strangers download.
abstract class HttpJsonClient {
  HttpJsonClient({HttpClient? client})
    : _client =
          client ??
          (HttpClient()..connectionTimeout = const Duration(seconds: 20));

  final HttpClient _client;

  /// POSTs [body] as JSON and returns the response, or throws
  /// [LlmException] for a non-2xx answer (with the provider's error text).
  Future<HttpClientResponse> postJson(
    Uri url,
    Map<String, String> headers,
    Object body,
  ) async {
    final HttpClientResponse response;
    try {
      final request = await _client.postUrl(url);
      request.headers.contentType = ContentType.json;
      headers.forEach(request.headers.set);
      request.add(utf8.encode(jsonEncode(body)));
      response = await request.close();
    } on SocketException catch (e) {
      throw LlmException('cannot reach ${url.host} (${e.message})');
    } on HandshakeException catch (e) {
      throw LlmException('TLS error with ${url.host} (${e.message})');
    } on HttpException catch (e) {
      throw LlmException('HTTP error with ${url.host} (${e.message})');
    }
    if (response.statusCode >= 200 && response.statusCode < 300) {
      return response;
    }
    final text = await _readSmall(response);
    throw LlmException(
      _errorMessage(text) ?? 'HTTP ${response.statusCode}',
      status: response.statusCode,
      retryAfter: _retryAfter(response.headers.value('retry-after')),
    );
  }

  static Future<String> _readSmall(HttpClientResponse response) async {
    final out = BytesBuilder(copy: false);
    await for (final chunk in response) {
      out.add(chunk);
      if (out.length > 64 * 1024) break;
    }
    return utf8.decode(out.takeBytes(), allowMalformed: true);
  }

  /// `{"error":{"message":...}}` (both vendors) or `{"error":"..."}`
  /// (several compatible servers).
  static String? _errorMessage(String body) {
    try {
      final json = jsonDecode(body);
      if (json is Map) {
        final error = json['error'];
        if (error is Map && error['message'] is String) {
          return error['message'] as String;
        }
        if (error is String) return error;
        if (json['message'] is String) return json['message'] as String;
      }
    } on FormatException {
      // Not JSON (a proxy's HTML page): the status says enough.
    }
    return null;
  }

  static Duration? _retryAfter(String? raw) {
    final seconds = int.tryParse(raw?.trim() ?? '');
    return seconds == null || seconds < 0 ? null : Duration(seconds: seconds);
  }

  /// Reads a whole JSON response of at most [maxBytes].
  static Future<Object?> readJson(
    HttpClientResponse response, {
    int maxBytes = 64 << 20,
  }) async {
    final out = BytesBuilder(copy: false);
    await for (final chunk in response) {
      out.add(chunk);
      if (out.length > maxBytes) {
        throw const LlmException('response too large');
      }
    }
    try {
      return jsonDecode(utf8.decode(out.takeBytes(), allowMalformed: true));
    } on FormatException {
      throw const LlmException('response is not JSON');
    }
  }

  Future<void> close() async => _client.close(force: true);
}

/// Base of the two chat providers (Anthropic, OpenAI-compatible).
abstract class HttpLlmProvider extends HttpJsonClient
    implements LlmProvider, SteerCapable {
  HttpLlmProvider({super.client});

  /// One request per turn: a steer restarts the turn with both messages
  /// (3.3; nothing is in flight that could take more input).
  @override
  SteerSupport get steerSupport => SteerSupport.restart;
}
