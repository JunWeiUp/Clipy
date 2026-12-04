import 'sync/relay_configuration.dart';
import 'sync/relay_identity.dart';
import 'sync/network_handoff.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import 'clipboard_manager.dart';
import 'database/clipboard_repository.dart';
import 'database/file_transfer_repository.dart';
import 'database/notification_repository.dart';
import 'database/pending_sync_repository.dart';
import 'database/pending_text_sync_repository.dart';
import 'log_manager.dart';
import 'notification_manager.dart';
import 'storage_paths.dart';
import 'features/transfers/transfer_notifications.dart';
import 'sync/crypto.dart';
import 'sync/text_delivery_receipts.dart';
import 'sync/relay_client.dart';
import 'sync/diagnostics.dart';
import 'sync/protocol.dart';
import 'sync/run_lifecycle.dart';
import 'sync/discovery_scan.dart';
import 'sync/file_send_cancellation.dart';
import 'sync/discovery_refresh.dart';
import 'sync/session_policy.dart';
import 'sync/file_receive_flow_control.dart';
import 'sync/socket_writer.dart';

export 'sync/protocol.dart' show SyncEnvelope, SyncType;

import 'sync/screen_control_state.dart';
export 'sync/screen_control_state.dart'
    show MacScreenState, macScreenControlSupported;

part 'sync/screen_control.dart';
part 'sync/discovery.dart';
part 'sync/file_transfer.dart';
part 'sync/session.dart';
part 'sync/reliability.dart';
part 'sync/network_recovery.dart';
part 'sync/frame_dispatch.dart';

// ---------------------------------------------------------------------------
// Public types
// ---------------------------------------------------------------------------

class FileProgress {
  final String fileId;
  final String fileName;
  final double progress;
  final int receivedBytes;
  final int totalBytes;
  final bool isCompleted;
  final bool isFailed;

  /// True while this device is the sender (outbound transfer progress).
  final bool isOutgoing;
  final String? peerId;
  final bool isCancelled;

  FileProgress({
    required this.fileId,
    required this.fileName,
    required this.progress,
    required this.receivedBytes,
    required this.totalBytes,
    this.isCompleted = false,
    this.isFailed = false,
    this.isOutgoing = false,
    this.peerId,
    this.isCancelled = false,
  });
}

/// Inbound chunked-file transfer state (see sync/file_transfer.dart).
class _IncomingFileTransfer {
  final String peerId;
  final String senderName;
  final String fileId;
  final String fileName;
  final int fileSize;
  final int chunkSize;
  final int chunkCount;
  final String sha256Hex;
  final File partFile;

  /// Append-mode handle opened at file.meta; closed on complete/discard.
  RandomAccessFile? raf;

  /// Serializes chunk processing so the async native decrypt can't reorder
  /// writes (TCP order must survive into the part file).
  Future<void> queue = Future.value();
  final Set<int> received = {};
  Timer? idleTimer;

  _IncomingFileTransfer({
    required this.peerId,
    required this.senderName,
    required this.fileId,
    required this.fileName,
    required this.fileSize,
    required this.chunkSize,
    required this.chunkCount,
    required this.sha256Hex,
    required this.partFile,
  });
}

class _DigestCollector implements Sink<Digest> {
  Digest? digest;
  @override
  void add(Digest data) => digest = data;
  @override
  void close() {}
}

class DiscoveredPeer {
  final String peerId;
  final String displayName;
  final String host;
  final int port;

  const DiscoveredPeer({
    required this.peerId,
    required this.displayName,
    required this.host,
    required this.port,
  });
}

class _PendingFrame {
  final String peerId;
  final List<int> data;
  final String type;
  final String? hash;
  final DateTime enqueueAt;

  _PendingFrame({
    required this.peerId,
    required this.data,
    required this.type,
    this.hash,
    required this.enqueueAt,
  });
}

class _Session {
  FileReceiveFlowControl? fileReceiveFlow;
  final String peerId;
  final String host;
  final int port;
  final Socket socket;
  final SyncSocketWriter writer;
  final SyncFrameBuffer buffer = SyncFrameBuffer();
  DateTime lastPong = DateTime.now();
  // Diagnostics only: session age / last inbound bytes for close-reason logs.
  final DateTime createdAt = DateTime.now();
  DateTime lastInbound = DateTime.now();
  StreamSubscription<List<int>>? subscription;
  final bool isClient;
  final bool inbound;

  _Session({
    required this.peerId,
    required this.host,
    required this.port,
    required this.socket,
    required this.isClient,
    required this.inbound,
    void Function(Object error)? onWriteError,
  }) : writer = SyncSocketWriter(socket, onWriteError: onWriteError);
}

/// Buffers `history` frames after we send `history.fetch`, so catch-up can
/// ingest via [ClipboardManager.handleRemoteSyncBatch] instead of N clipboard writes.
class _HistoryFetchCatchUp {
  final List<({String text, String hash})> items = [];
  Timer? debounce;
  Timer? maxWait;
  int totalChars = 0;
}

// ---------------------------------------------------------------------------
// SyncManager
// ---------------------------------------------------------------------------

class SyncManager with WidgetsBindingObserver {
  final macScreens = ValueNotifier<Map<String, MacScreenState>>({});
  final _screenQueries = <String, Completer<MacScreenState?>>{};
  final _screenRequests = <String, (String, Completer<String>, String)>{};
  static final SyncManager instance = SyncManager._();
  SyncManager._();

  static const MethodChannel _fgsChannel = MethodChannel(
    'com.clipyclone.clipy_android/sync_service',
  );
  static const MethodChannel _syncCryptoChannel = MethodChannel(
    'com.clipyclone.clipy_android/sync_crypto',
  );

  static const String _endpointCacheKey = 'clipy.peerEndpoints.v2';
  static const Duration _endpointCacheTtl = Duration(hours: 24);
  static const Duration _discoveryDebounce = Duration(milliseconds: 600);
  static const Duration _handshakeTimeout = Duration(seconds: 2);
  static const Duration _connectTimeout = Duration(seconds: 3);
  static const Duration _scanConnectTimeout = Duration(milliseconds: 800);
  static const Duration _pingInterval = Duration(seconds: 30);
  static const Duration _pendingTtl = Duration(hours: 24);
  static const int _pendingMax = 80;
  static const int _scanConcurrency = 64;
  static const Duration _dialDedupTtl = Duration(seconds: 4);
  static const Duration _minReconnectInterval = Duration(seconds: 2);
  static const int _syncTickBusyMs = 30000;
  static const int _syncTickIdleMs = 90000;
  static const Duration _syncTickDialMaxBackoff = Duration(minutes: 10);
  static const Duration _connectivityDebounce = Duration(milliseconds: 800);
  static const int _maxStaleRetries = 8;
  static const Duration _maxStaleRetryInterval = Duration(minutes: 30);

  // Auto-rediscovers a peer whose cached endpoint died (e.g. the Mac's DHCP
  // address changed): after this many consecutive authorized dial failures,
  // run one full /24 scan — throttled by the cooldown so a dead address can't
  // trigger a scan on every tick.
  static const int _autoRediscoverFailThreshold = 2;
  static const Duration _autoRediscoverCooldown = Duration(minutes: 10);

  // File transfer (see sync/file_transfer.dart).
  /// 1 MiB plaintext ≈ 1.37 MiB base64 frame — well under the 2 MiB cap and
  /// half the per-frame overhead of the old 512 KiB size.
  static const int fileChunkSize = 1024 * 1024;
  static const int fileMaxBytes = 1024 * 1024 * 1024;
  static const int _maxIncomingFilesPerPeer = 4;
  static const int _maxIncomingFilesTotal = 8;
  static const int _maxIncomingAggregateBytes = 2 * 1024 * 1024 * 1024;
  static const Duration _fileIncomingIdleTimeout = Duration(minutes: 2);
  final Map<(String, String), _IncomingFileTransfer> _incomingFiles = {};
  final Map<(String, String), Completer<bool>> _fileAckWaiters = {};
  final Map<String, FileSendCancellation> _outgoingFileCancellations = {};
  final Set<String> _outgoingFilePeers = {};

  /// Cached at init so file.meta handlers can resolve the receive directory
  /// synchronously (StoragePaths goes through a MethodChannel).
  String? _receiveDirPath;

  final Map<String, DiscoveredPeer> _discoveredPeers = {};
  final _devicesChangedController = StreamController<List<String>>.broadcast();
  final _peersChangedController =
      StreamController<List<DiscoveredPeer>>.broadcast();
  final _fileReceivedController = StreamController<String>.broadcast();
  final _fileProgressController = StreamController<FileProgress>.broadcast();

  Stream<List<String>> get onDevicesChanged => _devicesChangedController.stream;
  Stream<List<DiscoveredPeer>> get onPeersChanged =>
      _peersChangedController.stream;
  Stream<String> get onFileReceived => _fileReceivedController.stream;
  Stream<FileProgress> get onFileProgress => _fileProgressController.stream;

  // Event-driven UI revision; no polling or retained UI objects.
  final connectionRevision = ValueNotifier<int>(0);
  void _notifyConnectionChanged() => connectionRevision.value++;
  RelayConnectionState get relayConnectionState =>
      _relay?.state ?? RelayConnectionState.disabled;
  Set<String> get relayOnlineDevices => _relay?.onlineDevices ?? const {};
  Map<String, String> get relayPeerNames => _relay?.peerNames ?? const {};
  bool get relayPresenceKnown => _relay?.presenceKnown ?? false;
  void refreshRelayPeers() => _relay?.refreshPeers();
  bool get hasLanSession =>
      _sessions.values.any((s) => !s.host.startsWith('relay:'));
  bool get hasRelaySession =>
      _sessions.values.any((s) => s.host.startsWith('relay:'));

  SyncRelayClient? _relay;
  ServerSocket? _server;
  final Map<String, _Session> _sessions = {};
  final Set<Socket> _handshakeSockets = {};
  final List<_PendingFrame> _pendingQueue = [];
  final Map<String, double> _reconnectBackoffSec = {};
  final Map<String, Timer> _reconnectTimers = {};
  final Map<String, DateTime> _lastDialAt = {};
  final Map<String, Set<String>> _inFlightHashes = {};
  final Map<String, ({int failures, DateTime nextAllowedAt})>
  _syncTickDialBackoff = {};
  final Map<String, ({int count, DateTime lastAt})> _staleRetryState = {};
  Timer? _connectivityDebounceTimer;
  final Map<String, DateTime> _lastReconnectAttempt = {};

  Timer? _scanDebounceTimer;
  Timer? _pingTimer;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  final _discoveryRefresh = DiscoveryRefreshCoordinator();
  Future<void>? _discoveryTask;
  int _discoveryGeneration = 0;
  int _activeDiscoveryGeneration = 0;
  bool _activeDiscoveryFull = false;
  bool _activeDiscoveryExplicit = false;
  final discoveryProgress = ValueNotifier<DiscoveryProgress>(
    const DiscoveryProgress(),
  );
  int _autoRediscoverFailStreak = 0;
  DateTime? _lastAutoRediscoverAt;

  /// Preserve full-scan intent across debounce calls.
  bool _pendingAutoFullScan = false;
  Future<void> _iosLifecycleTask = Future<void>.value();
  final SyncRunLifecycle _runLifecycle = SyncRunLifecycle();

  bool _isRunCurrent(int epoch) => isEnabled && _runLifecycle.isCurrent(epoch);

  bool isEnabled = false;
  bool get isServerRunning => _server != null;
  int port = 5566;
  List<String> clipboardSyncPeerIds = [];
  List<String> notificationSyncPeerIds = [];
  String peerId = '';
  String displayName = 'Android';
  final SyncCrypto _crypto = SyncCrypto();
  final SyncDiagnostics diagnostics = SyncDiagnostics();
  final _textDeliveryReceipts = TextDeliveryReceipts();

  final _lastHistoryFetchAt = <String, DateTime>{};

  /// Catch-up only — must not match FGS syncTick (30s) or Mac will replay
  /// ~200 history frames every tick.
  static const _historyFetchThrottle = Duration(minutes: 15);
  static const _pendingAckRetryAge = Duration(seconds: 45);
  final _lastHistoryFetchResponse = <String, DateTime>{};
  static const _historyFetchRespondThrottle = Duration(seconds: 30);
  static const _historyFetchRespondLimit = 200;

  /// Per-peer coalesce after we send `history.fetch` (silence debounce + hard max).
  final Map<String, _HistoryFetchCatchUp> _historyFetchCatchUp = {};
  static const _historyFetchCatchUpDebounce = Duration(seconds: 2);
  static const _historyFetchCatchUpMaxWait = Duration(seconds: 8);

  DateTime? _lastSyncTickDiscovery;
  static const _syncTickDiscoveryMinGap = Duration(minutes: 5);

  /// Peers with a live session right now (diagnostics page).
  Set<String> get connectedPeerIds => _sessions.keys.toSet();

  List<String> get authorizedPeerIds =>
      {...clipboardSyncPeerIds, ...notificationSyncPeerIds}.toList()..sort();

  /// A full /24 scan writes a dial-dedup entry per host (~254 keys). They are
  /// only meaningful for seconds; drop the stale ones after each scan instead
  /// of letting the per-'ip:port' timestamp maps grow forever.
  void _pruneStaleTimestampMaps() {
    final now = DateTime.now();
    _lastDialAt.removeWhere(
      (_, t) => now.difference(t) > const Duration(minutes: 1),
    );
    _lastReconnectAttempt.removeWhere(
      (_, t) => now.difference(t) > const Duration(minutes: 1),
    );
    _lastHistoryFetchResponse.removeWhere(
      (_, t) => now.difference(t) > const Duration(minutes: 5),
    );
  }

  List<DiscoveredPeer> get availablePeers {
    final list = _discoveredPeers.values.toList()
      ..sort(
        (a, b) =>
            a.displayName.toLowerCase().compareTo(b.displayName.toLowerCase()),
      );
    return list;
  }

  List<String> get availableDeviceNames =>
      availablePeers.map((p) => p.displayName).toList();

  /// Publish relay presence immediately once a peer has announced its LAN
  /// `peerId`, even before a data tunnel is opened. Keeps remote devices
  /// visible under their canonical `lanPeerId` (never raw `relayDeviceId`).
  void _publishRelayPeers() {
    final relay = _relay;
    if (relay == null || !relay.presenceKnown) return;
    final peers = relay.resolvedPeers;
    _discoveredPeers.removeWhere(
      (id, peer) =>
          peer.host.startsWith('relay:') &&
          !peers.containsKey(id) &&
          !_sessions.containsKey(id),
    );
    for (final entry in peers.entries) {
      final id = entry.key;
      final existing = _discoveredPeers[id];
      if (existing != null && !existing.host.startsWith('relay:')) continue;
      _discoveredPeers[id] = DiscoveredPeer(
        peerId: id,
        displayName: entry.value.name,
        host: 'relay:$id',
        port: entry.value.port,
      );
    }
    _emitPeers();
  }

  /// Snapshot only; the iOS share extension owns its short-lived direct client.
  Future<Map<String, Object>> shareExtensionConfiguration() async {
    final cached = await _readEndpointCache();
    final liveIDs = availablePeers.map((peer) => peer.peerId).toSet();
    return {
      'name': displayName,
      'port': port,
      'peers': [
        for (final peer in availablePeers)
          {
            'peerId': peer.peerId,
            'name': peer.displayName,
            'host': peer.host,
            'port': peer.port,
          },
        for (final peer in cached)
          if (!liveIDs.contains(peer['peerId'])) peer,
      ].take(128).toList(),
    };
  }

  // -----------------------------------------------------------------------
  // Init / lifecycle
  // -----------------------------------------------------------------------

  Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    // Discard only old encoded ciphertext from private-key builds, once.
    if (prefs.getInt('lanDefaultKeyVersion') != 1) {
      await PendingSyncRepository.instance.clearAll();
      await prefs.setInt('lanDefaultKeyVersion', 1);
    }
    isEnabled = prefs.getBool('syncEnabled') ?? false;
    port = prefs.getInt('syncPort') ?? 5566;
    peerId = prefs.getString('peerId') ?? '';
    _installNativeCryptoHook();
    // Regenerate if empty OR not a canonical UUID. Protocol-v1 stored peerId as
    // "Android-<8hex>" / "iOS-<8hex>"; those legacy values revive verbatim and
    // corrupt session identity (adoptSession dedup, role arbitration, auth lists).
    if (peerId.isEmpty || !_isValidUuid(peerId)) {
      if (peerId.isNotEmpty) {
        appLog(
          'peerId invalid format, regenerating: $peerId',
          level: 'warning',
        );
        await _pruneLegacyAuthorizedPeerIds(prefs, oldPeerId: peerId);
      }
      peerId = const Uuid().v4();
      await prefs.setString('peerId', peerId);
    }
    displayName =
        prefs.getString('deviceName') ??
        (Platform.isAndroid
            ? 'Android'
            : Platform.isIOS
            ? 'iPhone'
            : Platform.isWindows
            ? 'Windows'
            : 'Device');
    if (prefs.getInt('clipy.sync.transportVersion') != SyncEnvelope.version) {
      await PendingSyncRepository.instance.clearAll();
      await prefs.remove('clipy.sync.pairingSecret');
      await prefs.setInt('clipy.sync.transportVersion', SyncEnvelope.version);
    }
    _receiveDirPath = (await StoragePaths.receiveRootDirectory()).path;
    await _migrateAuthorizedPeerIds(prefs);
    await _migrateDualSyncAuth(prefs);
    clipboardSyncPeerIds = prefs.getStringList('clipboardSyncPeerIds') ?? [];
    notificationSyncPeerIds =
        prefs.getStringList('notificationSyncPeerIds') ?? [];
    await _pruneLegacyAuthorizedPeerIds(prefs);
    WidgetsBinding.instance.addObserver(this);
    if (isEnabled) {
      await start();
    }
  }

  /// Route file-chunk AES-GCM through native javax.crypto (ARMv8 crypto
  /// extensions). Pure-Dart pointycastle manages only tens of MB/s on a
  /// phone and is the transfer bottleneck. Any failure (non-Android, tests,
  /// native error) falls back to the pure-Dart path inside SyncCrypto.
  void _installNativeCryptoHook() {
    if (!Platform.isAndroid) return;
    var unavailable = false;
    SyncCrypto.nativeAesGcm = (op, key, nonce, plain, sealed) async {
      if (unavailable) return null;
      try {
        return await _syncCryptoChannel.invokeMethod<Uint8List>(op, {
          'key': key,
          'nonce': nonce,
          if (plain != null) 'plain': plain,
          if (sealed != null) 'sealed': sealed,
        });
      } on MissingPluginException {
        unavailable = true;
        return null;
      } catch (_) {
        // Transient native error (e.g. corrupt ciphertext tag): fall back to
        // pure Dart for this call without permanently disabling the fast path.
        return null;
      }
    };
  }

  /// Canonical UUID v4 format: 8-4-4-4-12 hex digits with hyphens.
  static final _uuidRegex = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  );

  static bool _isValidUuid(String id) => _uuidRegex.hasMatch(id);

  /// Remove legacy non-UUID entries (e.g. "Android-066f3806", raw display names)
  /// from all three auth lists. These point at identities that no longer exist
  /// after peerId regeneration or protocol-v1→v2 upgrade, and would silently
  /// block fanout to the real peer (which now has a proper UUID).
  Future<void> _pruneLegacyAuthorizedPeerIds(
    SharedPreferences prefs, {
    String? oldPeerId,
  }) async {
    bool prune(List<String> list, String key) {
      final before = list.length;
      final kept = list.where(_isValidUuid).toList();
      if (oldPeerId != null) kept.remove(oldPeerId);
      if (kept.length == before) return false;
      prefs.setStringList(key, kept);
      return true;
    }

    final clip = prefs.getStringList('clipboardSyncPeerIds') ?? [];
    final notif = prefs.getStringList('notificationSyncPeerIds') ?? [];
    final union = prefs.getStringList('authorizedPeerIds') ?? [];
    var changed = false;
    changed = prune(clip, 'clipboardSyncPeerIds') || changed;
    changed = prune(notif, 'notificationSyncPeerIds') || changed;
    changed = prune(union, 'authorizedPeerIds') || changed;
    // Legacy v1 list stored display names, never valid peerIds — clear once.
    if (prefs.getStringList('authorizedDevices') != null) {
      await prefs.remove('authorizedDevices');
      changed = true;
    }
    if (changed) {
      clipboardSyncPeerIds = prefs.getStringList('clipboardSyncPeerIds') ?? [];
      notificationSyncPeerIds =
          prefs.getStringList('notificationSyncPeerIds') ?? [];
    }
  }

  Future<void> _migrateAuthorizedPeerIds(SharedPreferences prefs) async {
    if (prefs.getBool('authorizedPeerIdsMigrated') ?? false) return;
    final legacy = prefs.getStringList('authorizedDevices') ?? [];
    if (legacy.isEmpty) {
      await prefs.setBool('authorizedPeerIdsMigrated', true);
      return;
    }
    final peerIds = {...(prefs.getStringList('authorizedPeerIds') ?? [])};
    for (final name in legacy) {
      final match = availablePeers.where((p) => p.displayName == name);
      if (match.isNotEmpty) peerIds.add(match.first.peerId);
    }
    final sorted = peerIds.toList()..sort();
    await prefs.setStringList('authorizedPeerIds', sorted);
    await prefs.setBool('authorizedPeerIdsMigrated', true);
  }

  /// One-shot: copy legacy authorizedPeerIds into both capability lists.
  Future<void> _migrateDualSyncAuth(SharedPreferences prefs) async {
    if (prefs.getBool('dualSyncAuthMigrated') ?? false) return;
    final legacy = prefs.getStringList('authorizedPeerIds') ?? [];
    if (prefs.getStringList('clipboardSyncPeerIds') == null) {
      await prefs.setStringList('clipboardSyncPeerIds', legacy);
    }
    if (prefs.getStringList('notificationSyncPeerIds') == null) {
      await prefs.setStringList('notificationSyncPeerIds', legacy);
    }
    await prefs.setBool('dualSyncAuthMigrated', true);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (Platform.isIOS && isEnabled) {
      if (state == AppLifecycleState.paused ||
          state == AppLifecycleState.hidden) {
        _iosLifecycleTask = _iosLifecycleTask.then((_) => stop()).catchError((
          Object error,
        ) {
          appLog('iOS background stop failed: $error', level: 'warning');
        });
      } else if (state == AppLifecycleState.resumed) {
        _iosLifecycleTask = _iosLifecycleTask
            .then((_) async {
              await ensureStartedIfEnabled();
              triggerCrossBandDiscovery();
            })
            .catchError((Object error) {
              appLog('iOS foreground restart failed: $error', level: 'warning');
            });
      }
      return;
    }
    if (state == AppLifecycleState.resumed && isEnabled) {
      triggerCrossBandDiscovery();
    }
  }

  /// Called from FGS / Application after process rebuild. Idempotent.
  Future<void> ensureStartedIfEnabled() async {
    if (!isEnabled) return;
    if (_server != null) return;
    await start();
  }

  /// FGS tick: reconnect missing peers and flush pending. Does **not**
  /// send history.fetch (that caused Mac to push 200 entries every 30s).
  ///
  /// Returns next delay in ms: busy 30s or idle 90s.
  Future<int> onSyncTick() async {
    if (!isEnabled) return _syncTickIdleMs;
    // Zombie-socket guard: `_startServer`'s `onDone`/`onError` null out
    // `_server` when the listening stream closes, so a null check here is a
    // reliable liveness signal and triggers a rebind without platform re-entry.
    if (_server == null) {
      await _rebindServer();
      return _syncTickBusyMs;
    }
    var busy = false;
    var needDiscovery = false;
    final now = DateTime.now();
    final authorized = authorizedPeerIds;
    for (final id in authorized) {
      if (_sessions.containsKey(id)) {
        _syncTickDialBackoff.remove(id);
        final pending = await PendingSyncRepository.instance.pendingHashes(id);
        if (pending.isNotEmpty || (_inFlightHashes[id]?.isNotEmpty ?? false)) {
          busy = true;
        }
        unawaited(_flushPending(id));
      } else {
        final backoff = _syncTickDialBackoff[id];
        if (backoff != null && now.isBefore(backoff.nextAllowedAt)) {
          // Offline peer is still in exponential backoff; do not spin in 30s busy mode.
          continue;
        }
        final failures = (backoff?.failures ?? 0) + 1;
        final delaySec = (30 * (1 << (failures - 1).clamp(0, 5))).clamp(
          30,
          _syncTickDialMaxBackoff.inSeconds,
        );
        _syncTickDialBackoff[id] = (
          failures: failures,
          nextAllowedAt: now.add(Duration(seconds: delaySec)),
        );
        busy = true;
        needDiscovery = true;
        unawaited(_connectPeer(id, reason: 'syncTick'));
      }
    }
    if (needDiscovery) {
      final last = _lastSyncTickDiscovery;
      if (last == null || now.difference(last) >= _syncTickDiscoveryMinGap) {
        _lastSyncTickDiscovery = now;
        // Authorized cache dial only — full /24 is user refresh.
        appLog('syncTick authorized cache dial (peers missing session)');
        triggerCrossBandDiscovery(scanFullSubnet: false);
      }
    }
    final next = busy ? _syncTickBusyMs : _syncTickIdleMs;
    return next;
  }

  Future<void> _startRelay(int epoch) async {
    final prefs = await SharedPreferences.getInstance();
    final url = prefs.getString('syncRelayURL') ?? '';
    final token = await ClipyRelayIdentity.config();
    if (!_isRunCurrent(epoch) ||
        prefs.getBool('syncRelayEnabled') != true ||
        !SyncRelayClient.validUrl(url) ||
        token.length < 32) {
      return;
    }
    final addresses = await localIPv4Addresses();
    if (!_isRunCurrent(epoch)) return;
    _relay?.stop();
    _relay = SyncRelayClient(
      url: url,
      token: token,
      id: peerId,
      name: displayName,
      port: port,
      addresses: addresses,
      onStateChanged: (_) {
        if (!_isRunCurrent(epoch)) return;
        _publishRelayPeers();
        _notifyConnectionChanged();
      },
      onPeerAvailable: () =>
          _probeNetworkSessions(trigger: 'relayPeerAvailable'),
      onLog: (message) => appLog(message, level: 'warning', console: true),
      hasSession: (id) => _sessions.containsKey(id),
      tryLan: (id, host, port) => _dial(
        host,
        port,
        reason: 'direct',
        peerId: id,
        runEpoch: epoch,
        timeout: const Duration(milliseconds: 800),
      ),
      onSocket: (id, socket) {
        if (!_isRunCurrent(epoch)) {
          socket.destroy();
          return;
        }
        unawaited(
          _performHandshake(
            socket,
            host: 'relay:$id',
            inbound: peerId.compareTo(id) > 0,
            runEpoch: epoch,
            expectedPeerId: id,
          ),
        );
      },
    );
    _relay!.start();
  }

  Future<void> updateRelaySettings({
    required bool enabled,
    required String url,
    required String token,
    String? deviceId,
    String accessKey = '',
    String? accessPassword,
    bool forceRelayRestart = false,
  }) async {
    if (accessPassword != null &&
        !RelayConfiguration.validPassword(accessPassword)) {
      throw const FormatException('invalidRelayPassword');
    }
    url = url.trim();
    if (!SyncRelayClient.validUrl(url)) {
      throw const FormatException('invalidRelayURL');
    }
    token = token.trim();
    accessKey = accessKey.trim();
    final prefs = await SharedPreferences.getInstance();
    final savedDevice = prefs.getString('syncRelayDeviceId') ?? peerId;
    final device = (deviceId ?? savedDevice).trim();
    final savedPassword = await ClipyRelayIdentity.accessPassword(url);
    if (enabled && (accessPassword ?? savedPassword).isEmpty) {
      throw const FormatException('relayPasswordRequired');
    }
    if (!forceRelayRestart &&
        (accessPassword == null || accessPassword == savedPassword) &&
        token.isEmpty &&
        accessKey.isEmpty &&
        device == savedDevice &&
        (prefs.getBool('syncRelayEnabled') ?? false) == enabled &&
        (prefs.getString('syncRelayURL') ?? '') == url) {
      return;
    }
    final existing = await ClipyRelayIdentity.config();
    final configured = await ClipyRelayIdentity.prepareConfig(
      existing: existing,
      device: device,
      accessKey: accessKey,
      enrollment: token,
    );
    if (enabled && (!SyncRelayClient.validUrl(url) || configured.isEmpty)) {
      throw const FormatException('enrollmentRequired');
    }
    if (accessPassword != null && accessPassword != savedPassword) {
      await ClipyRelayIdentity.saveAccessPassword(url, accessPassword);
    }
    if (configured != existing) await ClipyRelayIdentity.saveConfig(configured);
    await prefs.setString('syncRelayDeviceId', device);
    await prefs.setString('syncRelayURL', url);
    await prefs.remove('syncRelayToken');
    await prefs.setBool('syncRelayEnabled', enabled);
    if (_runLifecycle.isActive) {
      final epoch = _runLifecycle.epoch;
      // A relay edit must not restart the LAN listener, clear discovered
      // devices, cancel LAN transfers, or reset outgoing sharing choices.
      _relay?.stop();
      _relay = null;
      final relayPeers = _sessions.entries
          .where((entry) => entry.value.host.startsWith('relay:'))
          .map((entry) => entry.key)
          .toList();
      for (final id in relayPeers) {
        // A direct session may have replaced the old tunnel while awaiting.
        if (_sessions[id]?.host.startsWith('relay:') == true) {
          await _closeSession(
            id,
            scheduleReconnect: false,
            reason: 'relayRestart',
          );
        }
      }
      if (_isRunCurrent(epoch)) await _startRelay(epoch);
      _notifyConnectionChanged();
    }
  }

  Future<void> start() async {
    if (_runLifecycle.isActive && _server != null) return;
    appLog('SyncManager v3 starting...');
    final epoch = _runLifecycle.begin();
    unawaited(_sweepOrphanedPartFiles());
    unawaited(PendingSyncRepository.instance.cleanOld());
    unawaited(PendingTextSyncRepository.instance.cleanOld());
    unawaited(NotificationRepository.instance.cleanOldPendingSync());
    final ok = await _startServer(epoch);
    if (!ok) {
      if (_isRunCurrent(epoch)) {
        _runLifecycle.stop();
        appLog('Server failed to start', level: 'error');
      }
      return;
    }
    if (!_isRunCurrent(epoch)) return;
    await _startRelay(epoch);
    _startConnectivityMonitoring();
    await _startForegroundService();
    if (!_isRunCurrent(epoch)) return;
    _startPingTimer();
    await _loadEndpointCache();
    if (!_isRunCurrent(epoch)) return;
    triggerCrossBandDiscovery();
  }

  /// Re-bind the listening socket and auxiliary loops WITHOUT calling back
  /// into the platform (i.e. no `_startForegroundService()`). Safe to call
  /// from within an inbound `syncTick` MethodChannel handler — `start()`
  /// would otherwise re-enter Kotlin (`startForegroundSync`) while the outer
  /// `syncTick` Result is still pending, risking a deadlocked tick loop.
  /// `start()` is still used for user/init paths where FGS may not be up yet.
  Future<void> _rebindServer() async {
    if (!isEnabled) return;
    final epoch = _runLifecycle.isActive
        ? _runLifecycle.epoch
        : _runLifecycle.begin();
    appLog('Rebinding ServerSocket (no platform re-entry)...');
    final ok = await _startServer(epoch);
    if (!ok) {
      if (_isRunCurrent(epoch)) {
        appLog('Server failed to rebind', level: 'error');
      }
      return;
    }
    if (!_isRunCurrent(epoch)) return;
    _startConnectivityMonitoring();
    if (_relay == null) await _startRelay(epoch);
    _startPingTimer();
    await _loadEndpointCache();
    if (!_isRunCurrent(epoch)) return;
    triggerCrossBandDiscovery();
  }

  Future<void> stop() async {
    _textDeliveryReceipts.cancelAll();
    for (final cancellation in _outgoingFileCancellations.values) {
      cancellation.cancel();
    }
    _relay?.stop();
    _relay = null;
    // Invalidate outstanding bind/connect/handshake/scan work before the first
    // await. iOS keeps isEnabled=true while backgrounded, so that flag alone
    // cannot prevent a late socket from reviving the listener.
    _runLifecycle.stop();
    appLog('SyncManager v2 stopping...');
    // These sockets have not reached _sessions yet, so the normal session
    // cleanup below cannot close them. Destroying them wakes the handshake
    // wait immediately instead of leaving a background socket for its timeout.
    for (final socket in _handshakeSockets.toList()) {
      socket.destroy();
    }
    _handshakeSockets.clear();
    _connectivitySub?.cancel();
    _connectivitySub = null;
    _connectivityDebounceTimer?.cancel();
    _connectivityDebounceTimer = null;
    _syncTickDialBackoff.clear();
    _staleRetryState.clear();
    _networkProbeTimer?.cancel();
    _networkProbeTimer = null;
    _scanDebounceTimer?.cancel();
    _scanDebounceTimer = null;
    _pingTimer?.cancel();
    _pingTimer = null;
    for (final t in _reconnectTimers.values) {
      t.cancel();
    }
    _reconnectTimers.clear();
    _reconnectBackoffSec.clear();
    _discoveryTask = null;
    discoveryProgress.value = const DiscoveryProgress();
    _discoveryRefresh.reset();
    _pendingAutoFullScan = false;
    for (final e in _historyFetchCatchUp.entries) {
      e.value.debounce?.cancel();
      e.value.maxWait?.cancel();
      if (e.value.items.isNotEmpty) {
        unawaited(_ingestHistoryFetchCatchUp(e.key, List.of(e.value.items)));
      }
    }
    _historyFetchCatchUp.clear();
    final partFiles = _incomingFiles.values.map((f) => f.partFile).toList();
    for (final id in _sessions.keys.toList()) {
      _discardIncomingFilesFrom(id);
    }
    for (final key in _incomingFiles.keys.toList()) {
      _discardIncomingFile(key);
    }
    for (final waiter in _fileAckWaiters.values) {
      if (!waiter.isCompleted) waiter.complete(false);
    }
    _fileAckWaiters.clear();
    final closingSessions = Map<String, _Session>.from(_sessions);
    for (final entry in closingSessions.entries) {
      _clearMacScreen(entry.key);
      final s = entry.value;
      s.writer.close();
      s.fileReceiveFlow?.close();
      await s.subscription?.cancel();
      try {
        await s.socket.close();
      } catch (_) {}
      if (identical(_sessions[entry.key], s)) _sessions.remove(entry.key);
    }
    _inFlightHashes.clear();
    _pendingQueue.clear();
    final listeningServer = _server;
    await listeningServer?.close();
    if (identical(_server, listeningServer)) _server = null;
    await Future.wait(partFiles.map(_deleteQuietly));
    await _stopForegroundService();
    if (!_runLifecycle.isActive) {
      _discoveredPeers.clear();
      _emitPeers();
    }
  }

  Future<void> _startForegroundService() async {
    if (!Platform.isAndroid) return;
    try {
      await _fgsChannel.invokeMethod<bool>('startForegroundSync');
    } catch (e) {
      appLog('startForegroundSync failed: $e', level: 'warning');
    }
  }

  Future<void> _stopForegroundService() async {
    if (!Platform.isAndroid) return;
    try {
      await _fgsChannel.invokeMethod<bool>('stopForegroundSync');
    } catch (e) {
      appLog('stopForegroundSync failed: $e', level: 'warning');
    }
  }

  Timer? _networkProbeTimer;
  DateTime? _lastRelayPeerProbe;

  Future<void> setClipboardSyncTarget(
    String peerId, {
    required bool enabled,
  }) async {
    final updated = List<String>.from(clipboardSyncPeerIds);
    if (enabled) {
      if (!updated.contains(peerId)) updated.add(peerId);
    } else {
      updated.remove(peerId);
    }
    clipboardSyncPeerIds = updated;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('clipboardSyncPeerIds', clipboardSyncPeerIds);
    await prefs.setStringList('authorizedPeerIds', authorizedPeerIds);
    triggerCrossBandDiscovery();
    if (enabled && _sessions.containsKey(peerId)) {
      unawaited(_flushPending(peerId));
    }
  }

  Future<void> setNotificationSyncTarget(
    String peerId, {
    required bool enabled,
  }) async {
    final updated = List<String>.from(notificationSyncPeerIds);
    if (enabled) {
      if (!updated.contains(peerId)) updated.add(peerId);
    } else {
      updated.remove(peerId);
    }
    notificationSyncPeerIds = updated;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
      'notificationSyncPeerIds',
      notificationSyncPeerIds,
    );
    await prefs.setStringList('authorizedPeerIds', authorizedPeerIds);
    triggerCrossBandDiscovery();
    if (enabled && _sessions.containsKey(peerId)) {
      unawaited(_flushPending(peerId));
    }
  }

  /// Legacy: toggles both clipboard and notification for [peerId].
  Future<void> setSyncTarget(String peerId, {required bool enabled}) async {
    await setClipboardSyncTarget(peerId, enabled: enabled);
    await setNotificationSyncTarget(peerId, enabled: enabled);
  }

  Future<void> removeAuthorizedPeer(String peerId) async {
    clipboardSyncPeerIds = List<String>.from(clipboardSyncPeerIds)
      ..remove(peerId);
    notificationSyncPeerIds = List<String>.from(notificationSyncPeerIds)
      ..remove(peerId);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('clipboardSyncPeerIds', clipboardSyncPeerIds);
    await prefs.setStringList(
      'notificationSyncPeerIds',
      notificationSyncPeerIds,
    );
    await prefs.setStringList('authorizedPeerIds', authorizedPeerIds);
  }

  Future<void> updateDeviceName(String name) async {
    final newName = name.trim();
    if (newName.isEmpty || newName == displayName) return;
    displayName = newName;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('deviceName', newName);
    if (isEnabled) {
      await stop();
      await Future.delayed(const Duration(seconds: 1));
      await start();
    }
  }

  /// The connection editor saves a complete, validated configuration once,
  /// rather than persisting partial port numbers on each keystroke.
  Future<void> updateConnectionSettings({
    required String name,
    required int listeningPort,
  }) async {
    final nextName = name.trim();
    if (nextName.isEmpty || listeningPort < 1 || listeningPort > 65535) {
      throw ArgumentError('Invalid connection settings');
    }
    if (displayName == nextName && port == listeningPort) {
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('deviceName', nextName);
    await prefs.setInt('syncPort', listeningPort);
    displayName = nextName;
    port = listeningPort;
    if (isEnabled) {
      await stop();
      await start();
    }
  }

  String? _encrypt(String text) => _crypto.encryptText(text);
  String? _decrypt(String text) => _crypto.decryptText(text);

  /// Record payload corruption independently of the connection handshake.
  String? _decryptFrom(String payload, String from, String type) {
    final text = _decrypt(payload);
    if (text == null) {
      appLog(
        '$type decrypt failed from ${from.substring(0, from.length.clamp(0, 8))}',
        level: 'warning',
      );
      diagnostics.noteError(from, 'decryptFailed');
    }
    return text;
  }

  static String? encryptStatic(String text) => instance._encrypt(text);
  static String? decryptStatic(String text) => instance._decrypt(text);
}
