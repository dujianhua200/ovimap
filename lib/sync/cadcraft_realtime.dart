import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'sync_protocol.dart';

/// Phase 2 实时 socket 双向同步 —— 客户端（`docs/cadcraft-link.md` §8）。
///
/// - 端点 `GET /cadcraft/ws`（与现有 `GET /ws` 进度推送分开）；
///   鉴权复用同步通道：`Authorization: Bearer <token>` 走 WebSocket 握手头，
///   绝不进 URL。
/// - 出站信封 `{seq?, type, opId, deviceId, sender, cid, baseSeq?, updated_at,
///   payload}`，其中 `updated_at` **恒为 `null`**（绝不编造时间）。
/// - 本地 outbox：未 ack 的操作按原顺序保留，重连后重发，服务端按 `opId`
///   去重（重发不产生双份）。outbox 为内存态（进程重启后未 ack 操作不重发，
///   属已知限制，见类尾说明）。
/// - 断线重连：指数退避 1s → 2s → 4s → … 上限 60s；心跳 30s `ping`，
///   连续 3 次无 `pong` 视为断线。
/// - 入站操作由调用方应用：[onOp] 收到广播 `op`（upsert/delete，含完整
///   Feature），[onSnapshot] 收到全量快照，[onConflict] 收到本端被拒绝的
///   写操作（滑洲云图优先，CadCraft 侧改动未应用）。
typedef CadcraftChannelFactory = WebSocketChannel Function(
    Uri uri, Map<String, String> headers);

class CadcraftRealtimeClient {
  CadcraftRealtimeClient({
    required this.base,
    required this.token,
    required this.deviceId,
    required this.deviceName,
    required this.cid,
    this.sender = 'ovimap',
    this.onOp,
    this.onSnapshot,
    this.onConflict,
    this.onStatus,
    this.onError,
    this.pingInterval = kCadcraftWsHeartbeat,
    CadcraftChannelFactory? channelFactory,
    Duration Function(int attempt)? backoffStrategy,
  })  : _channelFactory = channelFactory ??
            ((uri, headers) =>
                IOWebSocketChannel.connect(uri, headers: headers)),
        _backoffStrategy = backoffStrategy ??
            ((attempt) {
              final ms = (kCadcraftWsReconnectMin.inMilliseconds *
                      pow(2, attempt))
                  .toInt();
              return Duration(
                  milliseconds:
                      min(ms, kCadcraftWsReconnectMax.inMilliseconds));
            });

  /// 同步服务端基址（`http(s)://…`，无尾部 `/`）。
  final String base;
  final String token;
  final String deviceId;
  final String deviceName;

  /// 工程 id（房间键；同工程的两端进同一房间）。
  final String cid;

  /// 发送方标识：`'ovimap'`（滑洲云图优先）或 `'cadcraft'`。
  final String sender;

  /// 收到广播操作（已按 `seq` 排序；调用方按 `ovimap_id` upsert/delete）。
  final void Function(Map<String, dynamic> op)? onOp;

  /// 收到全量快照（初次同步 / 缺口超出日志时；调用方用快照重置本地状态）。
  final void Function(List<Map<String, dynamic>> features, int serverSeq)?
      onSnapshot;

  /// 本端写操作被拒绝（冲突：滑洲云图优先，本端改动未应用）。
  final void Function(Map<String, dynamic> conflict)? onConflict;

  /// 连接状态：`connecting` / `online` / `offline`。
  final void Function(String status)? onStatus;

  /// 协议级错误（服务端 `error` 消息 / 解析失败），不抛到调用方。
  final void Function(String message)? onError;

  final Duration pingInterval;
  final CadcraftChannelFactory _channelFactory;
  final Duration Function(int attempt) _backoffStrategy;

  WebSocketChannel? _channel;
  StreamSubscription? _sub;
  Timer? _heartbeat;
  Timer? _reconnectTimer;
  int _missedPongs = 0;
  int _reconnectAttempt = 0;
  int _opCounter = 0;
  bool _disposed = false;
  bool _wantConnect = false;
  bool _connected = false;

  /// 已连接（握手完成且未断线）。
  bool get isConnected => _connected;

  /// 本端已知的服务端 seq（`hello` / `op` / `snapshot` 更新）。
  int lastSeenSeq = 0;

  /// 未 ack 的出站操作（按发送顺序；重连后原序重发）。
  List<Map<String, dynamic>> get outbox => List.unmodifiable(_outbox);
  final List<Map<String, dynamic>> _outbox = [];

  /// 连接（可重复调用；已连接时空操作）。
  Future<void> connect() async {
    if (_disposed || _wantConnect) return;
    _wantConnect = true;
    _reconnectAttempt = 0;
    await _open();
  }

  Future<void> _open() async {
    if (_disposed || !_wantConnect) return;
    onStatus?.call('connecting');
    final uri = _wsUri();
    try {
      final ch = _channelFactory(uri, {
        'Authorization': 'Bearer $token',
        'X-Device-Id': deviceId,
        'X-Device-Name': deviceName,
      });
      _channel = ch;
      _sub = ch.stream.listen(
        _onMessage,
        onDone: _onDisconnect,
        onError: (_) => _onDisconnect(),
        cancelOnError: true,
      );
      _connected = true;
      _missedPongs = 0;
      onStatus?.call('online');
      _sendRaw({
        'type': 'hello',
        'clientId': deviceId,
        'cid': cid,
        'lastSeenSeq': lastSeenSeq,
      });
      _startHeartbeat();
    } catch (e) {
      _connected = false;
      _scheduleReconnect('连接失败：$e');
    }
  }

  Uri _wsUri() {
    final b = base.endsWith('/') ? base.substring(0, base.length - 1) : base;
    final u = Uri.parse('$b$kPathCadcraftWs');
    return u.replace(
        scheme: u.scheme == 'https' ? 'wss' : 'ws');
  }

  void _onMessage(dynamic raw) {
    Map<String, dynamic>? msg;
    try {
      final decoded = jsonDecode(raw.toString());
      if (decoded is Map) msg = Map<String, dynamic>.from(decoded);
    } catch (_) {}
    if (msg == null) {
      onError?.call('收到无法解析的实时消息，已忽略');
      return;
    }
    switch (msg['type']?.toString()) {
      case 'welcome':
        lastSeenSeq = (msg['serverSeq'] as num?)?.toInt() ?? lastSeenSeq;
        _reconnectAttempt = 0;
        // 重连后把未 ack 的操作按原序重发（服务端按 opId 去重）。
        for (final m in List<Map<String, dynamic>>.from(_outbox)) {
          _sendRaw(m);
        }
        break;
      case 'op':
        final seq = (msg['seq'] as num?)?.toInt();
        if (seq != null && seq > lastSeenSeq) lastSeenSeq = seq;
        _sendRaw({'type': 'ack', 'cid': cid, 'lastSeenSeq': lastSeenSeq});
        onOp?.call(msg);
        break;
      case 'snapshot':
        final features = msg['features'];
        final seq = (msg['serverSeq'] as num?)?.toInt() ?? lastSeenSeq;
        lastSeenSeq = seq;
        if (features is List) {
          onSnapshot?.call([
            for (final f in features)
              if (f is Map) Map<String, dynamic>.from(f)
          ], seq);
        }
        break;
      case 'ack':
        final opId = msg['opId']?.toString();
        _outbox.removeWhere((m) => m['opId'] == opId);
        final seq = (msg['seq'] as num?)?.toInt();
        if (seq != null && seq > lastSeenSeq) lastSeenSeq = seq;
        break;
      case 'conflict':
        onConflict?.call(msg);
        // 被拒绝的操作已由服务端丢弃，不再重发。
        final conflictOpId = msg['opId']?.toString();
        _outbox.removeWhere((m) => m['opId'] == conflictOpId);
        break;
      case 'pong':
        _missedPongs = 0;
        break;
      case 'error':
        onError?.call((msg['message'] ?? '服务端实时错误').toString());
        break;
      default:
        break;
    }
  }

  void _onDisconnect() {
    if (!_wantConnect || _disposed) return;
    _connected = false;
    _sub?.cancel();
    _sub = null;
    _channel = null;
    _heartbeat?.cancel();
    _heartbeat = null;
    onStatus?.call('offline');
    _scheduleReconnect('连接断开');
  }

  void _scheduleReconnect(String reason) {
    if (_disposed || !_wantConnect) return;
    if (_reconnectTimer != null) return;
    final delay = _backoffStrategy(_reconnectAttempt++);
    onStatus?.call('offline');
    _reconnectTimer = Timer(delay, () {
      _reconnectTimer = null;
      if (_disposed || !_wantConnect) return;
      _open();
    });
  }

  void _startHeartbeat() {
    _heartbeat?.cancel();
    _heartbeat = Timer.periodic(pingInterval, (_) {
      if (_disposed || !_wantConnect || !_connected) return;
      _missedPongs++;
      if (_missedPongs > kCadcraftWsMaxMissedPongs) {
        _missedPongs = 0;
        try {
          _channel?.sink.close();
        } catch (_) {}
        _onDisconnect();
        return;
      }
      _sendRaw({'type': 'ping', 'cid': cid});
    });
  }

  /// 发送一个要素 upsert（完整 Feature；`baseSeq` 为该要素最后已知的
  /// 服务端 seq，ovimap 端可不传——ovimap 写操作永不因 stale 被拒绝）。
  Future<void> sendUpsert(Map<String, dynamic> feature,
      {int? baseSeq}) async {
    final msg = <String, dynamic>{
      'type': 'upsert',
      'opId': _nextOpId(),
      'deviceId': deviceId,
      'sender': sender,
      'cid': cid,
      'updated_at': null,
      'payload': {'feature': feature},
    };
    if (baseSeq != null) msg['baseSeq'] = baseSeq;
    _outbox.add(msg);
    if (_connected) _sendRaw(msg);
  }

  /// 发送一个要素删除（`baseSeq` 同 [sendUpsert]）。
  Future<void> sendDelete(String ovimapId, {int? baseSeq}) async {
    final msg = <String, dynamic>{
      'type': 'delete',
      'opId': _nextOpId(),
      'deviceId': deviceId,
      'sender': sender,
      'cid': cid,
      'updated_at': null,
      'payload': {'ovimap_id': ovimapId},
    };
    if (baseSeq != null) msg['baseSeq'] = baseSeq;
    _outbox.add(msg);
    if (_connected) _sendRaw(msg);
  }

  String _nextOpId() {
    final n = _opCounter++;
    return '$deviceId-$n-${DateTime.now().microsecondsSinceEpoch}';
  }

  void _sendRaw(Map<String, dynamic> msg) {
    try {
      _channel?.sink.add(jsonEncode(msg));
    } catch (_) {
      // 发送失败 → 走断线重连（outbox 保留，重连后重发）。
      _onDisconnect();
    }
  }

  /// 断开（取消重连；outbox 保留在内存中，下次 [connect] 时重发）。
  Future<void> disconnect() async {
    _wantConnect = false;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _heartbeat?.cancel();
    _heartbeat = null;
    await _sub?.cancel();
    _sub = null;
    try {
      await _channel?.sink.close();
    } catch (_) {}
    _channel = null;
    _connected = false;
  }

  /// 释放（同 [disconnect]，之后不可再用）。
  Future<void> dispose() async {
    _disposed = true;
    await disconnect();
  }
}
