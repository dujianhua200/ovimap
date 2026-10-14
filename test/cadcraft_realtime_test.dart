// Phase 2 实时 socket 双向同步（`docs/cadcraft-link.md` §8）：
// - Hub（纯逻辑）：hello/welcome/快照、upsert/delete、opId 去重、
//   CadCraft stale 写 → conflict（滑洲云图优先）、updated_at 恒 null；
// - Client（假 Channel）：hello 带鉴权头（token 不进 URL）、outbox 重连重发、
//   心跳/断线重连退避、conflict 回调。
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'package:ovimap/sync/cadcraft_realtime.dart';
import 'package:ovimap/sync/server/cadcraft_realtime_hub.dart';

Map<String, dynamic> _feature(String id, {String name = '杆1'}) => {
      'type': 'Feature',
      'geometry': {
        'type': 'Point',
        'coordinates': [114.0814, 32.1301],
      },
      'properties': {
        'ovimap_id': id,
        'name': name,
        'kind': 'marker',
        'type': 'concrete',
      },
    };

void main() {
  group('Hub', () {
    test('hello 空房 → welcome（snapshotNeeded=false，无快照）', () {
      final hub = CadcraftRealtimeHub();
      final r = hub.handleMessage('c1', {
        'type': 'hello',
        'clientId': 'dev-A',
        'lastSeenSeq': 0,
      });
      expect(r.replies.first['type'], 'welcome');
      expect(r.replies.first['serverSeq'], 0);
      expect(r.replies.first['snapshotNeeded'], isFalse);
      expect(r.broadcasts, isEmpty);
    });

    test('ovimap upsert → ack + 广播，op 的 updated_at 恒 null', () {
      final hub = CadcraftRealtimeHub();
      final r = hub.handleMessage('c1', {
        'type': 'upsert',
        'opId': 'op-1',
        'deviceId': 'dev-A',
        'sender': 'ovimap',
        'cid': 'c1',
        'updated_at': null,
        'payload': {'feature': _feature('m1')},
      });
      expect(r.replies, [
        {'type': 'ack', 'opId': 'op-1', 'seq': 1}
      ]);
      expect(r.broadcasts.length, 1);
      final op = r.broadcasts.first;
      expect(op['op'], 'upsert');
      expect(op['seq'], 1);
      expect(op.containsKey('updated_at'), isTrue);
      expect(op['updated_at'], isNull);
    });

    test('opId 重发 → 去重（同一 seq 的 ack，无广播）', () {
      final hub = CadcraftRealtimeHub();
      final msg = {
        'type': 'upsert',
        'opId': 'op-1',
        'deviceId': 'dev-A',
        'sender': 'ovimap',
        'cid': 'c1',
        'updated_at': null,
        'payload': {'feature': _feature('m1')},
      };
      hub.handleMessage('c1', msg);
      final r2 = hub.handleMessage('c1', msg);
      expect(r2.replies, [
        {'type': 'ack', 'opId': 'op-1', 'seq': 1}
      ]);
      expect(r2.broadcasts, isEmpty);
    });

    test('CadCraft stale 写 → conflict，服务端版本保留（滑洲云图优先）', () {
      final hub = CadcraftRealtimeHub();
      hub.handleMessage('c1', {
        'type': 'upsert',
        'opId': 'op-1',
        'deviceId': 'dev-A',
        'sender': 'ovimap',
        'cid': 'c1',
        'payload': {'feature': _feature('m1', name: 'ovimap 版')},
      });
      // CadCraft 侧以为要素 seq=0（stale），其实服务端已是 seq=1。
      final r = hub.handleMessage('c1', {
        'type': 'upsert',
        'opId': 'op-2',
        'deviceId': 'dev-B',
        'sender': 'cadcraft',
        'cid': 'c1',
        'baseSeq': 0,
        'payload': {'feature': _feature('m1', name: 'cadcraft 版')},
      });
      expect(r.replies.first['type'], 'conflict');
      expect(r.replies.first['ovimap_id'], 'm1');
      expect(r.broadcasts, isEmpty);
      // 快照仍是 ovimap 版。
      final hello = hub.handleMessage('c1', {
        'type': 'hello',
        'clientId': 'dev-C',
        'lastSeenSeq': 0,
      });
      final ops = hello.replies.where((m) => m['type'] == 'op').toList();
      expect(ops.length, 1);
      final kept = (ops.first['payload'] as Map)['feature'] as Map;
      expect((kept['properties'] as Map)['name'], 'ovimap 版');
    });

    test('CadCraft 新鲜写（baseSeq 一致）→ 正常应用', () {
      final hub = CadcraftRealtimeHub();
      hub.handleMessage('c1', {
        'type': 'upsert',
        'opId': 'op-1',
        'deviceId': 'dev-A',
        'sender': 'ovimap',
        'cid': 'c1',
        'payload': {'feature': _feature('m1')},
      });
      final r = hub.handleMessage('c1', {
        'type': 'upsert',
        'opId': 'op-2',
        'deviceId': 'dev-B',
        'sender': 'cadcraft',
        'cid': 'c1',
        'baseSeq': 1,
        'payload': {'feature': _feature('m1', name: 'cadcraft 新版')},
      });
      expect(r.replies.first['type'], 'ack');
      expect(r.broadcasts.length, 1);
    });

    test('delete：ovimap 删除 → 广播；删不存在的 id → 仍 ack', () {
      final hub = CadcraftRealtimeHub();
      hub.handleMessage('c1', {
        'type': 'upsert',
        'opId': 'op-1',
        'deviceId': 'dev-A',
        'sender': 'ovimap',
        'cid': 'c1',
        'payload': {'feature': _feature('m1')},
      });
      final del = hub.handleMessage('c1', {
        'type': 'delete',
        'opId': 'op-2',
        'deviceId': 'dev-A',
        'sender': 'ovimap',
        'cid': 'c1',
        'payload': {'ovimap_id': 'm1'},
      });
      expect(del.broadcasts.first['op'], 'delete');
      final delMissing = hub.handleMessage('c1', {
        'type': 'delete',
        'opId': 'op-3',
        'deviceId': 'dev-A',
        'sender': 'ovimap',
        'cid': 'c1',
        'payload': {'ovimap_id': '不存在'},
      });
      expect(delMissing.replies.first['type'], 'ack');
    });

    test('缺 ovimap_id 的 upsert → error，不落库', () {
      final hub = CadcraftRealtimeHub();
      final r = hub.handleMessage('c1', {
        'type': 'upsert',
        'opId': 'op-1',
        'deviceId': 'dev-A',
        'sender': 'ovimap',
        'cid': 'c1',
        'payload': {
          'feature': {
            'type': 'Feature',
            'properties': {'name': '无 id'},
          },
        },
      });
      expect(r.replies.first['type'], 'error');
      expect(r.broadcasts, isEmpty);
    });

    test('日志超 1000 条后 hello 缺口过大 → 快照', () {
      final hub = CadcraftRealtimeHub();
      for (var i = 0; i < 1005; i++) {
        hub.handleMessage('c1', {
          'type': 'upsert',
          'opId': 'op-$i',
          'deviceId': 'dev-A',
          'sender': 'ovimap',
          'cid': 'c1',
          'payload': {'feature': _feature('m$i')},
        });
      }
      final r = hub.handleMessage('c1', {
        'type': 'hello',
        'clientId': 'dev-B',
        'lastSeenSeq': 0,
      });
      final welcome =
          r.replies.firstWhere((m) => m['type'] == 'welcome');
      expect(welcome['snapshotNeeded'], isTrue);
      final snap =
          r.replies.firstWhere((m) => m['type'] == 'snapshot');
      expect((snap['features'] as List).length, 1005);
    });
  });

  group('Client（假 Channel）', () {
    late List<_FakeChannel> channels;
    late Map<String, String>? seenHeaders;
    late Uri seenUri;

    setUp(() {
      channels = [];
      seenHeaders = null;
    });

    CadcraftRealtimeClient makeClient({
      void Function(Map<String, dynamic> op)? onOp,
      void Function(Map<String, dynamic> conflict)? onConflict,
      Duration pingInterval = const Duration(seconds: 30),
      Duration Function(int attempt)? backoff,
    }) {
      return CadcraftRealtimeClient(
        base: 'https://sync.example.com',
        token: 'tok-secret',
        deviceId: 'dev-A',
        deviceName: '测试手机',
        cid: 'c1',
        sender: 'ovimap',
        onOp: onOp,
        onConflict: onConflict,
        pingInterval: pingInterval,
        backoffStrategy: backoff ?? (_) => const Duration(milliseconds: 5),
        channelFactory: (uri, headers) {
          seenUri = uri;
          seenHeaders = headers;
          final ch = _FakeChannel();
          channels.add(ch);
          return ch;
        },
      );
    }

    test('connect 发 hello；鉴权头带 Bearer，token 不进 URL', () async {
      final client = makeClient();
      await client.connect();
      expect(channels.length, 1);
      final hello =
          jsonDecode(channels.first.sent.first) as Map<String, dynamic>;
      expect(hello['type'], 'hello');
      expect(hello['cid'], 'c1');
      expect(seenHeaders!['Authorization'], 'Bearer tok-secret');
      expect(seenUri.toString(), isNot(contains('tok-secret')));
      expect(seenUri.scheme, 'wss');
      await client.dispose();
    });

    test('离线时 sendUpsert 进 outbox；welcome 后原序重发', () async {
      final client = makeClient();
      await client.sendUpsert(_feature('m1'));
      expect(client.outbox.length, 1);
      await client.connect();
      // welcome 前：只发了 hello，未重发 outbox。
      expect(channels.first.sent.length, 1);
      channels.first.push(jsonEncode({'type': 'welcome', 'serverSeq': 0}));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final sent =
          channels.first.sent.map((s) => jsonDecode(s) as Map).toList();
      expect(sent.length, 2);
      final up = sent[1];
      expect(up['type'], 'upsert');
      expect(up.containsKey('updated_at'), isTrue);
      expect(up['updated_at'], isNull);
      await client.dispose();
    });

    test('入站 op → onOp + 回 ack + lastSeenSeq 更新', () async {
      Map<String, dynamic>? got;
      final client = makeClient(onOp: (op) => got = op);
      await client.connect();
      channels.first.push(jsonEncode({
        'seq': 7,
        'type': 'op',
        'op': 'upsert',
        'opId': 'op-x',
        'deviceId': 'dev-B',
        'sender': 'cadcraft',
        'updated_at': null,
        'payload': {'feature': _feature('m1')},
      }));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(got?['op'], 'upsert');
      expect(client.lastSeenSeq, 7);
      final sent =
          channels.first.sent.map((s) => jsonDecode(s) as Map).toList();
      expect(sent.any((m) => m['type'] == 'ack'), isTrue);
      await client.dispose();
    });

    test('conflict → onConflict，且该 opId 移出 outbox（不再重发）', () async {
      Map<String, dynamic>? got;
      final client = makeClient(onConflict: (c) => got = c);
      await client.sendUpsert(_feature('m1'));
      await client.connect();
      channels.first.push(jsonEncode({'type': 'welcome', 'serverSeq': 0}));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final opId = client.outbox.first['opId'] as String;
      channels.first.push(jsonEncode({
        'type': 'conflict',
        'opId': opId,
        'ovimap_id': 'm1',
        'reason': '滑洲云图优先',
      }));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(got?['ovimap_id'], 'm1');
      expect(client.outbox, isEmpty);
      await client.dispose();
    });

    test('断线 → 指数退避重连并重发 hello（lastSeenSeq 保留）', () async {
      final client = makeClient();
      await client.connect();
      channels.first.push(jsonEncode({
        'seq': 3,
        'type': 'op',
        'op': 'upsert',
        'opId': 'op-x',
        'deviceId': 'dev-B',
        'sender': 'cadcraft',
        'updated_at': null,
        'payload': {'feature': _feature('m1')},
      }));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(client.lastSeenSeq, 3);
      await channels.first.closeByServer();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(channels.length, 2);
      final hello2 =
          jsonDecode(channels[1].sent.first) as Map<String, dynamic>;
      expect(hello2['type'], 'hello');
      expect(hello2['lastSeenSeq'], 3);
      await client.dispose();
    });
  });
}

/// 假 WebSocketChannel：服务端侧 `push` 消息；客户端侧 `sent` 记录出站。
class _FakeChannel extends StreamChannelMixin<dynamic>
    implements WebSocketChannel {
  final StreamController<String> _in = StreamController<String>.broadcast();
  final List<String> sent = [];
  late final _FakeSink _sink = _FakeSink(this);

  @override
  Stream get stream => _in.stream;

  @override
  WebSocketSink get sink => _sink;

  @override
  String? get protocol => null;

  @override
  int? get closeCode => null;

  @override
  String? get closeReason => null;

  @override
  Future<void> get ready => Future.value();

  void push(String s) => _in.add(s);

  Future<void> closeByServer() async {
    await _in.close();
  }
}

class _FakeSink implements WebSocketSink {
  _FakeSink(this.channel);
  final _FakeChannel channel;
  final Completer<void> _done = Completer<void>();

  @override
  void add(data) {
    channel.sent.add(data.toString());
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future<void> addStream(Stream stream) async {
    await for (final e in stream) {
      add(e);
    }
  }

  @override
  Future<void> close([int? closeCode, String? closeReason]) async {
    if (!_done.isCompleted) _done.complete();
  }

  @override
  Future<void> get done => _done.future;
}
