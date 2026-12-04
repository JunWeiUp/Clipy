import 'dart:convert';
import 'dart:typed_data';

import 'package:uuid/uuid.dart';

/// Length-prefixed JSON envelope (v3). See docs/PROTOCOL.md.
class SyncEnvelope {
  static const int version = 3;

  final int v;
  final String type;
  final String msgId;
  final String peerId;
  final String? name;
  final int? port;
  final double ts;
  final String? hash;
  final String? payload;
  final String? sessionPolicy;

  SyncEnvelope({
    required this.v,
    required this.type,
    required this.msgId,
    required this.peerId,
    this.name,
    this.port,
    required this.ts,
    this.hash,
    this.payload,
    this.sessionPolicy,
  });

  factory SyncEnvelope.make({
    required String type,
    required String peerId,
    String? name,
    int? port,
    String? hash,
    String? payload,
    String? sessionPolicy,
  }) {
    return SyncEnvelope(
      v: version,
      type: type,
      msgId: const Uuid().v4(),
      peerId: peerId,
      name: name,
      port: port,
      ts: DateTime.now().millisecondsSinceEpoch / 1000.0,
      hash: hash,
      payload: payload,
      sessionPolicy: sessionPolicy,
    );
  }

  factory SyncEnvelope.fromJson(Map<String, dynamic> json) {
    return SyncEnvelope(
      v: json['v'] as int? ?? 0,
      type: json['type'] as String? ?? '',
      msgId: json['msgId'] as String? ?? '',
      peerId: json['peerId'] as String? ?? '',
      name: json['name'] as String?,
      port: json['port'] as int?,
      ts: (json['ts'] as num?)?.toDouble() ?? 0,
      hash: json['hash'] as String?,
      payload: json['payload'] as String?,
      sessionPolicy: json['sessionPolicy'] as String?,
    );
  }

  Map<String, dynamic> toJson() => {
    'v': v,
    'type': type,
    'msgId': msgId,
    'peerId': peerId,
    if (name != null) 'name': name,
    if (port != null) 'port': port,
    'ts': ts,
    if (hash != null) 'hash': hash,
    if (payload != null) 'payload': payload,
    if (sessionPolicy != null) 'sessionPolicy': sessionPolicy,
  };
}

class SyncType {
  static const hello = 'hello';
  static const welcome = 'welcome';
  static const history = 'history';

  /// Device-list one-shot text send; no mutual authorization required.
  static const historyDirect = 'history.direct';
  static const historyFetch = 'history.fetch';
  static const notifPost = 'notif.post';
  static const notifDismiss = 'notif.dismiss';
  static const notifClear = 'notif.clear';
  static const notifAck = 'notif.ack';
  static const notifConfig = 'notif.config';
  static const ping = 'ping';
  static const pong = 'pong';
  static const ack = 'ack';

  /// Chunked file transfer (device-list send, same no-auth rule as
  /// `history.direct`). `file.meta` payload = encrypted JSON metadata,
  /// `file.chunk` payload = encrypted `u32 BE index ‖ bytes`,
  /// `file.ack` payload = encrypted JSON `{fileId, ok, error?}`.
  static const fileMeta = 'file.meta';
  static const fileChunk = 'file.chunk';
  static const fileAck = 'file.ack';
}

/// Max JSON body size (excluding 4-byte length prefix).
const int syncMaxFrameLength = 2 * 1024 * 1024;

/// Tighter body cap for pre-handshake frames (`hello` / `welcome`) so an
/// unauthenticated peer cannot force multi-megabyte allocations.
const int syncMaxHandshakeFrameLength = 64 * 1024;

/// Returns a compact `Uint8List`. Spreading into `[...]` produced a growable
/// `List<int>` where every byte occupies an 8-byte VM slot — an 8x blowup on
/// every in-flight frame, the pending queue and each pending_sync BLOB.
List<int>? syncEncodeFrame(SyncEnvelope env) {
  try {
    final jsonBytes = utf8.encode(jsonEncode(env.toJson()));
    if (jsonBytes.length > syncMaxFrameLength) return null;
    final header = ByteData(4)..setUint32(0, jsonBytes.length, Endian.big);
    final out = BytesBuilder(copy: false)
      ..add(header.buffer.asUint8List())
      ..add(jsonBytes);
    return out.toBytes();
  } catch (_) {
    return null;
  }
}

SyncEnvelope? syncDecodeEnvelope(List<int> data) {
  try {
    final map = jsonDecode(utf8.decode(data)) as Map<String, dynamic>;
    return SyncEnvelope.fromJson(map);
  } catch (_) {
    return null;
  }
}

/// Pull one length-prefixed frame from [buffer], leaving any remainder.
List<int>? syncTryTakeFrame(
  BytesBuilder buffer, {
  int maxFrameLength = syncMaxFrameLength,
}) {
  final bytes = buffer.toBytes();
  if (bytes.length < 4) {
    return null;
  }
  final length = ByteData.sublistView(bytes, 0, 4).getUint32(0, Endian.big);
  if (length <= 0 || length > maxFrameLength) {
    buffer.clear();
    return null;
  }
  if (bytes.length < 4 + length) {
    return null;
  }
  final frame = bytes.sublist(4, 4 + length);
  final rest = bytes.sublist(4 + length);
  buffer.clear();
  if (rest.isNotEmpty) buffer.add(rest);
  return frame;
}

/// Cursor-based O(N) frame accumulator that avoids repeated whole-buffer
/// copies when large frames arrive across many small TCP chunks.
class SyncFrameBuffer {
  SyncFrameBuffer({int initialCapacity = 4096})
    : _buf = Uint8List(initialCapacity);

  static const int _shrinkThreshold = 256 * 1024;
  static const int _defaultCapacity = 4096;

  Uint8List _buf;
  int _readOffset = 0;
  int _writeOffset = 0;

  int get length => _writeOffset - _readOffset;
  bool get isEmpty => _readOffset == _writeOffset;

  void add(List<int> chunk) {
    if (chunk.isEmpty) return;
    final needed = chunk.length;
    if (_buf.length - _writeOffset < needed) {
      _compact();
      if (_buf.length - _writeOffset < needed) {
        var newCap = _buf.length * 2;
        final minCap = _writeOffset + needed;
        while (newCap < minCap) {
          newCap *= 2;
        }
        final grown = Uint8List(newCap);
        if (_writeOffset > 0) {
          grown.setRange(0, _writeOffset, _buf, 0);
        }
        _buf = grown;
      }
    }
    _buf.setRange(_writeOffset, _writeOffset + needed, chunk);
    _writeOffset += needed;
  }

  /// Extracts one complete length-prefixed frame if available.
  ({Uint8List? frame, bool invalidLength, int badLength}) tryTakeFrame({
    int maxFrameLength = syncMaxFrameLength,
  }) {
    if (length < 4) {
      return (frame: null, invalidLength: false, badLength: 0);
    }
    final frameLen = ByteData.sublistView(
      _buf,
      _readOffset,
      _readOffset + 4,
    ).getUint32(0, Endian.big);
    if (frameLen <= 0 || frameLen > maxFrameLength) {
      clear();
      return (frame: null, invalidLength: true, badLength: frameLen);
    }
    if (length < 4 + frameLen) {
      return (frame: null, invalidLength: false, badLength: 0);
    }
    final start = _readOffset + 4;
    final end = start + frameLen;
    final frame = Uint8List.fromList(Uint8List.sublistView(_buf, start, end));
    _readOffset = end;
    if (_readOffset == _writeOffset) {
      _resetOffsets();
    } else if (_readOffset >= 64 * 1024 && _readOffset >= _buf.length ~/ 2) {
      _compact();
    }
    return (frame: frame, invalidLength: false, badLength: 0);
  }

  Uint8List takeRemainingBytes() {
    if (isEmpty) return Uint8List(0);
    final out = Uint8List.fromList(
      Uint8List.sublistView(_buf, _readOffset, _writeOffset),
    );
    clear();
    return out;
  }

  void clear() {
    _resetOffsets();
  }

  void _resetOffsets() {
    _readOffset = 0;
    _writeOffset = 0;
    if (_buf.length > _shrinkThreshold) {
      _buf = Uint8List(_defaultCapacity);
    }
  }

  void _compact() {
    if (_readOffset == 0) return;
    final remaining = _writeOffset - _readOffset;
    if (remaining > 0) {
      _buf.setRange(0, remaining, _buf, _readOffset);
    }
    _readOffset = 0;
    _writeOffset = remaining;
  }
}
