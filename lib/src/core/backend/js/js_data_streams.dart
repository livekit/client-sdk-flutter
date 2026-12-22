// Copyright 2026 LiveKit, Inc.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:fixnum/fixnum.dart';

import '../../../data_stream/data_streams.dart';
import '../../../data_stream/errors.dart';
import '../../../data_stream/stream_reader.dart';
import '../../../data_stream/stream_writer.dart';
import '../../../e2ee/options.dart';
import '../../../proto/livekit_models.pb.dart' as lk_models;
import '../../../types/data_stream.dart';
import 'livekit_js.dart';

/// [DataStreams] on top of livekit-client's data streams.
///
/// The handlers are kept here, so they can be registered before a connect
/// and outlast a reconnect, and are installed on each livekit-client room.
/// livekit-client reads and writes the streams, this adapts its readers and
/// writers to the Dart ones.
class JsDataStreams implements DataStreams {
  JsDataStreams(this._requireRoom);

  /// The connected livekit-client room, throws when there is none.
  final JsRoom Function() _requireRoom;

  JsRoom? _room;

  final Map<String, TextStreamHandler> _textStreamHandlers = {};
  final Map<String, ByteStreamHandler> _byteStreamHandlers = {};

  /// Incoming streams a handler got and that have not ended yet.
  final Set<_IncomingStream> _incoming = {};

  /// Installs the handlers on [room], a new livekit-client room.
  void attach(JsRoom room) {
    _room = room;
    for (final topic in _textStreamHandlers.keys) {
      room.registerTextStreamHandler(topic, _jsHandler(topic, text: true));
    }
    for (final topic in _byteStreamHandlers.keys) {
      room.registerByteStreamHandler(topic, _jsHandler(topic, text: false));
    }
  }

  /// [room] is being disposed.
  void detach(JsRoom room) {
    if (identical(_room, room)) _room = null;
  }

  @override
  Map<String, TextStreamHandler> get textStreamHandlers => UnmodifiableMapView(_textStreamHandlers);

  @override
  Map<String, ByteStreamHandler> get byteStreamHandlers => UnmodifiableMapView(_byteStreamHandlers);

  @override
  void registerTextStreamHandler(String topic, TextStreamHandler callback) {
    final known = _textStreamHandlers.containsKey(topic);
    _textStreamHandlers[topic] = callback;
    // The installed handler looks the callback up when a stream arrives.
    if (!known) _room?.registerTextStreamHandler(topic, _jsHandler(topic, text: true));
  }

  @override
  void unregisterTextStreamHandler(String topic) {
    if (_textStreamHandlers.remove(topic) != null) _room?.unregisterTextStreamHandler(topic);
  }

  @override
  void registerByteStreamHandler(String topic, ByteStreamHandler callback) {
    final known = _byteStreamHandlers.containsKey(topic);
    _byteStreamHandlers[topic] = callback;
    if (!known) _room?.registerByteStreamHandler(topic, _jsHandler(topic, text: false));
  }

  @override
  void unregisterByteStreamHandler(String topic) {
    if (_byteStreamHandlers.remove(topic) != null) _room?.unregisterByteStreamHandler(topic);
  }

  // Sending

  @override
  Future<TextStreamInfo> sendText(String text, SendTextOptions? options) async {
    if (options != null && options.attachments.isNotEmpty) {
      throw UnsupportedError('Attachments are dart:io files, which cannot be read on web');
    }
    final room = _requireRoom();
    final jsOptions = JsSendTextOptions(compress: options?.compress ?? true);
    if (options != null) {
      if (options.topic case final topic?) jsOptions.topic = topic;
      if (options.destinationIdentities.isNotEmpty) {
        jsOptions.destinationIdentities = _strings(options.destinationIdentities);
      }
      if (options.attributes.isNotEmpty) jsOptions.attributes = options.attributes.jsify() as JSObject;
      if (options.onProgress case final onProgress?) {
        jsOptions.onProgress = ((JSNumber? progress) {
          if (progress != null) onProgress(progress.toDartDouble);
        }).toJS;
      }
    }
    final info = await room.localParticipant.sendText(text, jsOptions).toDart;
    return _textStreamInfoOf(info, room.localParticipant.identity);
  }

  @override
  Future<ByteStreamInfo> sendBytes(List<int> bytes, SendBytesOptions? options) async {
    final room = _requireRoom();
    final jsOptions = JsSendBytesOptions(compress: options?.compress ?? true);
    if (options != null) {
      if (options.topic case final topic?) jsOptions.topic = topic;
      if (options.name case final name?) jsOptions.name = name;
      if (options.mimeType case final mimeType?) jsOptions.mimeType = mimeType;
      if (options.destinationIdentities.isNotEmpty) {
        jsOptions.destinationIdentities = _strings(options.destinationIdentities);
      }
      if (options.attributes.isNotEmpty) jsOptions.attributes = options.attributes.jsify() as JSObject;
    }
    final info = await room.localParticipant.sendBytes(Uint8List.fromList(bytes).toJS, jsOptions).toDart;
    return _byteStreamInfoOf(info, room.localParticipant.identity);
  }

  @override
  Future<Map<String, String>> sendFile(File file, SendFileOptions options) =>
      throw UnsupportedError('sendFile takes a dart:io file, which cannot be read on web, use sendBytes');

  @override
  Future<TextStreamWriter> streamText(StreamTextOptions? options) async {
    final room = _requireRoom();
    final jsOptions = JsStreamTextOptions();
    if (options != null) {
      if (options.topic case final topic?) jsOptions.topic = topic;
      if (options.destinationIdentities.isNotEmpty) {
        jsOptions.destinationIdentities = _strings(options.destinationIdentities);
      }
      if (options.streamId case final streamId?) jsOptions.streamId = streamId;
      if (options.version case final version?) jsOptions.version = version;
      if (options.attachedStreamIds.isNotEmpty) jsOptions.attachedStreamIds = _strings(options.attachedStreamIds);
      if (options.replyToStreamId case final replyToStreamId?) jsOptions.replyToStreamId = replyToStreamId;
      if (options.totalSize case final totalSize?) jsOptions.totalSize = totalSize;
      if (options.type case final type?) jsOptions.type = type.name;
      if (options.attributes.isNotEmpty) jsOptions.attributes = options.attributes.jsify() as JSObject;
    }
    final writer = await room.localParticipant.streamText(jsOptions).toDart;
    return TextStreamWriter(
      writableStream: _JsStreamWriter<String>(writer, (text) => text.toJS),
      info: _textStreamInfoOf(writer.info as JsTextStreamInfo, room.localParticipant.identity),
      onClose: null,
    );
  }

  @override
  Future<ByteStreamWriter> streamBytes(StreamBytesOptions? options) async {
    final room = _requireRoom();
    final jsOptions = JsStreamBytesOptions();
    if (options != null) {
      if (options.name case final name?) jsOptions.name = name;
      if (options.mimeType case final mimeType?) jsOptions.mimeType = mimeType;
      if (options.topic case final topic?) jsOptions.topic = topic;
      if (options.destinationIdentities.isNotEmpty) {
        jsOptions.destinationIdentities = _strings(options.destinationIdentities);
      }
      if (options.attributes.isNotEmpty) jsOptions.attributes = options.attributes.jsify() as JSObject;
      if (options.streamId case final streamId?) jsOptions.streamId = streamId;
      if (options.totalSize case final totalSize?) jsOptions.totalSize = totalSize;
    }
    final writer = await room.localParticipant.streamBytes(jsOptions).toDart;
    return ByteStreamWriter(
      writableStream: _JsStreamWriter<Uint8List>(writer, (bytes) => bytes.toJS),
      info: _byteStreamInfoOf(writer.info as JsByteStreamInfo, room.localParticipant.identity),
      onClose: null,
    );
  }

  // Receiving

  JSFunction _jsHandler(String topic, {required bool text}) => ((JsStreamReader reader, JsStreamSender sender) {
    final identity = sender.identity;
    if (text) {
      final handler = _textStreamHandlers[topic];
      if (handler == null) return;
      final info = _textStreamInfoOf(reader.info as JsTextStreamInfo, identity);
      final controller = _controllerFor(info, reader, identity, (value) => utf8.encode((value as JSString).toDart));
      handler(TextStreamReader(info, controller, info.size), identity);
    } else {
      final handler = _byteStreamHandlers[topic];
      if (handler == null) return;
      final info = _byteStreamInfoOf(reader.info as JsByteStreamInfo, identity);
      final controller = _controllerFor(info, reader, identity, (value) => (value as JSUint8Array).toDart);
      handler(ByteStreamReader(info, controller, info.size), identity);
    }
  }).toJS;

  /// Feeds the pieces livekit-client's [reader] yields into the controller
  /// the Dart readers wrap. Nothing is read until someone listens, and
  /// reading stops while the subscription is paused.
  DataStreamController<lk_models.DataStream_Chunk> _controllerFor(
    BaseStreamInfo info,
    JsStreamReader reader,
    String identity,
    Uint8List Function(JSAny value) toBytes,
  ) {
    late final StreamController<lk_models.DataStream_Chunk> controller;
    late final DataStreamController<lk_models.DataStream_Chunk> wrapper;
    late final _IncomingStream stream;
    JsAsyncIterator? iterator;
    var chunkIndex = 0;
    var running = false;

    Future<void> pump() async {
      if (running) return;
      running = true;
      final pieces = iterator ??= asyncIteratorOf(reader);
      try {
        while (!stream.cancelled && !controller.isClosed && !controller.isPaused) {
          final result = await pieces.next().toDart;
          if (stream.cancelled || controller.isClosed) break;
          if (result.done ?? false) {
            // A trailer can add attributes.
            info.attributes = {...info.attributes, ..._attributesOf(reader.info.attributes)};
            _incoming.remove(stream);
            unawaited(wrapper.close());
            break;
          }
          if (result.value case final value?) {
            wrapper.write(
              lk_models.DataStream_Chunk(streamId: info.id, chunkIndex: Int64(chunkIndex++), content: toBytes(value)),
            );
          }
        }
      } catch (error) {
        _incoming.remove(stream);
        if (!stream.cancelled) wrapper.error(_dataStreamErrorOf(error));
        unawaited(wrapper.close());
      } finally {
        running = false;
      }
    }

    controller = StreamController<lk_models.DataStream_Chunk>(
      onListen: () => unawaited(pump()),
      onResume: () => unawaited(pump()),
      onCancel: () {
        stream.cancelled = true;
        _incoming.remove(stream);
        // Lets livekit-client drop the rest of the stream.
        if (iterator case final pieces?) {
          unawaited(pieces.stop().toDart.then((_) {}, onError: (_) {}));
        }
      },
    );
    wrapper = DataStreamController<lk_models.DataStream_Chunk>(
      info: info,
      streamController: controller,
      startTime: DateTime.timestamp().millisecondsSinceEpoch,
    );
    stream = _IncomingStream(wrapper, identity);
    _incoming.add(stream);
    return wrapper;
  }

  /// livekit-client receives stream packets itself.
  @override
  void handleIncomingPacket(lk_models.DataPacket packet, EncryptionType encryptionType) {}

  @override
  Future<void> closeStreamsFrom(String identity) => _fail(
    _incoming.where((stream) => stream.identity == identity).toList(),
    'Participant $identity disconnected in the middle of sending data',
  );

  @override
  Future<void> reset() => _fail(_incoming.toList(), 'Room disconnected in the middle of receiving data');

  @override
  Future<void> dispose() async {
    await reset();
    _textStreamHandlers.clear();
    _byteStreamHandlers.clear();
    _room = null;
  }

  Future<void> _fail(List<_IncomingStream> streams, String message) async {
    for (final stream in streams) {
      _incoming.remove(stream);
      stream.controller.error(DataStreamError(reason: DataStreamErrorReason.AbnormalEnd, message: message));
      // Not awaited, the close of a stream nobody listens to never completes.
      unawaited(stream.controller.close());
    }
  }
}

class _IncomingStream {
  _IncomingStream(this.controller, this.identity);

  final DataStreamController<lk_models.DataStream_Chunk> controller;
  final String identity;
  bool cancelled = false;
}

class _JsStreamWriter<T> implements StreamWriter<T> {
  _JsStreamWriter(this._writer, this._toJS);

  final JsStreamWriter _writer;
  final JSAny Function(T chunk) _toJS;

  @override
  Future<void> write(T chunk) => _writer.write(_toJS(chunk)).toDart;

  @override
  Future<void> close() => _writer.close().toDart;
}

JSArray<JSString> _strings(List<String> values) => [for (final value in values) value.toJS].toJS;

Map<String, String> _attributesOf(JSObject? attributes) =>
    attributes == null ? const {} : (attributes.dartify() as Map).cast<String, String>();

EncryptionType _encryptionTypeOf(int? value) => value != null && value >= 0 && value < EncryptionType.values.length
    ? EncryptionType.values[value]
    : EncryptionType.kNone;

TextStreamInfo _textStreamInfoOf(JsTextStreamInfo info, String identity) => TextStreamInfo(
  id: info.id,
  mimeType: info.mimeType,
  topic: info.topic,
  timestamp: info.timestamp.toInt(),
  size: info.size?.toInt() ?? 0,
  attributes: _attributesOf(info.attributes),
  attachedStreamIds: [...?info.attachedStreamIds?.toDart.map((id) => id.toDart)],
  sendingParticipantIdentity: identity,
  encryptionType: _encryptionTypeOf(info.encryptionType),
);

ByteStreamInfo _byteStreamInfoOf(JsByteStreamInfo info, String identity) => ByteStreamInfo(
  name: info.name ?? 'unknown',
  id: info.id,
  mimeType: info.mimeType,
  topic: info.topic,
  timestamp: info.timestamp.toInt(),
  size: info.size?.toInt() ?? 0,
  attributes: _attributesOf(info.attributes),
  sendingParticipantIdentity: identity,
  encryptionType: _encryptionTypeOf(info.encryptionType),
);

/// The [DataStreamError] for what a livekit-client reader threw.
DataStreamError _dataStreamErrorOf(Object error) {
  // ignore: invalid_runtime_check_with_js_interop_types
  if (error is JSObject) {
    final jsError = error as JsDataStreamError;
    final reason = DataStreamErrorReason.values.firstWhereOrNull((reason) => reason.name == jsError.reasonName);
    return DataStreamError(
      reason: reason ?? DataStreamErrorReason.AbnormalEnd,
      message: jsError.message ?? 'Data stream failed',
    );
  }
  return DataStreamError(reason: DataStreamErrorReason.AbnormalEnd, message: 'Data stream failed: $error');
}
