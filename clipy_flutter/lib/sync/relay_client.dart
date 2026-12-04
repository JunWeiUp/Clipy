import 'relay_groups.dart';
import 'relay_identity.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:common_relay/common_relay.dart' as cr;
import 'package:sodium/sodium.dart';
import '../storage_paths.dart';
import 'relay_configuration.dart';

enum RelayConnectionState {
  disabled,
  connecting,
  ready,
  retrying,
  accessDenied,
}

class SyncRelayClient {
  SyncRelayClient({
    required this.url,
    required this.token,
    required this.id,
    required this.name,
    required this.port,
    required this.addresses,
    required this.hasSession,
    required this.tryLan,
    required this.onSocket,
    this.onStateChanged,
    this.onPeerAvailable,
    this.onLog,
    this.journal,
    this.allowLocalTest = false,
  });
  final String url, token, id, name;
  final int port;
  List<String> addresses;
  final bool Function(String) hasSession;
  final Future<void> Function(String, String, int) tryLan;
  final void Function(String, Socket) onSocket;
  final void Function(RelayConnectionState)? onStateChanged;
  final void Function()? onPeerAvailable;
  final void Function(String)? onLog;
  final cr.RelayJournal? journal;
  final bool allowLocalTest;
  cr.RelayClient? _refreshingClient;
  RelayConnectionState state = RelayConnectionState.disabled;
  static Future<cr.RelayJournal>? _journal;
  static Future<cr.RelayJournal> _loadJournal() async {
    final support = await StoragePaths.appStorageDirectory();
    return cr.RelayJournal(Directory('${support.path}/common-relay-journal'));
  }

  cr.RelayClient? _client;
  cr.RelayV2Pipe? _v2Pipe;
  cr.RelayV2Pipe? _refreshingV2;
  Timer? _timer;
  final _tunnels = <String, _RelayTunnel>{};
  final _openAttempts = <String, int>{};
  final _metadata = <String, Map<String, dynamic>>{};
  final _onlineDevices = <String>{};
  final _lastAnnouncedAt = <String, DateTime>{};
  static const Duration _presenceReannounceInterval = Duration(minutes: 5);
  bool _presenceKnown = false;
  Set<String> get onlineDevices => Set.unmodifiable(_onlineDevices);
  Map<String, String> get peerNames => Map.unmodifiable({
    for (final entry in _metadata.entries)
      if (entry.value['name'] is String &&
          (entry.value['name'] as String).isNotEmpty)
        entry.key: entry.value['name'] as String,
  });

  /// Online relay peers that have announced a valid LAN `peerId`, keyed by
  /// `lanPeerId` (never raw `relayDeviceId` and never self).
  Map<String, ({String relayId, String name, int port})> get resolvedPeers {
    final result = <String, ({String relayId, String name, int port})>{};
    for (final entry in _metadata.entries) {
      final lanId = _lanPeer(entry.key);
      if (lanId == null || lanId == id) continue;
      final peerName = entry.value['name'];
      final peerPort = entry.value['port'];
      result[lanId] = (
        relayId: entry.key,
        name: (peerName is String && peerName.isNotEmpty) ? peerName : lanId,
        port: peerPort is int ? peerPort : port,
      );
    }
    return Map.unmodifiable(result);
  }

  bool get presenceKnown => _presenceKnown;
  void _notifyPresence() => onStateChanged?.call(state);
  bool _stopped = false;
  int _retry = 1;
  bool _running = false, _restartRequested = false;
  // A refresh can arrive while the socket is reconnecting. Keep it pending
  // so a UI refresh during a Wi-Fi/mobile handoff is not silently discarded.
  bool _refreshRequested = false;
  bool get _isV2 => Uri.tryParse(url)?.path == '/v2/ws';
  String get _v2BaseUrl {
    final u = Uri.parse(url);
    final scheme = u.scheme == 'ws' ? 'http' : 'https';
    final portPart = u.hasPort ? ':${u.port}' : '';
    return '$scheme://${u.host}$portPart';
  }

  void _setState(RelayConnectionState value) {
    if (state == value) return;
    state = value;
    onStateChanged?.call(value);
  }

  static bool validUrl(String text) {
    final uri = Uri.tryParse(text);
    return uri != null &&
        uri.scheme == 'wss' &&
        uri.host.isNotEmpty &&
        uri.userInfo.isEmpty &&
        !uri.hasQuery &&
        !uri.hasFragment &&
        (uri.path == '/relay/v1/ws' || uri.path == '/v2/ws');
  }

  void start() => unawaited(_run());

  void updateAddresses(List<String> next) {
    addresses = List<String>.of(next);
    _lastAnnouncedAt.clear();
  }

  void networkChanged() {
    if (_stopped) return;
    _retry = 1;
    _restartRequested = _running;
    _timer?.cancel();
    if (_running) {
      unawaited(_client?.close());
      unawaited(_v2Pipe?.close());
    } else {
      unawaited(_run());
    }
  }

  /// Close the current relay transport and let `_run`/`_runV2` reconnect using
  /// exponential backoff (1s -> 30s) rather than immediate zero-delay churn.
  void _reconnectWithBackoff() {
    if (_stopped || !_running) return;
    _restartRequested = false;
    unawaited(_client?.close());
    unawaited(_v2Pipe?.close());
  }

  bool _shouldAnnounce(String peer, {bool force = false}) {
    final now = DateTime.now();
    if (!force) {
      final last = _lastAnnouncedAt[peer];
      if (last != null && now.difference(last) < _presenceReannounceInterval) {
        return false;
      }
    }
    _lastAnnouncedAt[peer] = now;
    return true;
  }

  void refreshPeers({bool userInitiated = true}) {
    if (_stopped) return;
    if (!_running) {
      if (!userInitiated &&
          (state == RelayConnectionState.accessDenied ||
              (_timer?.isActive ?? false))) {
        return;
      }
      _refreshRequested = true;
      _timer?.cancel();
      unawaited(_run());
      return;
    }
    if (_isV2) {
      final pipe = _v2Pipe;
      if (pipe == null || state != RelayConnectionState.ready) {
        _refreshRequested = true;
        return;
      }
      _refreshRequested = false;
      unawaited(_refreshV2(pipe).catchError((Object _) {}));
      return;
    }
    final client = _client;
    if (client == null || state != RelayConnectionState.ready) {
      _refreshRequested = true;
      return;
    }
    _refreshRequested = false;
    unawaited(_refresh(client).catchError((Object _) {}));
  }

  String? _relayIdForPeer(String peer) {
    if (_metadata.containsKey(peer)) return peer;
    for (final entry in _metadata.entries) {
      if (_lanPeer(entry.key) == peer) return entry.key;
    }
    return null;
  }

  /// Open a data tunnel on demand when a user sends to a relay-only peer.
  /// `peer` may be a LAN `peerId` (the normal SyncManager identifier) or a
  /// relay device ID; metadata is keyed by relay device ID.
  void openPeer(String peer) {
    if (_stopped) return;
    if (state != RelayConnectionState.ready) {
      _refreshRequested = true;
      return;
    }
    final relayId = _relayIdForPeer(peer);
    final info = relayId != null ? _metadata[relayId] : null;
    if (relayId == null || info == null) {
      final attempts = (_openAttempts[peer] ?? 0) + 1;
      if (attempts > 4) {
        _openAttempts.remove(peer);
        return;
      }
      _openAttempts[peer] = attempts;
      refreshPeers();
      Timer(const Duration(milliseconds: 250), () {
        if (!_stopped) openPeer(peer);
      });
      return;
    }
    _openAttempts.remove(peer);
    if (_isV2) {
      final pipe = _v2Pipe;
      if (pipe != null) unawaited(_openV2(relayId, info));
    } else {
      final client = _client;
      if (client != null) unawaited(_open(relayId, info));
    }
  }

  Future<void> _announce(
    cr.RelayClient client,
    String peer, {
    bool force = false,
  }) async {
    if (!client.identity.trustedPeers.containsKey(peer)) return;
    if (!_shouldAnnounce(peer, force: force)) return;
    await client.sendOnline(
      peer,
      Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'type': 'clipy.presence',
            'peerId': id,
            'name': name,
            'port': port,
            'addresses': addresses.take(8).toList(),
          }),
        ),
      ),
    );
  }

  String? _lanPeer(String peer) =>
      RelayConfiguration.lanPeer(peer, _metadata[peer]);
  bool _hasSession(String peer) =>
      _lanPeer(peer) != null && hasSession(_lanPeer(peer)!);

  Future<void> _refresh(cr.RelayClient client) async {
    if (_stopped || !identical(_client, client)) return;
    for (final entry in _metadata.entries.toList()) {
      if (_lanPeer(entry.key) != null &&
          !_hasSession(entry.key) &&
          id.compareTo(_lanPeer(entry.key)!) < 0) {
        unawaited(_open(entry.key, entry.value));
      }
    }
    if (identical(_refreshingClient, client)) return;
    _refreshingClient = client;
    try {
      for (final raw in await client.peers().timeout(
        const Duration(seconds: 3),
      )) {
        if (_stopped || !identical(_client, client)) return;
        final peer = (raw as Map)['device'] as String;
        await _announce(client, peer, force: !_metadata.containsKey(peer));
      }
    } on TimeoutException {
      if (!_stopped && identical(_client, client)) _reconnectWithBackoff();
    } finally {
      if (identical(_refreshingClient, client)) _refreshingClient = null;
    }
  }

  Future<void> _run() async {
    if (_stopped || _running) return;
    if (_isV2) {
      await _runV2();
      return;
    }
    _running = true;
    _setState(RelayConnectionState.connecting);
    cr.RelayClient? client;
    SecureKey? key;
    bool denied = false;
    try {
      var c = jsonDecode(token) as Map<String, dynamic>;
      if (c.containsKey('group_entry')) {
        c = await ClipyRelayGroups.run(() async {
          final latest = await ClipyRelayGroups.load();
          if (latest.config['device'] != c['device']) {
            throw StateError('Identity changed');
          }
          await latest.refresh();
          await ClipyRelayGroups.persist(latest);
          return latest.config;
        });
      }
      if (c['app'] != 'clipy' ||
          c['device'] is! String ||
          !RelayConfiguration.validDevice(c['device'] as String)) {
        throw StateError('Device identity mismatch');
      }
      final sodium = await SodiumInit.init();
      key = SecureKey.fromList(sodium, cr.unhex(c['secret_key'] as String));
      final identity = cr.RelayIdentity(
        sodium: sodium,
        app: 'clipy',
        group: c['group'] as String,
        device: c['device'] as String,
        secretKey: key,
        publicKey: cr.unhex(c['public_key'] as String),
        trustedPeers: (c['trusted_peers'] as Map<String, dynamic>).map(
          (name, value) => MapEntry(name, cr.unhex(value as String)),
        ),
      );
      final journal =
          this.journal ??
          await (_journal ??= _loadJournal().catchError((Object error) {
            _journal = null;
            throw error;
          }));
      if (_stopped || _restartRequested) return;
      client = cr.RelayClient(identity, journal: journal);
      _client = client;
      final accessPassword = await ClipyRelayIdentity.accessPassword(url);
      await client.connect(
        url,
        c['token'] as String,
        password: accessPassword.isEmpty ? null : accessPassword,
        allowLocalTest: allowLocalTest,
      );
      if (_stopped || _restartRequested) return;
      _retry = 1;
      _setState(RelayConnectionState.ready);
      if (_refreshRequested) refreshPeers();
      final active = client;
      unawaited(_refresh(active).catchError((Object _) {}));
      _timer = Timer.periodic(
        const Duration(seconds: 30),
        (_) => unawaited(_refresh(active).catchError((Object _) {})),
      );
      await for (final event in client.events) {
        if (_stopped) break;
        switch (event['type']) {
          case 'group.changed':
            if (c['group_entry'] is Map<String, dynamic> &&
                (event['revision'] as int? ?? 0) >
                    (cr.RelayGroups.unpack(
                          c['group_entry'] as Map<String, dynamic>,
                        )['revision']
                        as int)) {
              await active.close();
            }
            break;
          case 'peer.up':
            onPeerAvailable?.call();
            unawaited(
              _announce(
                active,
                (event['identity'] as Map)['device'] as String,
              ).catchError((Object _) {}),
            );
            break;
          case 'peer.down':
            final peer = (event['identity'] as Map)['device'] as String;
            _metadata.remove(peer);
            _onlineDevices.remove(peer);
            _lastAnnouncedAt.remove(peer);
            _tunnels.remove(peer)?.close();
            _notifyPresence();
            break;
          case 'message':
            if (event['offline'] == true) break;
            final peer = event['from'] as String;
            Map<String, dynamic> info;
            try {
              info =
                  jsonDecode(utf8.decode(event['data'] as Uint8List))
                      as Map<String, dynamic>;
            } catch (_) {
              break;
            }
            if (info['type'] != 'clipy.presence' ||
                info['addresses'] is! List ||
                (info['addresses'] as List).length > 8 ||
                info['port'] is! int ||
                (info['port'] as int) < 1 ||
                (info['port'] as int) > 65535) {
              break;
            }
            final lanPeer = RelayConfiguration.lanPeer(peer, info);
            if (lanPeer == null || lanPeer == id) break;
            final first = !_metadata.containsKey(peer);
            _metadata[peer] = info;
            _onlineDevices.add(peer);
            _presenceKnown = true;
            _notifyPresence();
            if (first) {
              unawaited(_announce(active, peer).catchError((Object _) {}));
            }
            if (id.compareTo(lanPeer) < 0) unawaited(_open(peer, info));
            break;
          case 'stream.open':
            final peer = event['from'] as String;
            final lanId = _lanPeer(peer);
            final existingTunnel = _tunnels[peer];
            final rejectCrossed =
                existingTunnel != null &&
                (existingTunnel.stream != null ||
                    existingTunnel.v2Stream != null ||
                    (lanId != null && id.compareTo(lanId) < 0));
            if (lanId == null || _hasSession(peer) || rejectCrossed) {
              active.send({'type': 'stream.close', 'id': event['id']});
              break;
            }
            existingTunnel?.close();
            final tunnel = _RelayTunnel();
            _tunnels[peer] = tunnel;
            unawaited(() async {
              try {
                tunnel.stream = await active.acceptStream(event);
                await _bridge(peer, lanId, tunnel);
              } catch (e) {
                onLog?.call(
                  'Relay v1 inbound stream error peer=${lanId.substring(0, lanId.length.clamp(0, 8))}: ${e.runtimeType}: $e',
                );
              } finally {
                tunnel.close();
                if (identical(_tunnels[peer], tunnel)) _tunnels.remove(peer);
              }
            }());
            break;
        }
      }
    } catch (error) {
      denied = RegExp(r'\b401\b').hasMatch(error.toString());
      /* No request/credential logging. */
    } finally {
      _timer?.cancel();
      _client = null;
      _metadata.clear();
      _onlineDevices.clear();
      _lastAnnouncedAt.clear();
      _presenceKnown = false;
      for (final t in _tunnels.values.toList()) {
        t.close();
      }
      _tunnels.clear();
      await client?.close();
      key?.dispose();
      _running = false;
      final restart = _restartRequested;
      _restartRequested = false;
      if (!_stopped) {
        _setState(
          denied
              ? RelayConnectionState.accessDenied
              : RelayConnectionState.retrying,
        );
        if (!denied || restart) {
          _timer = Timer(
            restart ? Duration.zero : Duration(seconds: _retry),
            () => unawaited(_run()),
          );
          _retry = (_retry * 2).clamp(1, 30);
        }
      }
    }
  }

  Future<void> _open(String peer, Map<String, dynamic> info) async {
    final client = _client;
    final lanId = _lanPeer(peer);
    if (_stopped ||
        client == null ||
        lanId == null ||
        hasSession(lanId) ||
        _tunnels.containsKey(peer)) {
      return;
    }
    final tunnel = _RelayTunnel();
    _tunnels[peer] = tunnel;
    try {
      for (final raw in (info['addresses'] as List).take(2)) {
        final ip = InternetAddress.tryParse(raw as String);
        if (ip == null || ip.type != InternetAddressType.IPv4) continue;
        final b = ip.rawAddress;
        if (!(b[0] == 10 ||
            (b[0] == 172 && b[1] >= 16 && b[1] <= 31) ||
            (b[0] == 192 && b[1] == 168))) {
          continue;
        }
        await tryLan(lanId, raw, info['port'] as int);
      }
      if (_stopped || tunnel.closed || hasSession(lanId)) return;
      tunnel.stream = await client.openStream(peer);
      await _bridge(peer, lanId, tunnel);
    } catch (e) {
      onLog?.call(
        'Relay v1 outbound stream error peer=${lanId.substring(0, lanId.length.clamp(0, 8))}: ${e.runtimeType}: $e',
      );
    } finally {
      tunnel.close();
      if (identical(_tunnels[peer], tunnel)) _tunnels.remove(peer);
    }
  }

  Future<(Socket, Socket)> _openVerifiedLoopbackPair() async {
    final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    Socket? local;
    final unexpected = <Socket>[];
    late final StreamSubscription<Socket> sub;
    sub = listener.listen(
      (candidate) {
        if (local != null &&
            candidate.remoteAddress.address ==
                InternetAddress.loopbackIPv4.address &&
            candidate.remotePort == local.port &&
            !accepted.isCompleted) {
          accepted.complete(candidate);
        } else {
          unexpected.add(candidate);
        }
      },
      onError: (Object error, StackTrace st) {
        if (!accepted.isCompleted) accepted.completeError(error, st);
      },
      onDone: () {
        if (!accepted.isCompleted) {
          accepted.completeError(StateError('Loopback listener closed'));
        }
      },
    );
    try {
      local = await Socket.connect(InternetAddress.loopbackIPv4, listener.port);
      // Check if our own socket arrived before `local` was assigned.
      for (var i = 0; i < unexpected.length; i++) {
        final candidate = unexpected[i];
        if (candidate.remoteAddress.address ==
                InternetAddress.loopbackIPv4.address &&
            candidate.remotePort == local.port) {
          unexpected.removeAt(i);
          if (!accepted.isCompleted) accepted.complete(candidate);
          break;
        }
      }
      for (final stray in unexpected) {
        stray.destroy();
      }
      unexpected.clear();
      final bridge = await accepted.future.timeout(const Duration(seconds: 2));
      return (local, bridge);
    } catch (_) {
      local?.destroy();
      for (final stray in unexpected) {
        stray.destroy();
      }
      rethrow;
    } finally {
      await sub.cancel();
      await listener.close();
    }
  }

  Future<void> _bridge(String peer, String lanId, _RelayTunnel tunnel) async {
    final stream = tunnel.stream!;
    final (local, bridge) = await _openVerifiedLoopbackPair();
    tunnel.local = local;
    tunnel.bridge = bridge;
    if (_stopped || tunnel.closed || hasSession(lanId)) return;
    onSocket(lanId, local);
    final upload = () async {
      await for (final bytes in bridge) {
        await stream.send(bytes);
      }
    }();
    final download = () async {
      while (!stream.receivedFinal) {
        final bytes = await stream.receive();
        bridge.add(bytes);
        await bridge.flush();
      }
    }();
    try {
      await Future.any([upload, download]);
    } finally {
      unawaited(upload.catchError((Object _) {}));
      unawaited(download.catchError((Object _) {}));
    }
  }

  Future<void> _announceV2(
    cr.RelayV2Pipe pipe,
    String peer, {
    bool force = false,
  }) async {
    if (peer == pipe.identity.device ||
        !pipe.identity.trustedPeers.containsKey(peer)) {
      return;
    }
    if (!_shouldAnnounce(peer, force: force)) return;
    await pipe.sendMessage(
      peer,
      'clipy.presence',
      Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'type': 'clipy.presence',
            'peerId': id,
            'name': name,
            'port': port,
            'addresses': addresses.take(8).toList(),
          }),
        ),
      ),
    );
  }

  Future<void> _reconcilePresenceV2(
    cr.RelayV2Pipe pipe,
    List<String> peers,
  ) async {
    final online = peers.toSet();
    online.add(pipe.identity.device);
    var changed =
        !_presenceKnown ||
        _onlineDevices.length != online.length ||
        !_onlineDevices.containsAll(online);
    _onlineDevices
      ..clear()
      ..addAll(online);
    _presenceKnown = true;
    for (final existing in _metadata.keys.toList()) {
      if (!online.contains(existing)) {
        _metadata.remove(existing);
        _lastAnnouncedAt.remove(existing);
        _tunnels.remove(existing)?.close();
        changed = true;
      }
    }
    if (changed) _notifyPresence();
    for (final peer in peers) {
      if (_stopped || !identical(_v2Pipe, pipe)) return;
      if (peer == pipe.identity.device ||
          !pipe.identity.trustedPeers.containsKey(peer)) {
        continue;
      }
      final isNew = !_metadata.containsKey(peer);
      if (isNew) onPeerAvailable?.call();
      await _announceV2(pipe, peer, force: isNew);
    }
  }

  Future<void> _refreshV2(cr.RelayV2Pipe pipe) async {
    if (_stopped || !identical(_v2Pipe, pipe)) return;
    for (final entry in _metadata.entries.toList()) {
      if (_lanPeer(entry.key) != null &&
          !_hasSession(entry.key) &&
          id.compareTo(_lanPeer(entry.key)!) < 0) {
        unawaited(_openV2(entry.key, entry.value));
      }
    }
    if (identical(_refreshingV2, pipe)) return;
    _refreshingV2 = pipe;
    try {
      final peers = await pipe.peers(timeout: const Duration(seconds: 3));
      if (_stopped || !identical(_v2Pipe, pipe)) return;
      await _reconcilePresenceV2(pipe, peers);
    } on TimeoutException {
      if (!_stopped && identical(_v2Pipe, pipe)) _reconnectWithBackoff();
    } finally {
      if (identical(_refreshingV2, pipe)) _refreshingV2 = null;
    }
  }

  Future<void> _runV2() async {
    _running = true;
    _setState(RelayConnectionState.connecting);
    cr.RelayV2Client? v2Client;
    cr.RelayV2Pipe? pipe;
    SecureKey? key;
    bool denied = false;
    try {
      var c = jsonDecode(token) as Map<String, dynamic>;
      if (c.containsKey('group_entry')) {
        c = await ClipyRelayGroups.run(() async {
          final latest = await ClipyRelayGroups.load();
          if (latest.config['device'] != c['device']) {
            throw StateError('Identity changed');
          }
          await latest.refresh();
          await ClipyRelayGroups.persist(latest);
          return latest.config;
        });
      }
      if (c['app'] != 'clipy' ||
          c['device'] is! String ||
          !RelayConfiguration.validDevice(c['device'] as String)) {
        throw StateError('Device identity mismatch');
      }
      final sodium = await SodiumInit.init();
      key = SecureKey.fromList(sodium, cr.unhex(c['secret_key'] as String));
      final identity = cr.RelayIdentity(
        sodium: sodium,
        app: 'clipy',
        group: c['group'] as String,
        device: c['device'] as String,
        secretKey: key,
        publicKey: cr.unhex(c['public_key'] as String),
        trustedPeers: (c['trusted_peers'] as Map<String, dynamic>).map(
          (name, value) => MapEntry(name, cr.unhex(value as String)),
        ),
      );
      if (_stopped || _restartRequested) return;
      final accessPassword = await ClipyRelayIdentity.accessPassword(url);
      v2Client = cr.RelayV2Client(
        baseUrl: _v2BaseUrl,
        accessPassword: accessPassword,
        token: c['token'] as String,
        allowLocal: allowLocalTest,
      );
      pipe = cr.RelayV2Pipe(
        client: v2Client,
        space: c['group'] as String,
        identity: identity,
      );
      _v2Pipe = pipe;
      await pipe.connect();
      if (_stopped || _restartRequested) return;
      _retry = 1;
      _setState(RelayConnectionState.ready);
      if (_refreshRequested) refreshPeers();
      final active = pipe;
      unawaited(_refreshV2(active).catchError((Object _) {}));
      _timer = Timer.periodic(
        const Duration(seconds: 30),
        (_) => unawaited(_refreshV2(active).catchError((Object _) {})),
      );
      await for (final event in active.events) {
        if (_stopped) break;
        switch (event['type']) {
          case 'group.changed':
            if (c['group_entry'] is Map<String, dynamic>) {
              final current = cr.RelayGroups.unpack(
                c['group_entry'] as Map<String, dynamic>,
              );
              final rev = (event['seq'] as num?)?.toInt() ?? 0;
              if (rev > (current['revision'] as int? ?? 0)) {
                networkChanged();
              }
            }
            break;
          case 'presence':
            final peers = (event['peers'] as List? ?? const [])
                .map((e) => e.toString())
                .toList();
            unawaited(
              _reconcilePresenceV2(active, peers).catchError((Object _) {}),
            );
            break;
          case 'msg':
            if (event['offline'] == true ||
                event['topic'] != 'clipy.presence') {
              break;
            }
            final peer = event['from'] as String? ?? '';
            Map<String, dynamic> info;
            try {
              info =
                  jsonDecode(utf8.decode(active.openMessage(event)))
                      as Map<String, dynamic>;
            } catch (_) {
              break;
            }
            if (info['type'] != 'clipy.presence' ||
                info['addresses'] is! List ||
                (info['addresses'] as List).length > 8 ||
                info['port'] is! int ||
                (info['port'] as int) < 1 ||
                (info['port'] as int) > 65535) {
              break;
            }
            final lanPeer = RelayConfiguration.lanPeer(peer, info);
            if (lanPeer == null || lanPeer == id) break;
            final first = !_metadata.containsKey(peer);
            _metadata[peer] = info;
            _onlineDevices.add(peer);
            _presenceKnown = true;
            _notifyPresence();
            if (first) {
              unawaited(
                _announceV2(
                  active,
                  peer,
                  force: true,
                ).catchError((Object _) {}),
              );
            }
            if (id.compareTo(lanPeer) < 0) unawaited(_openV2(peer, info));
            break;
          case 'stream.open':
            final peer = event['from'] as String? ?? '';
            final lanId = _lanPeer(peer);
            final existingTunnel = _tunnels[peer];
            final rejectCrossed =
                existingTunnel != null &&
                (existingTunnel.v2Stream != null ||
                    existingTunnel.stream != null ||
                    (lanId != null && id.compareTo(lanId) < 0));
            if (lanId == null || _hasSession(peer) || rejectCrossed) {
              unawaited(active.rejectStream(event));
              break;
            }
            existingTunnel?.close();
            final tunnel = _RelayTunnel();
            _tunnels[peer] = tunnel;
            unawaited(() async {
              try {
                tunnel.v2Stream = await active.acceptStream(event);
                await _bridgeV2(peer, lanId, tunnel);
              } catch (e) {
                onLog?.call(
                  'Relay v2 inbound stream error peer=${lanId.substring(0, lanId.length.clamp(0, 8))}: ${e.runtimeType}: $e',
                );
              } finally {
                tunnel.close();
                if (identical(_tunnels[peer], tunnel)) _tunnels.remove(peer);
              }
            }());
            break;
        }
      }
    } catch (error) {
      denied = RegExp(r'\b401\b').hasMatch(error.toString());
    } finally {
      _timer?.cancel();
      _v2Pipe = null;
      _metadata.clear();
      _onlineDevices.clear();
      _lastAnnouncedAt.clear();
      _presenceKnown = false;
      for (final t in _tunnels.values.toList()) {
        t.close();
      }
      _tunnels.clear();
      await pipe?.close();
      v2Client?.close();
      key?.dispose();
      _running = false;
      final restart = _restartRequested;
      _restartRequested = false;
      if (!_stopped) {
        _setState(
          denied
              ? RelayConnectionState.accessDenied
              : RelayConnectionState.retrying,
        );
        if (!denied || restart) {
          _timer = Timer(
            restart ? Duration.zero : Duration(seconds: _retry),
            () => unawaited(_run()),
          );
          _retry = (_retry * 2).clamp(1, 30);
        }
      }
    }
  }

  Future<void> _openV2(String peer, Map<String, dynamic> info) async {
    final pipe = _v2Pipe;
    final lanId = _lanPeer(peer);
    if (_stopped ||
        pipe == null ||
        lanId == null ||
        hasSession(lanId) ||
        _tunnels.containsKey(peer)) {
      return;
    }
    final tunnel = _RelayTunnel();
    _tunnels[peer] = tunnel;
    try {
      for (final raw in (info['addresses'] as List).take(2)) {
        final ip = InternetAddress.tryParse(raw as String);
        if (ip == null || ip.type != InternetAddressType.IPv4) continue;
        final b = ip.rawAddress;
        if (!(b[0] == 10 ||
            (b[0] == 172 && b[1] >= 16 && b[1] <= 31) ||
            (b[0] == 192 && b[1] == 168))) {
          continue;
        }
        await tryLan(lanId, raw, info['port'] as int);
      }
      if (_stopped || tunnel.closed || hasSession(lanId)) return;
      tunnel.v2Stream = await pipe.openStream(peer, topic: 'clipy.sync');
      await _bridgeV2(peer, lanId, tunnel);
    } catch (e) {
      onLog?.call(
        'Relay v2 outbound stream error peer=${lanId.substring(0, lanId.length.clamp(0, 8))}: ${e.runtimeType}: $e',
      );
    } finally {
      tunnel.close();
      if (identical(_tunnels[peer], tunnel)) _tunnels.remove(peer);
    }
  }

  Future<void> _bridgeV2(String peer, String lanId, _RelayTunnel tunnel) async {
    final stream = tunnel.v2Stream!;
    final (local, bridge) = await _openVerifiedLoopbackPair();
    tunnel.local = local;
    tunnel.bridge = bridge;
    if (_stopped || tunnel.closed || hasSession(lanId)) return;
    onSocket(lanId, local);
    final upload = () async {
      await for (final bytes in bridge) {
        await stream.send(bytes);
      }
    }();
    final download = () async {
      await for (final bytes in stream.data) {
        bridge.add(bytes);
        await bridge.flush();
      }
    }();
    try {
      await Future.any([upload, download]);
    } finally {
      unawaited(upload.catchError((Object _) {}));
      unawaited(download.catchError((Object _) {}));
    }
  }

  void stop() {
    _stopped = true;
    _setState(RelayConnectionState.disabled);
    _timer?.cancel();
    for (final t in _tunnels.values.toList()) {
      t.close();
    }
    _tunnels.clear();
    unawaited(_client?.close());
    unawaited(_v2Pipe?.close());
  }
}

class _RelayTunnel {
  cr.RelayStream? stream;
  cr.RelayV2Stream? v2Stream;
  Socket? local, bridge;
  bool closed = false;
  void close() {
    if (closed) return;
    closed = true;
    local?.destroy();
    bridge?.destroy();
    unawaited(stream?.close());
    unawaited(v2Stream?.close());
  }
}
