import 'dart:async';
import 'dart:collection';
import 'dart:io';

/// Serializes all writes and flushes onto a single [IOSink] / [Socket].
///
/// Dart's `Socket` (an [IOSink]) forbids overlapping `flush()` calls and
/// `add()` while a flush/stream is bound — concurrent pings, ACKs, history
/// frames, and file chunks would otherwise throw `StateError: StreamSink is
/// bound`. This writer funnels every frame through a bounded FIFO queue and
/// executes at most one `socket.add(...)` + `socket.flush()` cycle at a time.
class SyncSocketWriter {
  SyncSocketWriter(
    this._sink, {
    this.maxQueuedBytes = 16 * 1024 * 1024,
    this.flushBatchBytes = 4 * 1024 * 1024,
    this.onWriteError,
  });

  final IOSink _sink;
  final int maxQueuedBytes;
  final int flushBatchBytes;
  final void Function(Object error)? onWriteError;

  final Queue<_WriteItem> _queue = Queue<_WriteItem>();
  final List<_FlushWaiter> _waiters = [];

  int _queuedBytes = 0;
  int _enqueuedSeq = 0;
  int _flushedSeq = 0;
  bool _draining = false;
  bool _closed = false;
  Object? _closeError;

  bool get isClosed => _closed;
  int get queuedBytes => _queuedBytes;

  /// Fire-and-forget enqueue. Never throws synchronously; reports write or
  /// queue-overflow failures to [onError] and [onWriteError].
  void enqueue(List<int> data, {void Function(Object error)? onError}) {
    if (_closed) {
      final err = _closeError ?? StateError('Socket writer closed');
      onError?.call(err);
      return;
    }
    if (data.isEmpty) return;
    if (_queuedBytes + data.length > maxQueuedBytes) {
      final err = StateError('Socket write queue overflow ($maxQueuedBytes B)');
      onError?.call(err);
      _failAll(err, StackTrace.current);
      return;
    }
    final seq = ++_enqueuedSeq;
    _queue.addLast(_WriteItem(seq: seq, data: data, onError: onError));
    _queuedBytes += data.length;
    _kick();
  }

  /// Enqueues [data] and completes once it has been written and flushed.
  Future<void> writeAndFlush(List<int> data) {
    if (_closed) {
      return Future<void>.error(
        _closeError ?? StateError('Socket writer closed'),
      );
    }
    if (data.isEmpty) return flush();
    if (_queuedBytes + data.length > maxQueuedBytes) {
      final err = StateError('Socket write queue overflow ($maxQueuedBytes B)');
      _failAll(err, StackTrace.current);
      return Future<void>.error(err);
    }
    final seq = ++_enqueuedSeq;
    final completer = Completer<void>();
    _queue.addLast(_WriteItem(seq: seq, data: data));
    _queuedBytes += data.length;
    _waiters.add(_FlushWaiter(seq: seq, completer: completer));
    _kick();
    return completer.future;
  }

  /// Waits until all previously enqueued frames have been written and flushed.
  Future<void> flush() {
    if (_closed) {
      return Future<void>.error(
        _closeError ?? StateError('Socket writer closed'),
      );
    }
    if (!_draining && _queue.isEmpty && _flushedSeq >= _enqueuedSeq) {
      return Future<void>.value();
    }
    final completer = Completer<void>();
    _waiters.add(_FlushWaiter(seq: _enqueuedSeq, completer: completer));
    _kick();
    return completer.future;
  }

  /// Marks this writer closed and rejects any pending flush waiters.
  void close([Object? error]) {
    if (_closed) return;
    _closed = true;
    final err = error ?? StateError('Socket writer closed');
    _closeError = err;
    _queue.clear();
    _queuedBytes = 0;
    final pending = List<_FlushWaiter>.of(_waiters);
    _waiters.clear();
    for (final w in pending) {
      if (!w.completer.isCompleted) {
        w.completer.completeError(err);
      }
    }
  }

  void _kick() {
    if (_draining || _closed) return;
    _draining = true;
    unawaited(_drain());
  }

  Future<void> _drain() async {
    while (_queue.isNotEmpty && !_closed) {
      final batch = <_WriteItem>[];
      var batchBytes = 0;
      while (_queue.isNotEmpty) {
        final item = _queue.removeFirst();
        batch.add(item);
        batchBytes += item.data.length;
        if (batchBytes >= flushBatchBytes) break;
      }
      try {
        for (final item in batch) {
          if (_closed) break;
          _sink.add(item.data);
        }
        if (!_closed) {
          await _sink.flush();
        }
      } catch (e, st) {
        _failAll(e, st, activeBatch: batch);
        return;
      }
      if (_closed) {
        _draining = false;
        return;
      }
      _queuedBytes = (_queuedBytes - batchBytes).clamp(0, _queuedBytes);
      _flushedSeq = batch.last.seq;
      _completeWaitersUpTo(_flushedSeq);
    }
    _draining = false;
    if (!_closed) {
      _completeWaitersUpTo(_enqueuedSeq);
    }
  }

  void _completeWaitersUpTo(int seq) {
    if (_waiters.isEmpty) return;
    var i = 0;
    while (i < _waiters.length) {
      final w = _waiters[i];
      if (w.seq <= seq) {
        _waiters.removeAt(i);
        if (!w.completer.isCompleted) w.completer.complete();
      } else {
        i++;
      }
    }
  }

  void _failAll(
    Object error,
    StackTrace stackTrace, {
    List<_WriteItem> activeBatch = const [],
  }) {
    final alreadyClosed = _closed;
    _closed = true;
    _draining = false;
    _closeError ??= error;
    final remaining = <_WriteItem>[...activeBatch, ..._queue];
    _queue.clear();
    _queuedBytes = 0;
    final pending = List<_FlushWaiter>.of(_waiters);
    _waiters.clear();
    for (final item in remaining) {
      item.onError?.call(error);
    }
    if (!alreadyClosed) {
      onWriteError?.call(error);
    }
    for (final w in pending) {
      if (!w.completer.isCompleted) {
        w.completer.completeError(error, stackTrace);
      }
    }
  }
}

class _WriteItem {
  final int seq;
  final List<int> data;
  final void Function(Object error)? onError;

  _WriteItem({required this.seq, required this.data, this.onError});
}

class _FlushWaiter {
  final int seq;
  final Completer<void> completer;

  _FlushWaiter({required this.seq, required this.completer});
}
