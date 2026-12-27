import 'dart:convert';
import 'dart:math';

import 'package:shared_preferences/shared_preferences.dart';

/// 配对服务：管理本机 PIN、selfToken 和私有配对拓扑。
///
/// 私有群组不是一个可被 mDNS 直接信任的 groupId，而是已验证配对边的
/// 连通分量。边通过 private 会话传播，最终成员仍需使用自己的 token
/// 与本机建立直连 TCP 会话。
class PairingService {
  static const String _prefsPin = 'lan_pairing_pin';
  static const String _prefsSelfToken = 'lan_pairing_self_token';
  static const String _prefsPeerTokens = 'lan_pairing_peer_tokens';
  static const String _prefsEdges = 'lan_pairing_edges';
  static const String _prefsRevokedPeers = 'lan_pairing_revoked_peers';
  static const int _pinLength = 6;
  static const int _tokenBytes = 32;

  /// 旧版本 IP / `ip:port` 对端标识 token 映射。
  static final RegExp _ipv4Pattern = RegExp(r'^\d{1,3}(\.\d{1,3}){3}$');

  String? _pin;
  String? _selfToken;
  String _localId = '';
  Map<String, String> _peerTokens = const {};
  Map<String, Map<String, String>> _edges = const {};

  /// 本机主动取消配对（或收到对端 unpair）后的对端 id。
  ///
  /// 这些成员在本机重新通过 PIN 配对前不得从 roster 里被重新吸收，
  /// 否则其它设备转发一份旧 roster 就能让已解除的配对复活。
  final Set<String> _revokedPeers = <String>{};

  /// 落盘串行链：避免多个未 await 的 _persist 并发写入互相覆盖。
  Future<void> _writeChain = Future<void>.value();

  /// 防止 provider 与 LanSyncService.start 并发 load 生成两套凭据。
  Future<void>? _loadFuture;

  /// 当前本机 PIN（6 位数字字符串）。load 之前为空。
  String get currentPin => _pin ?? '';

  /// 本机 selfToken（64 字符 hex）。load 之前为空。
  String get selfToken => _selfToken ?? '';

  /// 当前节点已知的私有配对边，用于向其他 private peer 传播拓扑。
  List<Map<String, String>> get rosterEdges =>
      _edges.values.map((edge) => Map<String, String>.from(edge)).toList();

  /// 从持久化存储加载 PIN、selfToken、peer tokens 和拓扑边。
  Future<void> load() => _loadFuture ??= _load();

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();

    var pin = prefs.getString(_prefsPin);
    if (pin == null || pin.length != _pinLength) {
      pin = _generatePin();
      await prefs.setString(_prefsPin, pin);
    }
    _pin = pin;

    var selfToken = prefs.getString(_prefsSelfToken);
    if (selfToken == null || selfToken.isEmpty) {
      selfToken = generateToken();
      await prefs.setString(_prefsSelfToken, selfToken);
    }
    _selfToken = selfToken;

    var sanitized = false;

    final tokensJson = prefs.getString(_prefsPeerTokens);
    if (tokensJson != null && tokensJson.isNotEmpty) {
      try {
        final map = jsonDecode(tokensJson) as Map<String, dynamic>;
        final loaded = <String, String>{};
        for (final entry in map.entries) {
          final value = entry.value;
          if (entry.key.isEmpty ||
              value is! String ||
              value.isEmpty ||
              _isLegacyAddressId(entry.key)) {
            sanitized = true;
            continue;
          }
          loaded[entry.key] = value;
        }
        _peerTokens = loaded;
      } catch (_) {
        sanitized = true;
        _peerTokens = const {};
      }
    }

    final edgesJson = prefs.getString(_prefsEdges);
    if (edgesJson != null && edgesJson.isNotEmpty) {
      try {
        final list = jsonDecode(edgesJson) as List<dynamic>;
        final loaded = <String, Map<String, String>>{};
        for (final value in list) {
          if (value is! Map) {
            sanitized = true;
            continue;
          }
          final a = value['a'];
          final b = value['b'];
          final aToken = value['aToken'];
          final bToken = value['bToken'];
          if (a is! String ||
              b is! String ||
              aToken is! String ||
              bToken is! String ||
              a.isEmpty ||
              b.isEmpty ||
              aToken.isEmpty ||
              bToken.isEmpty ||
              a == b ||
              aToken == bToken ||
              _isLegacyAddressId(a) ||
              _isLegacyAddressId(b)) {
            sanitized = true;
            continue;
          }
          final edge = a.compareTo(b) < 0
              ? <String, String>{
                  'a': a,
                  'aToken': aToken,
                  'b': b,
                  'bToken': bToken,
                }
              : <String, String>{
                  'a': b,
                  'aToken': bToken,
                  'b': a,
                  'bToken': aToken,
                };
          loaded[_edgeKey(a, b)] = edge;
        }
        _edges = loaded;
      } catch (_) {
        sanitized = true;
        _edges = const {};
      }
    }

    final revokedJson = prefs.getString(_prefsRevokedPeers);
    if (revokedJson != null && revokedJson.isNotEmpty) {
      try {
        final list = jsonDecode(revokedJson) as List<dynamic>;
        _revokedPeers
          ..clear()
          ..addAll(list.whereType<String>().where((id) => id.isNotEmpty));
      } catch (_) {
        _revokedPeers.clear();
      }
    }

    if (sanitized) await _persist();
  }

  /// 设置本机设备 id，并把旧版本只保存 token 的直接配对迁移为边。
  Future<void> configureLocalId(String id) async {
    if (id.isEmpty || _localId == id) return;
    _localId = id;
    var changed = false;
    _revokedPeers.remove(_localId);
    if (_peerTokens.containsKey(_localId)) {
      _peerTokens = Map.from(_peerTokens)..remove(_localId);
      changed = true;
    }
    final filteredEdges = <String, Map<String, String>>{};
    for (final entry in _edges.entries) {
      if (_isValidStoredEdge(entry.value)) {
        filteredEdges[entry.key] = entry.value;
      } else {
        changed = true;
      }
    }
    _edges = filteredEdges;
    for (final entry in _peerTokens.entries.toList()) {
      final peerId = entry.key;
      if (_revokedPeers.contains(peerId)) {
        _peerTokens = Map.from(_peerTokens)..remove(peerId);
        changed = true;
        continue;
      }
      if (!_edges.containsKey(_edgeKey(_localId, peerId))) {
        _putEdge(_localId, _selfToken!, peerId, entry.value);
        changed = true;
      }
    }
    if (changed) {
      _pruneUnreachable();
      await _persist();
    }
  }

  /// 校验 [code] 是否匹配本机 PIN。
  bool verifyPin(String code) => _pin != null && _pin == code;

  /// 查询对端的预期 token（对端应在 hello 里携带这个 token）。
  String? expectedTokenFor(String peerId) => _peerTokens[peerId];

  /// 记录一次用户确认的直接私有配对。
  Future<void> rememberDirectPeer(String peerId, String token) async {
    if (peerId.isEmpty || token.isEmpty) return;
    // 重新配对：解除此前对该对端的撤销标记。
    _revokedPeers.remove(peerId);
    _peerTokens = {..._peerTokens, peerId: token};
    if (_localId.isNotEmpty && _selfToken != null) {
      _putEdge(_localId, _selfToken!, peerId, token);
    }
    await _persist();
  }

  /// 记录通过 private roster 发现的成员 token，不新增本机直接配对边。
  Future<void> rememberPeerToken(String peerId, String token) async {
    if (peerId.isEmpty || token.isEmpty) return;
    if (_revokedPeers.contains(peerId)) return;
    if (_peerTokens[peerId] == token) return;
    _peerTokens = {..._peerTokens, peerId: token};
    await _persist();
  }

  /// 合并来自已授权 private 会话的拓扑边。
  ///
  /// 该方法不会被 public 会话调用。返回值表示本地拓扑是否发生变化。
  Future<bool> mergeRoster(List<Map<String, String>> edges) async {
    var changed = false;
    for (final value in edges) {
      final a = value['a'];
      final b = value['b'];
      final aToken = value['aToken'];
      final bToken = value['bToken'];
      if (a == null || b == null || aToken == null || bToken == null) continue;
      if (a.isEmpty ||
          b.isEmpty ||
          a == b ||
          aToken.isEmpty ||
          bToken.isEmpty ||
          aToken == bToken) {
        continue;
      }
      if (_isLegacyAddressId(a) || _isLegacyAddressId(b)) continue;
      if (a == _localId && aToken != _selfToken) continue;
      if (b == _localId && bToken != _selfToken) continue;
      // 本机已解除配对的对端不因其它设备的 roster 重新生效。
      if (_revokedPeers.contains(a) || _revokedPeers.contains(b)) continue;
      final key = _edgeKey(a, b);
      final normalized = a.compareTo(b) < 0
          ? <String, String>{'a': a, 'aToken': aToken, 'b': b, 'bToken': bToken}
          : <String, String>{
              'a': b,
              'aToken': bToken,
              'b': a,
              'bToken': aToken,
            };
      if (!_sameEdge(_edges[key], normalized)) {
        _edges = {..._edges, key: normalized};
        changed = true;
      }
      if (a != _localId && _peerTokens[a] != aToken) {
        _peerTokens = {..._peerTokens, a: aToken};
        changed = true;
      }
      if (b != _localId && _peerTokens[b] != bToken) {
        _peerTokens = {..._peerTokens, b: bToken};
        changed = true;
      }
    }
    if (changed) {
      _pruneUnreachable();
      await _persist();
    }
    return changed;
  }

  /// 取消本机与 [peerId] 的直接配对，并清除失去路径的派生成员。
  ///
  /// 无论拓扑里是否还存在通往该对端的间接路径，都必须删除它对
  /// 应的 token 与相连的边，并写入撤销记录，防止被后续 roster 复活。
  Future<void> forgetPeer(String peerId) async {
    if (peerId.isEmpty || peerId == _localId) return;
    _revokedPeers.add(peerId);
    _peerTokens = Map.from(_peerTokens)..remove(peerId);
    _edges = {
      for (final entry in _edges.entries)
        if (entry.value['a'] != peerId && entry.value['b'] != peerId)
          entry.key: entry.value,
    };
    if (_localId.isNotEmpty) _pruneUnreachable();
    await _persist();
  }

  /// 删除任意一条已传播的边，用于处理远端 revoke。
  Future<void> removeEdge(String a, String b) async {
    if (a.isEmpty || b.isEmpty || a == b) return;
    final key = _edgeKey(a, b);
    if (!_edges.containsKey(key)) return;
    _edges = Map.from(_edges)..remove(key);
    _pruneUnreachable();
    await _persist();
  }

  /// 重置本机 PIN。
  Future<void> rotatePin() async {
    final newPin = _generatePin();
    _pin = newPin;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsPin, newPin);
  }

  /// 生成新 token（hex 编码 64 字符）。
  static String generateToken() {
    final rng = Random.secure();
    final bytes = List<int>.generate(_tokenBytes, (_) => rng.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  String _generatePin() {
    final rng = Random.secure();
    final n = rng.nextInt(1000000);
    return n.toString().padLeft(_pinLength, '0');
  }

  void _putEdge(
    String firstId,
    String firstToken,
    String secondId,
    String secondToken,
  ) {
    final edge = firstId.compareTo(secondId) < 0
        ? <String, String>{
            'a': firstId,
            'aToken': firstToken,
            'b': secondId,
            'bToken': secondToken,
          }
        : <String, String>{
            'a': secondId,
            'aToken': secondToken,
            'b': firstId,
            'bToken': firstToken,
          };
    _edges = {..._edges, _edgeKey(firstId, secondId): edge};
  }

  void _pruneUnreachable() {
    if (_localId.isEmpty) return;
    _peerTokens = {
      for (final entry in _peerTokens.entries)
        if (entry.key != _localId &&
            entry.key.isNotEmpty &&
            entry.value.isNotEmpty &&
            !_revokedPeers.contains(entry.key) &&
            !_isLegacyAddressId(entry.key))
          entry.key: entry.value,
    };
    _edges = {
      for (final entry in _edges.entries)
        if (_isValidStoredEdge(entry.value)) entry.key: entry.value,
    };
    final reachable = <String>{_localId};
    final queue = <String>[_localId];
    while (queue.isNotEmpty) {
      final current = queue.removeLast();
      for (final edge in _edges.values) {
        final a = edge['a'];
        final b = edge['b'];
        final next = a == current
            ? b
            : b == current
            ? a
            : null;
        if (next != null && reachable.add(next)) queue.add(next);
      }
    }
    _edges = {
      for (final entry in _edges.entries)
        if (reachable.contains(entry.value['a']) &&
            reachable.contains(entry.value['b']))
          entry.key: entry.value,
    };
    _peerTokens = {
      for (final entry in _peerTokens.entries)
        if (reachable.contains(entry.key) && !_revokedPeers.contains(entry.key))
          entry.key: entry.value,
    };
  }

  bool _isValidStoredEdge(Map<String, String> edge) {
    final a = edge['a'];
    final b = edge['b'];
    final aToken = edge['aToken'];
    final bToken = edge['bToken'];
    if (a == null || b == null || aToken == null || bToken == null) {
      return false;
    }
    if (a.isEmpty ||
        b.isEmpty ||
        a == b ||
        aToken.isEmpty ||
        bToken.isEmpty ||
        aToken == bToken) {
      return false;
    }
    if (_isLegacyAddressId(a) || _isLegacyAddressId(b)) return false;
    if (_revokedPeers.contains(a) || _revokedPeers.contains(b)) return false;
    if (a == _localId && aToken != _selfToken) return false;
    if (b == _localId && bToken != _selfToken) return false;
    return true;
  }

  static bool _isLegacyAddressId(String id) =>
      id.contains(':') || _ipv4Pattern.hasMatch(id);

  static bool _sameEdge(Map<String, String>? left, Map<String, String> right) {
    if (left == null) return false;
    return left['a'] == right['a'] &&
        left['aToken'] == right['aToken'] &&
        left['b'] == right['b'] &&
        left['bToken'] == right['bToken'];
  }

  static String _edgeKey(String a, String b) =>
      a.compareTo(b) < 0 ? '$a\u0000$b' : '$b\u0000$a';

  Future<void> _persist() {
    final tokensJson = jsonEncode(_peerTokens);
    final edgesJson = jsonEncode(_edges.values.toList());
    final revokedJson = jsonEncode(_revokedPeers.toList());
    _writeChain = _writeChain.then((_) async {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(_prefsPeerTokens, tokensJson);
        await prefs.setString(_prefsEdges, edgesJson);
        await prefs.setString(_prefsRevokedPeers, revokedJson);
      } catch (_) {
        // 持久化失败不应把未处理异常抛进事件循环；内存状态仍然生效。
      }
    });
    return _writeChain;
  }
}
