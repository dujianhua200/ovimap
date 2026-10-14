import '../sync_protocol.dart';

/// Phase 2 实时 socket 双向同步 —— 服务端 Hub（纯逻辑，无 IO）
///
/// 设计见 `docs/cadcraft-link.md` §8，本任务裁决：冲突 = 滑洲云图优先并报告
/// （`updated_at` 恒 null，无法做 §8.3 的要素级 LWW 比较，故以“ovimap 优先”取代）。
///
/// - 状态：每工程（`cid`）一间房：最新快照（`ovimap_id` → 完整 Feature）+
///   操作日志（最近 [kCadcraftWsMaxLogOps] 条）+ 每要素的服务端 `seq`。
/// - `handleMessage(cid, msg)` 为纯函数：输入一条客户端消息，返回
///   `(replies, broadcasts)`——`replies` 发给发送方，`broadcasts` 发给同房
///   其他客户端。shelf WebSocket  handler 只负责把这两份写到 socket 上。
/// - 传输单位：整个 Feature（§8.1），不做顶点级 OT/CRDT。
/// - `updated_at` 在所有出站消息中恒为 `null`，绝不编造时间。
/// - 幂等：服务端按 `opId` 去重（重发不产生双份）；`delete` 不存在的 id
///   仍记一条操作并 ack（调用方无需区分“已删”与“从未存在”）。
class CadcraftRealtimeHub {
  final Map<String, _Room> _rooms = {};

  _Room _room(String cid) => _rooms.putIfAbsent(cid, () => _Room());

  /// 处理一条客户端消息，返回（发给发送方的回复，发给同房其他方的广播）。
  ({List<Map<String, dynamic>> replies, List<Map<String, dynamic>> broadcasts})
      handleMessage(String cid, Map<String, dynamic> msg) {
    final room = _room(cid);
    final type = msg['type']?.toString() ?? '';
    switch (type) {
      case 'hello':
        return _hello(room, msg);
      case 'upsert':
        return _upsert(room, msg);
      case 'delete':
        return _delete(room, msg);
      case 'ack':
        // 已应用确认：供服务端 GC 日志（本最小实现不做按 ack 的 GC，
        // 仅以 1000 条上限截断；缺口超出日志时客户端走快照）。
        return (replies: const [], broadcasts: const []);
      case 'ping':
        return (
          replies: [
            {'type': 'pong'}
          ],
          broadcasts: const [],
        );
      default:
        return (
          replies: [
            {'type': 'error', 'message': '未知消息类型：$type'}
          ],
          broadcasts: const [],
        );
    }
  }

  ({List<Map<String, dynamic>> replies, List<Map<String, dynamic>> broadcasts})
      _hello(_Room room, Map<String, dynamic> msg) {
    final lastSeen = (msg['lastSeenSeq'] as num?)?.toInt() ?? 0;
    final replies = <Map<String, dynamic>>[
      {
        'type': 'welcome',
        'serverSeq': room.serverSeq,
        'snapshotNeeded': lastSeen < room.oldestSeq,
      },
    ];
    if (lastSeen < room.oldestSeq) {
      replies.add({
        'type': 'snapshot',
        'features': room.features.values.toList(),
        'serverSeq': room.serverSeq,
      });
    } else {
      for (final op in room.ops) {
        if ((op['seq'] as int) > lastSeen) {
          replies.add(Map<String, dynamic>.from(op));
        }
      }
    }
    return (replies: replies, broadcasts: const []);
  }

  ({List<Map<String, dynamic>> replies, List<Map<String, dynamic>> broadcasts})
      _upsert(_Room room, Map<String, dynamic> msg) {
    final opId = msg['opId']?.toString() ?? '';
    if (opId.isEmpty) {
      return (
        replies: [
          {'type': 'error', 'message': 'upsert 缺 opId（去重键必填）'}
        ],
        broadcasts: const [],
      );
    }
    final seen = room.seenOpIds[opId];
    if (seen != null) {
      // 重发：不产生双份，直接回原 seq 的 ack。
      return (
        replies: [
          {'type': 'ack', 'opId': opId, 'seq': seen}
        ],
        broadcasts: const [],
      );
    }
    final payload = msg['payload'];
    final feature = payload is Map ? payload['feature'] : null;
    if (feature is! Map) {
      return (
        replies: [
          {'type': 'error', 'message': 'upsert 缺 payload.feature（完整 Feature 必填）'}
        ],
        broadcasts: const [],
      );
    }
    final props = feature['properties'];
    final ovimapId = props is Map ? props['ovimap_id']?.toString() : null;
    if (ovimapId == null || ovimapId.isEmpty) {
      return (
        replies: [
          {
            'type': 'error',
            'message': 'upsert 的 Feature 缺 properties.ovimap_id（同步主键必填）'
          }
        ],
        broadcasts: const [],
      );
    }
    final sender = msg['sender']?.toString() ?? '';
    if (sender != 'ovimap' && sender != 'cadcraft') {
      return (
        replies: [
          {'type': 'error', 'message': 'upsert 的 sender 必须为 ovimap 或 cadcraft'}
        ],
        broadcasts: const [],
      );
    }
    // 冲突：CadCraft 写操作的 baseSeq 与服务端该要素 seq 不符 → 拒绝并报告，
    // 服务端保留现有版本（滑洲云图优先）。ovimap 写操作永不因 stale 被拒绝。
    final baseSeq = (msg['baseSeq'] as num?)?.toInt();
    final currentSeq = room.featureSeq[ovimapId];
    if (sender == 'cadcraft' &&
        currentSeq != null &&
        baseSeq != null &&
        baseSeq != currentSeq) {
      return (
        replies: [
          {
            'type': 'conflict',
            'opId': opId,
            'ovimap_id': ovimapId,
            'serverSeq': currentSeq,
            'reason': '该要素已有更新（滑洲云图优先），本次 CadCraft 改动未应用，请重新拉取后再改',
          }
        ],
        broadcasts: const [],
      );
    }
    final seq = ++room.serverSeq;
    room.features[ovimapId] = Map<String, dynamic>.from(feature);
    room.featureSeq[ovimapId] = seq;
    room.seenOpIds[opId] = seq;
    final op = <String, dynamic>{
      'seq': seq,
      'type': 'op',
      'op': 'upsert',
      'opId': opId,
      'deviceId': msg['deviceId']?.toString() ?? '',
      'sender': sender,
      'updated_at': null,
      'payload': {
        'feature': Map<String, dynamic>.from(feature),
      },
    };
    room.pushOp(op);
    return (
      replies: [
        {'type': 'ack', 'opId': opId, 'seq': seq}
      ],
      broadcasts: [op],
    );
  }

  ({List<Map<String, dynamic>> replies, List<Map<String, dynamic>> broadcasts})
      _delete(_Room room, Map<String, dynamic> msg) {
    final opId = msg['opId']?.toString() ?? '';
    if (opId.isEmpty) {
      return (
        replies: [
          {'type': 'error', 'message': 'delete 缺 opId（去重键必填）'}
        ],
        broadcasts: const [],
      );
    }
    final seen = room.seenOpIds[opId];
    if (seen != null) {
      return (
        replies: [
          {'type': 'ack', 'opId': opId, 'seq': seen}
        ],
        broadcasts: const [],
      );
    }
    final payload = msg['payload'];
    final ovimapId = payload is Map ? payload['ovimap_id']?.toString() : null;
    if (ovimapId == null || ovimapId.isEmpty) {
      return (
        replies: [
          {'type': 'error', 'message': 'delete 缺 payload.ovimap_id'}
        ],
        broadcasts: const [],
      );
    }
    final sender = msg['sender']?.toString() ?? '';
    if (sender != 'ovimap' && sender != 'cadcraft') {
      return (
        replies: [
          {'type': 'error', 'message': 'delete 的 sender 必须为 ovimap 或 cadcraft'}
        ],
        broadcasts: const [],
      );
    }
    final baseSeq = (msg['baseSeq'] as num?)?.toInt();
    final currentSeq = room.featureSeq[ovimapId];
    if (sender == 'cadcraft' &&
        currentSeq != null &&
        baseSeq != null &&
        baseSeq != currentSeq) {
      return (
        replies: [
          {
            'type': 'conflict',
            'opId': opId,
            'ovimap_id': ovimapId,
            'serverSeq': currentSeq,
            'reason': '该要素已有更新（滑洲云图优先），本次 CadCraft 删除未应用，请重新拉取后再操作',
          }
        ],
        broadcasts: const [],
      );
    }
    final seq = ++room.serverSeq;
    room.features.remove(ovimapId);
    room.featureSeq.remove(ovimapId);
    room.seenOpIds[opId] = seq;
    final op = <String, dynamic>{
      'seq': seq,
      'type': 'op',
      'op': 'delete',
      'opId': opId,
      'deviceId': msg['deviceId']?.toString() ?? '',
      'sender': sender,
      'updated_at': null,
      'payload': {'ovimap_id': ovimapId},
    };
    room.pushOp(op);
    return (
      replies: [
        {'type': 'ack', 'opId': opId, 'seq': seq}
      ],
      broadcasts: [op],
    );
  }
}

class _Room {
  int serverSeq = 0;

  /// `ovimap_id` → 完整 Feature（快照）。
  final Map<String, Map<String, dynamic>> features = {};

  /// `ovimap_id` → 该要素最后一次写入的服务端 seq（冲突判定键）。
  final Map<String, int> featureSeq = {};

  /// 按 seq 升序的操作日志（最近 [kCadcraftWsMaxLogOps] 条）。
  final List<Map<String, dynamic>> ops = [];

  /// 已见 `opId` → 已分配的 seq（去重表）。
  final Map<String, int> seenOpIds = {};

  /// 日志中最老一条的 seq（0 = 日志为空）。`hello.lastSeenSeq < oldestSeq`
  /// 时客户端缺口已超出日志，只能走快照。
  int get oldestSeq =>
      ops.isEmpty ? 0 : (ops.first['seq'] as int) - 1;

  void pushOp(Map<String, dynamic> op) {
    ops.add(op);
    while (ops.length > kCadcraftWsMaxLogOps) {
      ops.removeAt(0);
    }
  }
}
