import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../../foundation/cancellation.dart';
import '../../../foundation/secret.dart';
import '../domain/model.dart';
import 'sse.dart';

const _messageLimit = 1024 * 1024;
const _argumentLimit = 64 * 1024;
final _toolName = RegExp(r'^[A-Za-z0-9_-]{1,64}$');
final _callId = RegExp(r'^[A-Za-z0-9_-]{1,256}$');

/// Owns only model HTTP requests. Construction does not open a connection or read a key.
class HttpModelProvider implements ModelProvider {
  HttpModelProvider({
    required this.readKey,
    HttpClient Function()? clientFactory,
    this.idleTimeout = const Duration(seconds: 120),
  }) : _clientFactory = clientFactory ?? HttpClient.new;

  final Future<Secret?> Function(String identity) readKey;
  final HttpClient Function() _clientFactory;
  final Duration idleTimeout;
  final _active = <_RequestLife>{};
  var _closed = false;

  @override
  Stream<ModelEvent> stream(ModelRequest request, CancellationToken cancel) async* {
    if (_closed || cancel.isCancelled) throw const ModelFailure('cancelled');
    final prepared = _prepareModelRequest(request);
    if (prepared.inputBytes > ModelInputBudget.availableBytes(request.profile)) throw const ModelFailure('inputLimit');
    final body = prepared.body;
    final life = _RequestLife(cancel, idleTimeout);
    var complete = false;
    _active.add(life);
    try {
      final key = await life.wait(readKey(request.profile.identity));
      life.check();
      final value = key?.use();
      if (value != null &&
          (value.trim().isEmpty || value.length > 8192 || RegExp(r'[\x00-\x20\x7f-\x9f]').hasMatch(value))) {
        throw const ModelFailure('invalidModelKey');
      }
      final client = _clientFactory();
      life.client = client;
      client.connectionTimeout = idleTimeout;
      final outgoing = await life.wait(client.postUrl(request.profile.requestUri));
      life.check();
      outgoing.followRedirects = false;
      outgoing.maxRedirects = 0;
      outgoing.headers.contentType = ContentType.json;
      outgoing.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
      if (request.profile.protocol == ModelProtocol.anthropic) {
        outgoing.headers.set('anthropic-version', '2023-06-01');
        if (value != null) outgoing.headers.set('x-api-key', value);
      } else if (value != null) {
        outgoing.headers.set(HttpHeaders.authorizationHeader, 'Bearer $value');
      }
      outgoing.contentLength = body.length;
      outgoing.add(body);
      final response = await life.wait(outgoing.close());
      life.check();
      if (response.statusCode != HttpStatus.ok) {
        throw ModelFailure(
          'modelHttpError',
          statusCode: response.statusCode,
          retryAfter: _retryAfter(response.headers),
        );
      }
      if (response.headers.contentType?.mimeType.toLowerCase() != 'text/event-stream') {
        throw const ModelFailure('invalidModelContentType');
      }
      final allowedTools = {for (final tool in request.tools) tool.name};
      await for (final event in decodeModelStream(request.profile, life.watch(response))) {
        life.check();
        if (event is ModelMessageComplete && event.message.calls.any((call) => !allowedTools.contains(call.name))) {
          throw const ModelFailure('unrequestedModelTool');
        }
        if (event is ModelMessageComplete) complete = true;
        yield event;
      }
    } on ModelFailure {
      life.check();
      rethrow;
    } on Object {
      life.check();
      throw const ModelFailure('modelNetworkError');
    } finally {
      if (!complete) life.abort('cancelled');
      life.dispose();
      _active.remove(life);
    }
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    for (final life in _active.toList()) {
      life.abort('cancelled');
    }
  }

  static Duration? _retryAfter(HttpHeaders headers) {
    final raw = headers.value(HttpHeaders.retryAfterHeader);
    if (raw == null || raw.length > 128) return null;
    final seconds = int.tryParse(raw);
    if (seconds != null) return Duration(seconds: seconds.clamp(0, 86400));
    try {
      final duration = HttpDate.parse(raw).difference(DateTime.now().toUtc());
      return Duration(seconds: duration.inSeconds.clamp(0, 86400));
    } on Object {
      return null;
    }
  }
}

class _CancelWatch {
  void Function()? action;
  void fire() => action?.call();
}

class _RequestLife {
  _RequestLife(CancellationToken cancel, this.timeout) {
    final watch = _watch;
    watch.action = () => abort('cancelled');
    unawaited(cancel.whenCancelled.then((_) => watch.fire()));
    touch();
    if (cancel.isCancelled) abort('cancelled');
  }

  final Duration timeout;
  final _watch = _CancelWatch();
  final _aborted = Completer<void>();
  HttpClient? client;
  Timer? _timer;
  String? _failure;

  void touch() {
    _timer?.cancel();
    _timer = Timer(timeout, () => abort('modelTimedOut'));
  }

  void abort(String code) {
    if (_failure != null) return;
    _failure = code;
    _timer?.cancel();
    client?.close(force: true);
    _aborted.complete();
  }

  void check() {
    if (_failure case final failure?) throw ModelFailure(failure);
  }

  Future<T> wait<T>(Future<T> pending) async {
    check();
    late final T value;
    try {
      value = await Future.any<T>([
        pending,
        _aborted.future.then<T>((_) => throw ModelFailure(_failure ?? 'cancelled')),
      ]);
    } on Object {
      check();
      rethrow;
    }
    check();
    touch();
    return value;
  }

  Stream<List<int>> watch(Stream<List<int>> incoming) {
    late StreamController<List<int>> controller;
    StreamSubscription<List<int>>? subscription;
    var finished = false;
    void finish([Object? error, StackTrace? stack]) {
      if (finished) return;
      finished = true;
      if (error != null) controller.addError(error, stack);
      unawaited(controller.close());
      unawaited(subscription?.cancel());
    }

    controller = StreamController<List<int>>(
      sync: true,
      onListen: () {
        subscription = incoming.listen(
          (bytes) {
            if (finished) return;
            touch();
            controller.add(bytes);
          },
          onError: (Object error, StackTrace stack) => finish(error, stack),
          onDone: () => finish(),
        );
        unawaited(_aborted.future.then((_) => finish(ModelFailure(_failure ?? 'cancelled'))));
      },
      onPause: () => subscription?.pause(),
      onResume: () => subscription?.resume(),
      onCancel: () {
        finished = true;
        return subscription?.cancel();
      },
    );
    return controller.stream;
  }

  void dispose() {
    _watch.action = null;
    _timer?.cancel();
    client?.close(force: true);
    client = null;
  }
}

/// Kept in the adapter: callers cannot fabricate or inspect protocol continuation.
class _AnthropicContinuation {
  _AnthropicContinuation(this.identity, this.blocks, String text, List<ModelCall> calls)
    : fingerprint = jsonEncode([
        text,
        for (final call in calls) [call.id, call.name, call.arguments],
      ]);
  final String identity;
  final List<Map<String, Object?>> blocks;
  final String fingerprint;

  bool matches(ModelMessage message) =>
      fingerprint ==
      jsonEncode([
        message.text,
        for (final call in message.calls) [call.id, call.name, call.arguments],
      ]);
}

/// Text-equivalent context bytes, including image tokens rather than their base64 payload.
int estimateModelRequestBytes(ModelRequest request) {
  try {
    return _prepareModelRequest(request).inputBytes;
  } on ModelFailure catch (error) {
    if (error.code == 'modelContextTooLarge') return ModelInputBudget.availableBytes(request.profile) + 1;
    rethrow;
  }
}

({Map<String, Object?> encoded, List<int> body, int inputBytes}) _prepareModelRequest(ModelRequest request) {
  final encoded = _encodeModelRequest(request);
  final body = utf8.encode(jsonEncode(encoded));
  if (body.length > ModelInputBudget.maxWireBytes) throw const ModelFailure('modelContextTooLarge');
  var inputBytes = body.length;
  for (final message in request.messages) {
    for (final attachment in message.attachments.where((value) => value.isImage)) {
      // Canonical base64 is ASCII and needs no JSON escaping; retain all surrounding metadata.
      inputBytes += ModelInputBudget.imageBytes(attachment) - attachment.content.length;
    }
  }
  return (encoded: encoded, body: body, inputBytes: inputBytes);
}

// Fixed compatibility set from the official thinking table; aliases outside it use model defaults.
const _adaptiveThinkingModels = {
  'claude-opus-5-5',
  'claude-sonnet-5-5',
  'claude-haiku-5-5',
  'claude-fable-5-2',
  'claude-mythos-5-2',
  'claude-fable-5-1',
  'claude-mythos-5-1',
  'claude-fable-5',
  'claude-mythos-5',
  'claude-opus-5',
  'claude-sonnet-5',
  'claude-opus-4-8',
  'claude-opus-4-7',
  'claude-opus-4-6',
  'claude-sonnet-4-6',
  'claude-mythos-preview',
};

Map<String, Object?> _anthropicReasoning(ModelProfile profile) {
  if (profile.reasoningEffort == ReasoningEffort.modelDefault) return const {};
  if (profile.reasoningEffort == ReasoningEffort.off) {
    return const {
      'thinking': {'type': 'disabled'},
    };
  }
  if (!_adaptiveThinkingModels.contains(profile.model)) throw const ModelFailure('unsupportedReasoning');
  return {
    'thinking': {'type': 'adaptive', 'display': 'summarized'},
    'output_config': {'effort': profile.reasoningEffort.name},
  };
}

// DeepSeek ignores reasoning_effort "none"; its own switch is the thinking object.
bool _deepSeekOff(ModelProfile profile) =>
    profile.reasoningEffort == ReasoningEffort.off && profile.model.toLowerCase().contains('deepseek');

String _openAiEffort(ReasoningEffort effort) => effort == ReasoningEffort.off ? 'none' : effort.name;

Map<String, Object?> encodeModelRequest(ModelRequest request) => _prepareModelRequest(request).encoded;

Map<String, Object?> _encodeModelRequest(ModelRequest request) {
  if (request.messages.isEmpty ||
      request.messages.length > 200 ||
      request.tools.length > 64 ||
      (!request.profile.tools && request.tools.isNotEmpty)) {
    throw const ModelFailure('invalidModelRequest');
  }
  final names = <String>{};
  for (final tool in request.tools) {
    if (!_toolName.hasMatch(tool.name) ||
        !names.add(tool.name) ||
        tool.description.length > 4096 ||
        utf8.encode(jsonEncode(tool.schema)).length > _argumentLimit) {
      throw const ModelFailure('invalidModelRequest');
    }
  }
  _validateMessages(request.messages, request.profile);
  return switch (request.profile.protocol) {
    ModelProtocol.anthropic => {
      'model': request.profile.model,
      'system': request.system,
      'max_tokens': request.profile.maxOutputTokens,
      ..._anthropicReasoning(request.profile),
      'stream': true,
      'messages': _anthropicMessages(request.messages, request.profile),
      if (request.tools.isNotEmpty)
        'tools': [
          for (final tool in request.tools)
            {'name': tool.name, 'description': tool.description, 'input_schema': tool.schema},
        ],
    },
    ModelProtocol.openai => {
      'model': request.profile.model,
      if (request.profile.reasoningEffort == ReasoningEffort.modelDefault)
        'max_tokens': request.profile.maxOutputTokens
      else if (_deepSeekOff(request.profile)) ...{
        'max_tokens': request.profile.maxOutputTokens,
        'thinking': {'type': 'disabled'},
      } else ...{
        'max_completion_tokens': request.profile.maxOutputTokens,
        'reasoning_effort': _openAiEffort(request.profile.reasoningEffort),
      },
      'stream': true,
      'stream_options': {'include_usage': true},
      'messages': [
        if (request.system.isNotEmpty) {'role': 'system', 'content': request.system},
        for (final message in request.messages)
          {
            'role': message.role.name,
            'content': message.attachments.isEmpty ? message.text : _attachmentContent(message, ModelProtocol.openai),
            if (message.role == ModelRole.tool) 'tool_call_id': message.toolCallId,
            if (message.calls.isNotEmpty)
              'tool_calls': [
                for (final call in message.calls)
                  {
                    'id': call.id,
                    'type': 'function',
                    'function': {'name': call.name, 'arguments': jsonEncode(call.arguments)},
                  },
              ],
          },
      ],
      if (request.tools.isNotEmpty)
        'tools': [
          for (final tool in request.tools)
            {
              'type': 'function',
              'function': {'name': tool.name, 'description': tool.description, 'parameters': tool.schema},
            },
        ],
    },
    ModelProtocol.responses => {
      'model': request.profile.model,
      if (request.system.isNotEmpty) 'instructions': request.system,
      'max_output_tokens': request.profile.maxOutputTokens,
      if (request.profile.reasoningEffort != ReasoningEffort.modelDefault)
        'reasoning': {'effort': _openAiEffort(request.profile.reasoningEffort)},
      'stream': true,
      'store': false,
      'input': _responsesInput(request.messages),
      if (request.tools.isNotEmpty)
        'tools': [
          for (final tool in request.tools)
            {
              'type': 'function',
              'name': tool.name,
              'description': tool.description,
              'parameters': tool.schema,
              'strict': false,
            },
        ],
    },
  };
}

// Stateless replay: calls carry no item ids, so reasoning items need not be sent back.
List<Map<String, Object?>> _responsesInput(List<ModelMessage> messages) => [
  for (final message in messages)
    if (message.role == ModelRole.tool)
      {'type': 'function_call_output', 'call_id': message.toolCallId, 'output': message.text}
    else ...[
      if (message.text.isNotEmpty || message.role == ModelRole.user)
        {
          'role': message.role.name,
          'content': message.attachments.isEmpty ? message.text : _attachmentContent(message, ModelProtocol.responses),
        },
      for (final call in message.calls)
        {'type': 'function_call', 'call_id': call.id, 'name': call.name, 'arguments': jsonEncode(call.arguments)},
    ],
];

void _validateMessages(List<ModelMessage> messages, ModelProfile profile) {
  final pending = <String>{};
  final seen = <String>{};
  var bytes = 0, attachmentBytes = 0;
  for (final message in messages) {
    bytes += utf8.encode(message.text).length;
    attachmentBytes += message.attachments.fold(
      0,
      (size, value) => size + (value.isImage ? value.content.length : value.bytes),
    );
    if (attachmentBytes > ModelInputBudget.maxWireBytes) throw const ModelFailure('modelContextTooLarge');
    if (message.attachments.isNotEmpty && message.role != ModelRole.user) {
      throw const ModelFailure('invalidModelRequest');
    }
    if (message.calls.length > 8 ||
        (message.calls.isNotEmpty && message.role != ModelRole.assistant) ||
        (message.role != ModelRole.tool && message.toolCallId != null)) {
      throw const ModelFailure('invalidModelRequest');
    }
    if (message.opaque case final continuation?) {
      if (message.role != ModelRole.assistant ||
          profile.protocol != ModelProtocol.anthropic ||
          continuation is! _AnthropicContinuation ||
          continuation.identity != profile.identity ||
          !continuation.matches(message)) {
        throw const ModelFailure('invalidModelContinuation');
      }
      bytes += utf8.encode(jsonEncode(continuation.blocks)).length;
    }
    if (message.role == ModelRole.tool) {
      if (!pending.remove(message.toolCallId)) throw const ModelFailure('invalidToolPairing');
    } else if (pending.isNotEmpty) {
      throw const ModelFailure('invalidToolPairing');
    }
    for (final call in message.calls) {
      final argumentBytes = utf8.encode(jsonEncode(call.arguments)).length;
      if (!_callId.hasMatch(call.id) ||
          !_toolName.hasMatch(call.name) ||
          !seen.add(call.id) ||
          argumentBytes > _argumentLimit) {
        throw const ModelFailure('invalidModelRequest');
      }
      pending.add(call.id);
      bytes += argumentBytes;
    }
    if (bytes > ModelInputBudget.maxMessageBytes) throw const ModelFailure('modelContextTooLarge');
  }
  if (pending.isNotEmpty) throw const ModelFailure('invalidToolPairing');
}

List<Map<String, Object?>> _attachmentContent(ModelMessage message, ModelProtocol protocol) {
  final textType = protocol == ModelProtocol.responses ? 'input_text' : 'text';
  return [
    if (message.text.isNotEmpty) {'type': textType, 'text': message.text},
    for (final attachment in message.attachments) ...[
      {
        'type': textType,
        'text': jsonEncode({
          'attachment': attachment.description,
          'untrustedData': true,
          if (!attachment.isImage && !attachment.isReference) 'text': attachment.content,
        }),
      },
      if (attachment.isImage)
        switch (protocol) {
          ModelProtocol.anthropic => {
            'type': 'image',
            'source': {'type': 'base64', 'media_type': attachment.mediaType, 'data': attachment.content},
          },
          ModelProtocol.openai => {
            'type': 'image_url',
            'image_url': {'url': 'data:${attachment.mediaType};base64,${attachment.content}'},
          },
          ModelProtocol.responses => {
            'type': 'input_image',
            'image_url': 'data:${attachment.mediaType};base64,${attachment.content}',
          },
        },
    ],
  ];
}

List<Map<String, Object?>> _anthropicMessages(List<ModelMessage> messages, ModelProfile profile) {
  final encoded = <Map<String, Object?>>[];
  for (final message in messages) {
    if (message.role == ModelRole.tool) {
      final result = <String, Object?>{
        'type': 'tool_result',
        'tool_use_id': message.toolCallId,
        'content': message.text,
        'is_error': message.isError,
      };
      if (encoded.lastOrNull?['role'] == 'user' &&
          (encoded.last['content'] as List).firstOrNull is Map &&
          ((encoded.last['content'] as List).first as Map)['type'] == 'tool_result') {
        (encoded.last['content'] as List).add(result);
      } else {
        encoded.add({
          'role': 'user',
          'content': [result],
        });
      }
      continue;
    }
    final continuation = message.opaque;
    final content = continuation is _AnthropicContinuation
        ? continuation.blocks
        : <Map<String, Object?>>[
            ..._attachmentContent(message, ModelProtocol.anthropic),
            for (final call in message.calls)
              {'type': 'tool_use', 'id': call.id, 'name': call.name, 'input': call.arguments},
          ];
    encoded.add({'role': message.role.name, 'content': content});
  }
  return encoded;
}

Stream<ModelEvent> decodeModelStream(ModelProfile profile, Stream<List<int>> bytes) async* {
  final _ProtocolParser parser = switch (profile.protocol) {
    ModelProtocol.anthropic => _AnthropicParser(
      profile.identity,
      summarize: !{ReasoningEffort.modelDefault, ReasoningEffort.off}.contains(profile.reasoningEffort),
    ),
    ModelProtocol.openai => _OpenAiParser(),
    ModelProtocol.responses => _ResponsesParser(),
  };
  try {
    await for (final event in decodeSse(bytes)) {
      // Some compatible services send blank data lines as keep-alives.
      if (event.data.trim().isEmpty) continue;
      for (final result in parser.add(event)) {
        yield result;
      }
      if (parser.complete) return;
    }
    throw const ModelFailure('incompleteModelStream');
  } on ModelFailure {
    rethrow;
  } on Object {
    throw const ModelFailure('invalidModelStream');
  }
}

abstract class _ProtocolParser {
  var complete = false;
  var bytes = 0;
  Iterable<ModelEvent> add(SseEvent event);
  void count(Object? value) {
    bytes += utf8.encode(value is String ? value : jsonEncode(value)).length;
    if (bytes > _messageLimit) throw const ModelFailure('modelMessageTooLarge');
  }

  Map<String, Object?> object(String value) {
    final decoded = jsonDecode(value);
    if (decoded is! Map<String, dynamic>) throw const ModelFailure('invalidModelStream');
    return decoded;
  }
}

class _AnthropicBlock {
  _AnthropicBlock(this.value);
  final Map<String, Object?> value;
  final arguments = StringBuffer();
  var closed = false;
  var argumentBytes = 0;
}

class _AnthropicParser extends _ProtocolParser {
  _AnthropicParser(this.identity, {required this.summarize});
  final String identity;
  final bool summarize;
  final blocks = <_AnthropicBlock>[];
  var started = false;
  String? reason;

  @override
  Iterable<ModelEvent> add(SseEvent event) sync* {
    if (event.event == 'ping') return;
    if (event.event == 'error') throw const ModelFailure('modelStreamError');
    final value = object(event.data);
    final type = value['type'];
    if (event.event != null && event.event != type) throw const ModelFailure('invalidModelStream');
    if (type == 'message_start') {
      final message = value['message'];
      if (started ||
          message is! Map ||
          message['role'] != 'assistant' ||
          message['content'] is! List ||
          (message['content'] as List).isNotEmpty) {
        throw const ModelFailure('invalidModelStream');
      }
      started = true;
      final usage = message['usage'];
      if (usage is Map) yield _usage(usage, anthropic: true);
      return;
    }
    if (!started || complete) throw const ModelFailure('invalidModelStream');
    if (type == 'content_block_start') {
      final index = value['index'];
      final block = value['content_block'];
      if (reason != null || index != blocks.length || block is! Map<String, dynamic> || blocks.length >= 64) {
        throw const ModelFailure('invalidModelStream');
      }
      final copy = Map<String, Object?>.from(block);
      switch (copy['type']) {
        case 'text':
          if (copy['text'] is! String) throw const ModelFailure('invalidModelStream');
          if ((copy['text'] as String).isNotEmpty) yield ModelTextDelta(copy['text'] as String);
        case 'tool_use':
          if (copy['id'] is! String ||
              !_callId.hasMatch(copy['id'] as String) ||
              copy['name'] is! String ||
              !_toolName.hasMatch(copy['name'] as String) ||
              copy['input'] is! Map) {
            throw const ModelFailure('invalidModelStream');
          }
        case 'thinking':
          // Compatible endpoints may omit the signature; an empty one is replayed as received.
          copy['signature'] ??= '';
          if (copy['thinking'] is! String || copy['signature'] is! String) {
            throw const ModelFailure('invalidModelStream');
          }
          yield ModelReasoningDelta(summarize ? copy['thinking'] as String : '');
        case 'redacted_thinking':
          if (copy['data'] is! String) throw const ModelFailure('invalidModelStream');
          yield const ModelReasoningDelta();
        default:
          throw const ModelFailure('unsupportedModelContent');
      }
      count(copy);
      blocks.add(_AnthropicBlock(copy));
      return;
    }
    if (type == 'content_block_delta' || type == 'content_block_stop') {
      final index = value['index'];
      if (reason != null || index is! int || index < 0 || index >= blocks.length || blocks[index].closed) {
        throw const ModelFailure('invalidModelStream');
      }
      final block = blocks[index];
      if (type == 'content_block_stop') {
        block.closed = true;
        if (block.value['type'] == 'tool_use') {
          if (block.arguments.isNotEmpty) {
            if ((block.value['input'] as Map).isNotEmpty) throw const ModelFailure('invalidModelStream');
            block.value['input'] = _arguments(block.arguments.toString());
          } else {
            block.value['input'] = _arguments(jsonEncode(block.value['input']));
          }
        }
        return;
      }
      final delta = value['delta'];
      if (delta is! Map) throw const ModelFailure('invalidModelStream');
      final (field, expected) = switch (delta['type']) {
        'text_delta' => ('text', 'text'),
        'thinking_delta' => ('thinking', 'thinking'),
        'signature_delta' => ('signature', 'thinking'),
        'input_json_delta' => ('partial_json', 'tool_use'),
        _ => throw const ModelFailure('unsupportedModelContent'),
      };
      final fragment = delta[field];
      if (block.value['type'] != expected || fragment is! String) throw const ModelFailure('invalidModelStream');
      count(fragment);
      if (field == 'partial_json') {
        block.argumentBytes += utf8.encode(fragment).length;
        if (block.argumentBytes > _argumentLimit) throw const ModelFailure('modelArgumentsTooLarge');
        block.arguments.write(fragment);
      } else {
        block.value[field] = field == 'signature' ? fragment : '${block.value[field]}$fragment';
        if (field == 'text') yield ModelTextDelta(fragment);
        if (field == 'thinking') yield ModelReasoningDelta(summarize ? fragment : '');
      }
      return;
    }
    if (type == 'message_delta') {
      final delta = value['delta'];
      if (reason != null || blocks.any((block) => !block.closed) || delta is! Map || delta['stop_reason'] is! String) {
        throw const ModelFailure('invalidModelStream');
      }
      reason = delta['stop_reason'] as String;
      if (!{'end_turn', 'stop_sequence', 'tool_use'}.contains(reason)) {
        throw ModelFailure(reason == 'max_tokens' ? 'modelTruncated' : 'unsupportedModelStop');
      }
      final usage = value['usage'];
      if (usage is Map) yield _usage(usage, anthropic: true);
      return;
    }
    if (type == 'message_stop') {
      if (reason == null || blocks.any((block) => !block.closed)) throw const ModelFailure('incompleteModelStream');
      final calls = <ModelCall>[];
      final text = StringBuffer();
      for (final block in blocks) {
        if (block.value['type'] == 'text') text.write(block.value['text']);
        if (block.value['type'] == 'tool_use') {
          final input = block.value['input'];
          if (input is! Map<String, dynamic> && input is! Map<String, Object?>) {
            throw const ModelFailure('invalidModelStream');
          }
          calls.add(
            ModelCall(
              block.value['id'] as String,
              block.value['name'] as String,
              Map<String, Object?>.from(input as Map),
            ),
          );
        }
      }
      _validateCalls(calls, reason == 'tool_use');
      complete = true;
      yield ModelMessageComplete(
        ModelMessage(
          ModelRole.assistant,
          text: text.toString(),
          calls: calls,
          opaque: _AnthropicContinuation(
            identity,
            [for (final block in blocks) Map.unmodifiable(block.value)],
            text.toString(),
            calls,
          ),
        ),
      );
      return;
    }
    // New event types do not change completion; they still count towards the message bound.
    count(value);
  }
}

class _OpenAiCall {
  String? id;
  final name = StringBuffer();
  final arguments = StringBuffer();
  var argumentBytes = 0;
}

class _OpenAiParser extends _ProtocolParser {
  final text = StringBuffer();
  final calls = <int, _OpenAiCall>{};
  String? reason;
  String? messageId;
  var started = false;

  @override
  Iterable<ModelEvent> add(SseEvent event) sync* {
    if (event.data == '[DONE]') {
      if (!started || reason == null) throw const ModelFailure('incompleteModelStream');
      final sorted = calls.keys.toList()..sort();
      if (sorted.indexed.any((item) => item.$1 != item.$2)) throw const ModelFailure('invalidModelStream');
      final completedCalls = [
        for (final index in sorted)
          ModelCall(
            calls[index]!.id ?? '',
            calls[index]!.name.toString(),
            // Tools without parameters may arrive with no argument text at all.
            _arguments(calls[index]!.arguments.isEmpty ? '{}' : calls[index]!.arguments.toString()),
          ),
      ];
      // Several compatible services finish complete tool calls with `stop`; `tool_calls` without calls stays invalid.
      _validateCalls(completedCalls, reason == 'tool_calls' || completedCalls.isNotEmpty);
      complete = true;
      yield ModelMessageComplete(ModelMessage(ModelRole.assistant, text: text.toString(), calls: completedCalls));
      return;
    }
    final value = object(event.data);
    if (value.containsKey('error')) throw const ModelFailure('modelStreamError');
    final id = value['id'];
    if (id != null && (id is! String || id.length > 256 || (messageId != null && id != messageId))) {
      throw const ModelFailure('invalidModelStream');
    }
    messageId ??= id as String?;
    final usage = value['usage'];
    if (usage is Map) yield _usage(usage, anthropic: false);
    // Compatible services may omit choices or send null for optional fields.
    final choices = value['choices'] ?? const [];
    if (choices is! List || choices.length > 1) throw const ModelFailure('invalidModelStream');
    if (choices.isEmpty) return;
    final choice = choices.single;
    if (choice is! Map || (choice['index'] ?? 0) != 0) throw const ModelFailure('invalidModelStream');
    final delta = choice['delta'] ?? const {};
    if (delta is! Map || (delta['role'] != null && delta['role'] != 'assistant') || delta['function_call'] != null) {
      throw const ModelFailure('invalidModelStream');
    }
    if (reason != null) {
      // A trailing chunk after the finish reason may repeat it, but may not add content.
      final empty =
          (delta['content'] == null || delta['content'] == '') &&
          delta['tool_calls'] == null &&
          (delta['reasoning_content'] == null || delta['reasoning_content'] == '') &&
          (choice['finish_reason'] == null || choice['finish_reason'] == reason);
      if (!empty) throw const ModelFailure('invalidModelStream');
      return;
    }
    started = true;
    final content = delta['content'];
    if (content != null && content is! String) throw const ModelFailure('unsupportedModelContent');
    if (content is String) {
      count(content);
      text.write(content);
      if (content.isNotEmpty) yield ModelTextDelta(content);
    }
    if (delta['refusal'] != null) throw const ModelFailure('modelRefused');
    // Compatible providers' internal reasoning drives activity only; it is never visible summary text.
    if (delta['reasoning_content'] case final reasoning?) {
      if (reasoning is! String) throw const ModelFailure('invalidModelStream');
      count(reasoning);
      if (reasoning.isNotEmpty) yield const ModelReasoningDelta();
    }
    final toolCalls = delta['tool_calls'];
    if (toolCalls != null) {
      if (toolCalls is! List || toolCalls.length > 8) throw const ModelFailure('invalidModelStream');
      for (final fragment in toolCalls) {
        if (fragment is! Map ||
            fragment['index'] is! int ||
            (fragment['index'] as int) < 0 ||
            (fragment['index'] as int) >= 8 ||
            (fragment['type'] != null && fragment['type'] != '' && fragment['type'] != 'function')) {
          throw const ModelFailure('invalidModelStream');
        }
        final call = calls.putIfAbsent(fragment['index'] as int, _OpenAiCall.new);
        final id = fragment['id'];
        // Continuation fragments from some services carry an empty id.
        if (id != null && id != '') {
          if (id is! String || !_callId.hasMatch(id) || (call.id != null && call.id != id)) {
            throw const ModelFailure('invalidModelStream');
          }
          if (call.id == null) count(id);
          call.id = id;
        }
        final function = fragment['function'];
        if (function != null) {
          if (function is! Map) throw const ModelFailure('invalidModelStream');
          final name = function['name'];
          if (name != null) {
            if (name is! String || call.name.length + name.length > 64) throw const ModelFailure('invalidModelStream');
            call.name.write(name);
            count(name);
          }
          final arguments = function['arguments'];
          if (arguments != null) {
            if (arguments is! String) throw const ModelFailure('invalidModelStream');
            call.argumentBytes += utf8.encode(arguments).length;
            if (call.argumentBytes > _argumentLimit) throw const ModelFailure('modelArgumentsTooLarge');
            call.arguments.write(arguments);
            count(arguments);
          }
        }
      }
    }
    final finished = choice['finish_reason'];
    if (finished != null) {
      if (finished is! String || !{'stop', 'tool_calls'}.contains(finished)) {
        throw ModelFailure(finished == 'length' ? 'modelTruncated' : 'unsupportedModelStop');
      }
      reason = finished;
    }
  }
}

class _ResponsesItem {
  _ResponsesItem(this.type, {this.callId, this.name});
  final String type;
  String? callId, name;
  final text = StringBuffer();
  final arguments = StringBuffer();
  var argumentBytes = 0;
  var closed = false;
}

/// Only `response.completed` finishes a turn; unknown `response.*` progress events cannot change that.
class _ResponsesParser extends _ProtocolParser {
  final items = <int, _ResponsesItem>{};

  _ResponsesItem _item(Map<String, Object?> value, String type) {
    final index = value['output_index'];
    final item = index is int ? items[index] : null;
    if (item == null || item.type != type || item.closed) throw const ModelFailure('invalidModelStream');
    return item;
  }

  String _delta(Map<String, Object?> value) {
    final delta = value['delta'];
    if (delta is! String) throw const ModelFailure('invalidModelStream');
    count(delta);
    return delta;
  }

  void _append(_ResponsesItem item, String fragment) {
    item.argumentBytes += utf8.encode(fragment).length;
    if (item.argumentBytes > _argumentLimit) throw const ModelFailure('modelArgumentsTooLarge');
    item.arguments.write(fragment);
  }

  @override
  Iterable<ModelEvent> add(SseEvent event) sync* {
    if (event.data == '[DONE]') return;
    final value = object(event.data);
    switch (value['type']) {
      case 'error' || 'response.failed':
        throw const ModelFailure('modelStreamError');
      case 'response.incomplete':
        throw const ModelFailure('modelTruncated');
      case 'response.refusal.delta':
        throw const ModelFailure('modelRefused');
      case 'response.output_item.added':
        final index = value['output_index'];
        final item = value['item'];
        if (index is! int || index < 0 || index >= 64 || items.containsKey(index) || item is! Map) {
          throw const ModelFailure('invalidModelStream');
        }
        final type = item['type'];
        if (type is! String || !{'message', 'reasoning', 'function_call'}.contains(type)) {
          throw const ModelFailure('unsupportedModelContent');
        }
        final callId = item['call_id'], name = item['name'];
        final call = _ResponsesItem(type, callId: callId is String ? callId : null, name: name is String ? name : null);
        if (item['arguments'] case final String arguments when arguments.isNotEmpty) _append(call, arguments);
        items[index] = call;
        if (type == 'reasoning') yield const ModelReasoningDelta();
      case 'response.output_text.delta':
        final item = _item(value, 'message');
        final delta = _delta(value);
        item.text.write(delta);
        if (delta.isNotEmpty) yield ModelTextDelta(delta);
      case 'response.reasoning_summary_text.delta' || 'response.reasoning_text.delta':
        if (_delta(value).isNotEmpty) yield const ModelReasoningDelta();
      case 'response.function_call_arguments.delta':
        _append(_item(value, 'function_call'), _delta(value));
      case 'response.output_item.done':
        final done = value['item'];
        if (done is! Map || done['type'] is! String) throw const ModelFailure('invalidModelStream');
        final item = _item(value, done['type'] as String);
        item.closed = true;
        if (item.type == 'message' && item.text.isEmpty && done['content'] is List) {
          for (final part in done['content'] as List) {
            if (part is! Map) throw const ModelFailure('invalidModelStream');
            if (part['type'] == 'refusal') throw const ModelFailure('modelRefused');
            final text = part['text'];
            if (part['type'] == 'output_text' && text is String && text.isNotEmpty) {
              count(text);
              item.text.write(text);
              yield ModelTextDelta(text);
            }
          }
        }
        if (item.type == 'function_call') {
          if (done['call_id'] is String) item.callId = done['call_id'] as String;
          if (done['name'] is String) item.name = done['name'] as String;
          if (done['arguments'] case final String arguments) {
            item.arguments.clear();
            item.argumentBytes = 0;
            _append(item, arguments);
          }
        }
      case 'response.completed':
        final response = value['response'];
        if (response is! Map || (response['status'] != null && response['status'] != 'completed')) {
          throw const ModelFailure('invalidModelStream');
        }
        // Responses name token counts like Anthropic does.
        if (response['usage'] case final Map usage) yield _usage(usage, anthropic: true);
        if (items.values.any((item) => !item.closed)) throw const ModelFailure('incompleteModelStream');
        final text = StringBuffer();
        final calls = <ModelCall>[];
        for (final index in items.keys.toList()..sort()) {
          final item = items[index]!;
          if (item.type == 'message') text.write(item.text);
          if (item.type == 'function_call') {
            calls.add(ModelCall(item.callId ?? '', item.name ?? '', _arguments(item.arguments.toString())));
          }
        }
        _validateCalls(calls, calls.isNotEmpty);
        complete = true;
        yield ModelMessageComplete(ModelMessage(ModelRole.assistant, text: text.toString(), calls: calls));
    }
  }
}

Map<String, Object?> _arguments(String encoded) {
  if (utf8.encode(encoded).length > _argumentLimit) throw const ModelFailure('modelArgumentsTooLarge');
  final value = jsonDecode(encoded);
  if (value is! Map<String, dynamic>) throw const ModelFailure('invalidModelArguments');
  final pending = <(Object?, int)>[(value, 0)];
  while (pending.isNotEmpty) {
    final (node, depth) = pending.removeLast();
    if (depth > 32) throw const ModelFailure('invalidModelArguments');
    if (node is Map) {
      pending.addAll(node.values.map((value) => (value, depth + 1)));
    } else if (node is List) {
      pending.addAll(node.map((value) => (value, depth + 1)));
    }
  }
  return value;
}

void _validateCalls(List<ModelCall> calls, bool toolReason) {
  if (calls.length > 8 ||
      calls.isNotEmpty != toolReason ||
      calls.map((call) => call.id).toSet().length != calls.length ||
      calls.any((call) => !_callId.hasMatch(call.id) || !_toolName.hasMatch(call.name))) {
    throw const ModelFailure('invalidModelStream');
  }
}

ModelUsage _usage(Map usage, {required bool anthropic}) {
  final input = usage[anthropic ? 'input_tokens' : 'prompt_tokens'];
  final output = usage[anthropic ? 'output_tokens' : 'completion_tokens'];
  // Anthropic counts cached prompt tokens apart from input_tokens; together they are the whole prompt.
  final cached = anthropic ? [usage['cache_creation_input_tokens'], usage['cache_read_input_tokens']] : const [];
  bool invalid(Object? value) => value != null && (value is! int || value < 0);
  if (invalid(input) || invalid(output) || cached.any(invalid)) throw const ModelFailure('invalidModelStream');
  return ModelUsage(
    inputTokens: input == null ? null : cached.fold<int>(input as int, (sum, value) => sum + (value as int? ?? 0)),
    outputTokens: output as int?,
  );
}
