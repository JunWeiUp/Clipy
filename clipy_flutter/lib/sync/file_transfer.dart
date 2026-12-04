part of '../sync_manager.dart';

/// Chunked file transfer over the v2 session protocol.
///
/// Wire format (see docs/PROTOCOL.md):
/// - `file.meta`  sender → receiver, encrypted JSON metadata, `hash` = sha256.
/// - `file.chunk` sender → receiver, encrypted `u32 BE index ‖ bytes`.
/// - `file.ack`   receiver → sender, encrypted JSON `{fileId, ok, error?}`.
///
/// Transfers are interactive one-shots: nothing is enqueued into
/// `pending_sync`; if the session drops mid-transfer both sides discard state
/// and the user can simply retry.
extension SyncFileTransferMethods on SyncManager {
  // -----------------------------------------------------------------------
  // Outbound
  // -----------------------------------------------------------------------

  /// Stops only this outbound send. Already buffered bytes may reach the peer;
  /// its existing idle timeout removes incomplete data (no new wire message).
  void cancelFileTransfer(String fileId) {
    _outgoingFileCancellations[fileId]?.cancel();
  }

  Future<bool> sendFileToPeerImpl(
    File file, {
    required String peerId,
    String? fileId,
  }) async {
    final epoch = _runLifecycle.epoch;
    fileId ??= const Uuid().v4();
    if (_outgoingFileCancellations.containsKey(fileId) ||
        _outgoingFilePeers.contains(peerId)) {
      return false;
    }
    _outgoingFilePeers.add(peerId);
    final cancellation = FileSendCancellation();
    _outgoingFileCancellations[fileId] = cancellation;
    final ackKey = (peerId, fileId);
    var length = 0;
    var sentBytes = 0;
    final fileName = file.uri.pathSegments.last;
    void emit(
      double progress, {
      bool completed = false,
      bool failed = false,
      bool cancelled = false,
    }) {
      _fileProgressController.add(
        FileProgress(
          fileId: fileId!,
          peerId: peerId,
          isCancelled: cancelled,
          fileName: fileName,
          progress: progress,
          receivedBytes: sentBytes,
          totalBytes: length,
          isCompleted: completed,
          isFailed: failed,
          isOutgoing: true,
        ),
      );
    }

    try {
      if (!_isRunCurrent(epoch)) throw StateError('Sync stopped');
      if (!await cancellation.wait(file.exists())) {
        throw StateError('File missing');
      }
      length = await cancellation.wait(file.length());
      if (length > SyncManager.fileMaxBytes) throw StateError('File too large');
      emit(0);
      final session = await _waitForSession(
        peerId,
        const Duration(seconds: 8),
        cancellation: cancellation,
      );
      cancellation.check();
      if (session == null) throw StateError('Device offline');
      const chunkSize = SyncManager.fileChunkSize;
      final chunkCount = length == 0
          ? 0
          : (length + chunkSize - 1) ~/ chunkSize;
      final sha256Hex = await _hashFile(file, cancellation: cancellation);
      cancellation.check();
      if (!_isRunCurrent(epoch)) {
        emit(0, failed: true);
        return false;
      }
      final waiter = Completer<bool>();
      _fileAckWaiters[ackKey] = waiter;

      final meta = jsonEncode({
        'fileId': fileId,
        'name': fileName,
        'size': length,
        'chunkSize': chunkSize,
        'chunks': chunkCount,
        'sha256': sha256Hex,
      });
      final metaPayload = _encrypt(meta);
      if (metaPayload == null) {
        _fileAckWaiters.remove(ackKey);
        emit(0, failed: true);
        return false;
      }
      final metaFrame = syncEncodeFrame(
        SyncEnvelope.make(
          type: SyncType.fileMeta,
          peerId: this.peerId,
          name: displayName,
          hash: sha256Hex,
          payload: metaPayload,
        ),
      );
      if (metaFrame == null) {
        _fileAckWaiters.remove(ackKey);
        emit(0, failed: true);
        return false;
      }
      cancellation.check();
      await cancellation.wait(session.writer.writeAndFlush(metaFrame));

      final raf = await file.open();
      try {
        final header = ByteData(4);
        var sentChunks = 0;
        // Bounded in-flight bytes: letting Dart's socket buffer swallow the
        // whole file would balloon memory, but flushing per chunk serializes
        // encrypt and network I/O. 4 MiB keeps both pipelines busy.
        var outstanding = 0;
        const outstandingLimit = 4 * 1024 * 1024;
        for (var index = 0; index < chunkCount; index++) {
          cancellation.check();
          if (!_isRunCurrent(epoch)) break;
          // The receiver may reject (oversize / disk full) mid-stream; stop
          // burning bandwidth once it has answered.
          if (waiter.isCompleted) break;
          final data = await raf.read(chunkSize);
          if (data.isEmpty) break;
          header.setUint32(0, index, Endian.big);
          final plain = BytesBuilder(copy: false)
            ..add(header.buffer.asUint8List())
            ..add(data);
          final payload = await _crypto.encryptBytes(plain.toBytes());
          if (payload == null) {
            _fileAckWaiters.remove(ackKey);
            emit(0, failed: true);
            return false;
          }
          final frame = syncEncodeFrame(
            SyncEnvelope(
              v: SyncEnvelope.version,
              type: SyncType.fileChunk,
              // Deterministic msgId = fileId so the receiver can route chunks
              // even with concurrent transfers from the same peer.
              msgId: fileId,
              peerId: this.peerId,
              name: displayName,
              ts: DateTime.now().millisecondsSinceEpoch / 1000.0,
              payload: payload,
            ),
          );
          if (frame == null) {
            _fileAckWaiters.remove(ackKey);
            emit(0, failed: true);
            return false;
          }
          cancellation.check();
          session.writer.enqueue(frame);
          outstanding += frame.length;
          if (outstanding >= outstandingLimit) {
            await cancellation.wait(session.writer.flush());
            outstanding = 0;
          }
          sentChunks++;
          sentBytes = (sentChunks * chunkSize).clamp(0, length);
          emit((sentChunks * chunkSize).clamp(0, length) / length);
        }
        await cancellation.wait(session.writer.flush());
      } finally {
        await raf.close();
      }
      cancellation.check();
      if (!_isRunCurrent(epoch)) {
        emit(1, failed: true);
        return false;
      }
      if (waiter.isCompleted && !await waiter.future) {
        emit(1, failed: true);
        return false;
      }
      if (waiter.isCompleted) {
        emit(1, completed: true);
        return true;
      }

      final timeout = Duration(
        seconds: (45 + length ~/ (200 * 1024)).clamp(45, 600),
      );
      final ok = await cancellation.wait(
        waiter.future.timeout(timeout, onTimeout: () => false),
      );
      emit(1, completed: ok, failed: !ok);
      return ok;
    } on FileSendCancelled {
      emit(length == 0 ? 0 : sentBytes / length, failed: true, cancelled: true);
      return false;
    } on SocketException catch (e) {
      appLog('sendFile socket error: $e', level: 'warning');
      await _closeSession(
        peerId,
        scheduleReconnect: true,
        reason: 'fileSendSocketError',
      );
      emit(1, failed: true);
      return false;
    } catch (e) {
      appLog('sendFile failed: $e', level: 'warning');
      emit(1, failed: true);
      return false;
    } finally {
      _fileAckWaiters.remove(ackKey);
      _outgoingFileCancellations.remove(fileId);
      _outgoingFilePeers.remove(peerId);
    }
  }

  /// Dial `direct` (no auth, like the text send) and poll for the session.
  Future<_Session?> _waitForSession(
    String peerId,
    Duration timeout, {
    FileSendCancellation? cancellation,
  }) async {
    final epoch = _runLifecycle.epoch;
    if (!_isRunCurrent(epoch)) return null;
    final deadline = DateTime.now().add(timeout);
    var dialed = false;
    while (_isRunCurrent(epoch) && DateTime.now().isBefore(deadline)) {
      cancellation?.check();
      final session = _sessions[peerId];
      if (session != null) return session;
      if (!dialed) {
        dialed = true;
        unawaited(_connectPeer(peerId, reason: 'direct', runEpoch: epoch));
      }
      await Future.delayed(const Duration(milliseconds: 200));
    }
    return _isRunCurrent(epoch) ? _sessions[peerId] : null;
  }

  Future<String> _hashFile(
    File file, {
    FileSendCancellation? cancellation,
  }) async {
    final collector = _DigestCollector();
    final input = sha256.startChunkedConversion(collector);
    await for (final data in file.openRead()) {
      cancellation?.check();
      input.add(data);
    }
    input.close();
    return collector.digest?.toString() ?? '';
  }

  // -----------------------------------------------------------------------
  // Inbound
  // -----------------------------------------------------------------------

  void _handleFileMetaFrame(SyncEnvelope env, {required String from}) {
    final payload = env.payload;
    if (payload == null) return;
    final plain = _decrypt(payload);
    if (plain == null) {
      appLog(
        'file.meta decrypt failed from ${from.substring(0, from.length.clamp(0, 8))}',
        level: 'warning',
      );
      return;
    }
    final Map<String, dynamic> meta;
    try {
      meta = jsonDecode(plain) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    final fileId = meta['fileId'] as String? ?? '';
    final name = meta['name'] as String? ?? '';
    final size = meta['size'] as int? ?? -1;
    final chunkSize = meta['chunkSize'] as int? ?? 0;
    final chunks = meta['chunks'] as int? ?? -1;
    final sha256Hex = (meta['sha256'] as String? ?? '').toLowerCase();
    if (fileId.isEmpty ||
        fileId.length > 128 ||
        name.isEmpty ||
        size < 0 ||
        chunkSize <= 0 ||
        chunkSize > SyncManager.fileChunkSize ||
        chunks < 0 ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(sha256Hex)) {
      if (fileId.isNotEmpty) {
        _sendFileAck(from, fileId: fileId, ok: false, error: 'invalidMeta');
      }
      return;
    }
    if (size > SyncManager.fileMaxBytes) {
      appLog(
        'file.meta rejected (too large): $name ($size bytes)',
        level: 'warning',
      );
      _sendFileAck(from, fileId: fileId, ok: false, error: 'tooLarge');
      return;
    }
    final expectedChunks = size == 0 ? 0 : (size + chunkSize - 1) ~/ chunkSize;
    if (chunks != expectedChunks) {
      appLog(
        'file.meta rejected (chunk count mismatch): $name chunks=$chunks expected=$expectedChunks',
        level: 'warning',
      );
      _sendFileAck(from, fileId: fileId, ok: false, error: 'invalidMeta');
      return;
    }
    final key = (from, fileId);
    var peerActive = 0;
    var totalActive = 0;
    var aggregateBytes = 0;
    for (final entry in _incomingFiles.entries) {
      if (entry.key == key) continue;
      totalActive++;
      aggregateBytes += entry.value.fileSize;
      if (entry.key.$1 == from) peerActive++;
    }
    if (peerActive >= SyncManager._maxIncomingFilesPerPeer ||
        totalActive >= SyncManager._maxIncomingFilesTotal ||
        aggregateBytes + size > SyncManager._maxIncomingAggregateBytes) {
      appLog(
        'file.meta rejected (transfer cap): peer=$peerActive total=$totalActive bytes=$aggregateBytes+$size',
        level: 'warning',
      );
      _sendFileAck(from, fileId: fileId, ok: false, error: 'tooManyTransfers');
      return;
    }
    final receiveDir = _syncReceiveDirectory();
    if (receiveDir == null) {
      appLog('file.meta receive dir unavailable', level: 'error');
      _sendFileAck(from, fileId: fileId, ok: false, error: 'ioError');
      return;
    }

    // Register state synchronously — meta and the first chunk usually arrive
    // back-to-back, and an async gap here would drop the chunk.
    _discardIncomingFile(key);
    // Always generate a local UUID for the staging filename so untrusted
    // remote fileIds can never traverse outside receiveDir.
    final partFile = File(
      '${receiveDir.path}/.incoming-${const Uuid().v4()}.part',
    );
    RandomAccessFile? raf;
    try {
      partFile.writeAsBytesSync([], flush: true);
      raf = partFile.openSync(mode: FileMode.append);
    } catch (e) {
      unawaited(_deleteQuietly(partFile));
      appLog('file.meta part file unavailable: $e', level: 'error');
      _sendFileAck(from, fileId: fileId, ok: false, error: 'ioError');
      return;
    }
    final incoming = _IncomingFileTransfer(
      peerId: from,
      senderName: env.name ?? from.substring(0, from.length.clamp(0, 8)),
      fileId: fileId,
      fileName: syncSanitizeFileName(name),
      fileSize: size,
      chunkSize: chunkSize,
      chunkCount: chunks,
      sha256Hex: sha256Hex,
      partFile: partFile,
    )..raf = raf;
    _incomingFiles[key] = incoming;
    _armIncomingIdleTimer(key);
    _fileProgressController.add(
      FileProgress(
        fileId: fileId,
        peerId: incoming.peerId,
        fileName: incoming.fileName,
        progress: 0,
        receivedBytes: 0,
        totalBytes: size,
      ),
    );
    // Zero-byte files carry no chunks; finish immediately.
    if (incoming.chunkCount == 0) {
      _incomingFiles.remove(key);
      incoming.idleTimer?.cancel();
      try {
        incoming.raf?.closeSync();
        incoming.raf = null;
      } catch (_) {}
      unawaited(_completeIncomingFile(incoming));
    }
  }

  /// Synchronous receive directory, cached at init ([SyncManager.init]).
  /// Returns null only when sync never initialized — callers then reject the
  /// transfer with `file.ack ioError`.
  Directory? _syncReceiveDirectory() {
    final path = _receiveDirPath;
    if (path == null) return null;
    try {
      final dir = Directory('$path/Clipy');
      dir.createSync(recursive: true);
      return dir;
    } catch (_) {
      return null;
    }
  }

  void _handleFileChunkFrame(SyncEnvelope env, {required String from}) {
    // Chunks carry msgId = fileId (see the send loop above).
    final incoming = _incomingFiles[(from, env.msgId)];
    if (incoming == null) return;
    final flow = _sessions[from]?.fileReceiveFlow;
    flow?.enqueue();
    // Decrypt may hop through the native crypto channel; chain each chunk so
    // the async gap can't reorder writes (TCP order must reach the part file).
    incoming.queue = incoming.queue
        .then((_) => _processFileChunk(env, incoming))
        .catchError((Object e) {
          appLog('file.chunk processing error: $e', level: 'error');
        })
        .whenComplete(() => flow?.complete());
  }

  Future<void> _processFileChunk(
    SyncEnvelope env,
    _IncomingFileTransfer incoming,
  ) async {
    final key = (incoming.peerId, incoming.fileId);
    // A restart (duplicate meta) or discard superseded this state.
    if (_incomingFiles[key] != incoming) return;
    final payload = env.payload;
    if (payload == null) return;
    final plain = await _crypto.decryptToBytes(payload);
    if (plain == null || plain.length < 4) {
      _discardIncomingFile(key);
      _sendFileAck(
        incoming.peerId,
        fileId: incoming.fileId,
        ok: false,
        error: 'invalidChunk',
      );
      _emitIncomingFailed(incoming);
      return;
    }
    final index = ByteData.sublistView(plain).getUint32(0, Endian.big);
    final data = plain.sublist(4);
    final expectedIndex = incoming.received.length;
    final expectedLength = index == incoming.chunkCount - 1
        ? incoming.fileSize - index * incoming.chunkSize
        : incoming.chunkSize;
    if (index != expectedIndex ||
        index >= incoming.chunkCount ||
        data.length != expectedLength) {
      appLog(
        'file.chunk invalid for ${incoming.fileName}: idx=$index expected=$expectedIndex len=${data.length} expectedLen=$expectedLength',
        level: 'warning',
      );
      _discardIncomingFile(key);
      _sendFileAck(
        incoming.peerId,
        fileId: incoming.fileId,
        ok: false,
        error: 'invalidChunk',
      );
      _emitIncomingFailed(incoming);
      return;
    }
    try {
      final raf = incoming.raf;
      if (raf == null) return;
      // FileMode.append always writes at EOF regardless of positioning —
      // exactly what an in-order TCP stream needs, and a restart always
      // begins with a fresh fileId (fresh part file).
      raf.writeFromSync(data);
    } catch (e) {
      appLog('file.chunk write failed: $e', level: 'error');
      _discardIncomingFile(key);
      _sendFileAck(
        incoming.peerId,
        fileId: incoming.fileId,
        ok: false,
        error: 'ioError',
      );
      _emitIncomingFailed(incoming);
      return;
    }
    incoming.received.add(index);
    _armIncomingIdleTimer(key);
    final received = incoming.received.length;
    _fileProgressController.add(
      FileProgress(
        fileId: incoming.fileId,
        peerId: incoming.peerId,
        fileName: incoming.fileName,
        progress: (received / incoming.chunkCount).clamp(0.0, 1.0),
        receivedBytes: (received * incoming.chunkSize).clamp(
          0,
          incoming.fileSize,
        ),
        totalBytes: incoming.fileSize,
      ),
    );
    if (received >= incoming.chunkCount) {
      _incomingFiles.remove(key);
      incoming.idleTimer?.cancel();
      try {
        incoming.raf?.closeSync();
        incoming.raf = null;
      } catch (_) {}
      unawaited(_completeIncomingFile(incoming));
    }
  }

  void _handleFileAckFrame(SyncEnvelope env, {required String from}) {
    final payload = env.payload;
    if (payload == null) return;
    final plain = _decrypt(payload);
    if (plain == null) return;
    final Map<String, dynamic> ack;
    try {
      ack = jsonDecode(plain) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    final fileId = ack['fileId'] as String? ?? '';
    final ok = ack['ok'] as bool? ?? false;
    final error = ack['error'] as String?;
    if (fileId.isEmpty) return;
    final waiter = _fileAckWaiters.remove((from, fileId));
    if (waiter != null && !waiter.isCompleted) {
      waiter.complete(ok);
    }
    if (!ok) {
      appLog(
        'file.ack rejected ($error) for file ${fileId.substring(0, fileId.length.clamp(0, 8))}',
        level: 'warning',
      );
    }
  }

  Future<void> _completeIncomingFile(_IncomingFileTransfer incoming) async {
    final key = (incoming.peerId, incoming.fileId);
    // Callers that already removed the state (chunk-complete / zero-byte)
    // pass through; only a superseding restart (different live state) aborts.
    final live = _incomingFiles[key];
    if (live != null && live != incoming) return;
    if (identical(live, incoming)) _incomingFiles.remove(key);
    incoming.idleTimer?.cancel();
    try {
      incoming.raf?.closeSync();
      incoming.raf = null;
    } catch (_) {}
    try {
      final actual = (await _hashFile(incoming.partFile)).toLowerCase();
      if (actual != incoming.sha256Hex.toLowerCase()) {
        appLog(
          'file transfer hash mismatch for ${incoming.fileName}: '
          'expected ${incoming.sha256Hex.substring(0, 8)} got ${actual.substring(0, actual.length.clamp(0, 8))}',
          level: 'warning',
        );
        unawaited(_deleteQuietly(incoming.partFile));
        _sendFileAck(
          incoming.peerId,
          fileId: incoming.fileId,
          ok: false,
          error: 'hashMismatch',
        );
        _emitIncomingFailed(incoming);
        return;
      }
      // The part file already lives in the managed Clipy/ receive dir.
      final dir = incoming.partFile.parent;
      final target = await _dedupeDestination(dir, incoming.fileName);
      await incoming.partFile.rename(target.path);
      await FileTransferRepository.instance.insert(
        fileName: incoming.fileName,
        filePath: target.path,
        fileSize: incoming.fileSize,
        senderName: incoming.senderName,
      );
      _sendFileAck(incoming.peerId, fileId: incoming.fileId, ok: true);
      _fileProgressController.add(
        FileProgress(
          fileId: incoming.fileId,
          peerId: incoming.peerId,
          fileName: incoming.fileName,
          progress: 1,
          receivedBytes: incoming.fileSize,
          totalBytes: incoming.fileSize,
          isCompleted: true,
        ),
      );
      _fileReceivedController.add(incoming.fileName);
      // Notification delivery is best-effort and must never turn a committed
      // transfer into a failed ACK (permissions may be denied).
      unawaited(
        TransferNotifications.received(
          path: target.path,
          name: target.uri.pathSegments.last,
          sender: incoming.senderName,
        ),
      );
      appLog(
        'Received file ${incoming.fileName} (${incoming.fileSize} bytes) '
        'from ${incoming.senderName}',
      );
    } catch (e) {
      appLog('file complete failed: $e', level: 'error');
      unawaited(_deleteQuietly(incoming.partFile));
      _sendFileAck(
        incoming.peerId,
        fileId: incoming.fileId,
        ok: false,
        error: 'ioError',
      );
      _emitIncomingFailed(incoming);
    }
  }

  void _emitIncomingFailed(_IncomingFileTransfer incoming) {
    _fileProgressController.add(
      FileProgress(
        fileId: incoming.fileId,
        peerId: incoming.peerId,
        fileName: incoming.fileName,
        progress: 0,
        receivedBytes: 0,
        totalBytes: incoming.fileSize,
        isFailed: true,
      ),
    );
  }

  void _sendFileAck(
    String targetPeerId, {
    required String fileId,
    required bool ok,
    String? error,
  }) {
    final session = _sessions[targetPeerId];
    if (session == null) return;
    final payload = _encrypt(
      jsonEncode({
        'fileId': fileId,
        'ok': ok,
        if (error != null) 'error': error,
      }),
    );
    if (payload == null) return;
    final data = syncEncodeFrame(
      SyncEnvelope.make(
        type: SyncType.fileAck,
        peerId: peerId,
        payload: payload,
      ),
    );
    if (data == null) return;
    session.writer.enqueue(
      data,
      onError: (e) => appLog('file.ack send failed: $e', level: 'warning'),
    );
  }

  void _armIncomingIdleTimer((String, String) key) {
    final incoming = _incomingFiles[key];
    if (incoming == null) return;
    incoming.idleTimer?.cancel();
    incoming.idleTimer = Timer(SyncManager._fileIncomingIdleTimeout, () {
      final entry = _incomingFiles.remove(key);
      if (entry == null) return;
      appLog(
        'Incoming file ${entry.fileName} timed out; discarded',
        level: 'warning',
      );
      entry.idleTimer?.cancel();
      try {
        entry.raf?.closeSync();
        entry.raf = null;
      } catch (_) {}
      unawaited(_deleteQuietly(entry.partFile));
      _sendFileAck(
        entry.peerId,
        fileId: entry.fileId,
        ok: false,
        error: 'timeout',
      );
      _emitIncomingFailed(entry);
    });
  }

  /// Drop an incoming transfer (state + part file). Session close and
  /// duplicate meta both funnel through here.
  void _discardIncomingFile((String, String) key, {bool removeState = true}) {
    final incoming = removeState
        ? _incomingFiles.remove(key)
        : _incomingFiles[key];
    if (incoming == null) return;
    incoming.idleTimer?.cancel();
    try {
      incoming.raf?.closeSync();
      incoming.raf = null;
    } catch (_) {}
    unawaited(_deleteQuietly(incoming.partFile));
  }

  void _discardIncomingFilesFrom(String peerId) {
    final keys = _incomingFiles.keys.where((k) => k.$1 == peerId).toList();
    for (final key in keys) {
      _discardIncomingFile(key);
    }
  }

  void _failFileAckWaitersFor(String peerId) {
    final keys = _fileAckWaiters.keys.where((k) => k.$1 == peerId).toList();
    for (final key in keys) {
      final waiter = _fileAckWaiters.remove(key);
      if (waiter != null && !waiter.isCompleted) {
        waiter.complete(false);
      }
    }
  }

  Future<void> _sweepOrphanedPartFiles() async {
    final dir = _syncReceiveDirectory();
    if (dir == null) return;
    final activePaths = _incomingFiles.values
        .map((f) => f.partFile.path)
        .toSet();
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.last;
        if (!name.startsWith('.incoming-') || !name.endsWith('.part')) continue;
        if (activePaths.contains(entity.path)) continue;
        await _deleteQuietly(entity);
      }
    } catch (_) {
      // Best-effort cleanup on startup.
    }
  }

  Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {
      // Best-effort cleanup.
    }
  }

  Future<File> _dedupeDestination(Directory dir, String fileName) async {
    var candidate = File('${dir.path}/$fileName');
    if (!await candidate.exists()) return candidate;
    final dot = fileName.lastIndexOf('.');
    final stem = dot > 0 ? fileName.substring(0, dot) : fileName;
    final ext = dot > 0 ? fileName.substring(dot) : '';
    var n = 2;
    while (true) {
      candidate = File('${dir.path}/$stem ($n)$ext');
      if (!await candidate.exists()) return candidate;
      n++;
    }
  }
}

final _windowsReservedNames = RegExp(
  r'^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$',
  caseSensitive: false,
);

/// Sanitizes an untrusted remote filename for Android, iOS, macOS, and Windows.
String syncSanitizeFileName(String name) {
  var cleaned = name
      .replaceAll(RegExp(r'[\x00-\x1F\x7F]'), '')
      .replaceAll(RegExp(r'[/\\:*?"<>|]'), '_')
      .trim();
  // Keep the receive dir browsable: no hidden/dot-prefixed results.
  while (cleaned.startsWith('.')) {
    cleaned = cleaned.substring(1);
  }
  // Windows forbids trailing dots and spaces.
  cleaned = cleaned.replaceAll(RegExp(r'[. ]+$'), '');
  if (cleaned.isEmpty) return 'file';

  final dot = cleaned.lastIndexOf('.');
  var stem = dot > 0 ? cleaned.substring(0, dot) : cleaned;
  final ext = dot > 0 ? cleaned.substring(dot) : '';
  if (_windowsReservedNames.hasMatch(stem)) {
    stem = '_$stem';
  }
  const maxLen = 200;
  var result = '$stem$ext';
  if (result.length > maxLen) {
    final safeExt = ext.length <= 20 ? ext : '';
    final maxStem = maxLen - safeExt.length;
    var cut = maxStem.clamp(1, stem.length);
    if (cut > 0 &&
        cut < stem.length &&
        stem.codeUnitAt(cut - 1) >= 0xD800 &&
        stem.codeUnitAt(cut - 1) <= 0xDBFF) {
      cut--;
    }
    result = '${stem.substring(0, cut)}$safeExt';
  }
  return result.isEmpty ? 'file' : result;
}
