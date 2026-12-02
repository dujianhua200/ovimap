// CadCraft sync 桥接 §7.3 测试（`PUT/GET /project/:id/cadcraft`）。
//
// 覆盖：服务端——同鉴权/信封/`baseRev`（200/409/401/404/400）、
// geojson fail-fast 校验、dxf base64 不透明存储与原样回传、桥接 rev
// 独立于工程快照 rev；客户端 SyncApi——putCadcraft/fetchCadcraft
// （PutOk/PutConflict/404→null）。
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart';

import 'package:ovimap/services/app_paths.dart';
import 'package:ovimap/sync/server/pairing.dart';
import 'package:ovimap/sync/server/photo_upload.dart';
import 'package:ovimap/sync/server/server_store.dart';
import 'package:ovimap/sync/server/sync_server.dart';
import 'package:ovimap/sync/sync_api.dart';
import 'package:ovimap/sync/sync_models.dart';

class _MemTokenStore implements TokenStore {
  final Map<String, String> _map = {};
  @override
  Future<String?> readAccountToken(String accountId) async => _map[accountId];
  @override
  Future<void> writeAccountToken(String accountId, String token) async {
    _map[accountId] = token;
  }

  @override
  Future<void> deleteAccountToken(String accountId) async {
    _map.remove(accountId);
  }
}

class _Env {
  _Env({required this.tmp, required this.store, required this.tokens,
    required this.pairing, required this.photos, required this.server});
  final Directory tmp;
  final ServerStore store;
  final _MemTokenStore tokens;
  final PairingService pairing;
  final PhotoUploadManager photos;
  final SyncServer server;
}

Future<_Env> _makeEnv() async {
  final tmp = await Directory.systemTemp.createTemp('cadcraft_bridge_test_');
  AppPaths.setBaseForTest(tmp);
  final now = DateTime(2026, 10, 14, 10, 0, 0);
  final store = ServerStore(now: () => now);
  final tokens = _MemTokenStore();
  final pairing = PairingService(
    store: store,
    tokens: tokens,
    now: () => now,
    random: Random(42),
    enableCleanupTimer: false,
  );
  final photos = PhotoUploadManager(store: store, random: Random(7));
  final server = SyncServer(
    store: store,
    pairing: pairing,
    photos: photos,
    tokens: tokens,
    serverName: 'test-pc',
    version: 'test',
  );
  return _Env(
      tmp: tmp, store: store, tokens: tokens, pairing: pairing,
      photos: photos, server: server);
}

Future<({int status, Map<String, dynamic> json})> _call(
  _Env env,
  String method,
  String path, {
  Map<String, String>? headers,
  Object? body,
}) async {
  final req = Request(
    method,
    Uri.parse('http://localhost$path'),
    headers: headers,
    body: body,
  );
  final resp = await env.server.handler(req);
  final text = await resp.readAsString();
  return (status: resp.statusCode, json: Map<String, dynamic>.from(jsonDecode(text)));
}

Map<String, String> _auth(String token) =>
    {'Authorization': 'Bearer $token', 'Content-Type': 'application/json'};

const _geojson = '{"type":"FeatureCollection","features":[]}';
final _dxfBase64 = base64Encode(utf8.encode('fake dxf bytes'));

Map<String, dynamic> _putBody(int baseRev,
    {String geojson = _geojson, String? dxf}) {
  final body = <String, dynamic>{
    'baseRev': baseRev,
    'geojson': geojson,
    'deviceId': 'dev-1',
    'deviceName': '测试手机',
    'updatedAt': 1000,
  };
  if (dxf != null) body['dxf'] = dxf;
  return body;
}

void main() {
  group('服务端 PUT/GET /project/:id/cadcraft', () {
    late _Env env;
    late String token;

    setUp(() async {
      env = await _makeEnv();
      token = (await env.pairing.createAccount('pc')).token;
    });

    tearDown(() async {
      env.pairing.dispose();
      AppPaths.clearForTest();
      if (env.tmp.existsSync()) await env.tmp.delete(recursive: true);
    });

    test('无 Bearer → 401；GET 不存在 → 404', () async {
      final noAuth = await _call(env, 'GET', '/project/c1/cadcraft');
      expect(noAuth.status, 401);
      final missing = await _call(env, 'GET', '/project/c1/cadcraft',
          headers: _auth(token));
      expect(missing.status, 404);
    });

    test('PUT baseRev=0 → 200 rev=1；GET 回传 geojson，hasDxf=false', () async {
      var r = await _call(env, 'PUT', '/project/c1/cadcraft',
          headers: _auth(token), body: jsonEncode(_putBody(0)));
      expect(r.status, 200);
      expect(r.json['code'], 0);
      expect(r.json['data']['rev'], 1);

      r = await _call(env, 'GET', '/project/c1/cadcraft',
          headers: _auth(token));
      expect(r.status, 200);
      expect(r.json['data']['rev'], 1);
      expect(r.json['data']['geojson'], _geojson);
      expect(r.json['data']['hasDxf'], isFalse);
      expect(r.json['data']['dxf'], isNull);
      expect(r.json['data']['lastDeviceName'], '测试手机');
    });

    test('PUT baseRev 错开 → 409（serverRev 同形）；baseRev=1 → 200 rev=2', () async {
      await _call(env, 'PUT', '/project/c1/cadcraft',
          headers: _auth(token), body: jsonEncode(_putBody(0)));
      var r = await _call(env, 'PUT', '/project/c1/cadcraft',
          headers: _auth(token), body: jsonEncode(_putBody(0)));
      expect(r.status, 409);
      expect(r.json['code'], 409);
      expect(r.json['data']['serverRev'], 1);

      r = await _call(env, 'PUT', '/project/c1/cadcraft',
          headers: _auth(token), body: jsonEncode(_putBody(1)));
      expect(r.status, 200);
      expect(r.json['data']['rev'], 2);
    });

    test('PUT 缺 baseRev → 409（保守不覆盖，与 PUT /project/:id 同判据）', () async {
      final body = _putBody(0)..remove('baseRev');
      final r = await _call(env, 'PUT', '/project/c1/cadcraft',
          headers: _auth(token), body: jsonEncode(body));
      expect(r.status, 409);
    });

    test('PUT 带 dxf base64 → GET 原样回传，hasDxf=true', () async {
      await _call(env, 'PUT', '/project/c1/cadcraft',
          headers: _auth(token),
          body: jsonEncode(_putBody(0, dxf: _dxfBase64)));
      final r = await _call(env, 'GET', '/project/c1/cadcraft',
          headers: _auth(token));
      expect(r.json['data']['hasDxf'], isTrue);
      expect(r.json['data']['dxf'], _dxfBase64);
      expect(utf8.decode(base64Decode(r.json['data']['dxf'] as String)),
          'fake dxf bytes');
    });

    test('PUT 校验：缺 geojson / 非 JSON / 非 FeatureCollection / dxf 非 base64 → 400',
        () async {
      var body = _putBody(0)..remove('geojson');
      var r = await _call(env, 'PUT', '/project/c1/cadcraft',
          headers: _auth(token), body: jsonEncode(body));
      expect(r.status, 400);

      r = await _call(env, 'PUT', '/project/c1/cadcraft',
          headers: _auth(token),
          body: jsonEncode(_putBody(0, geojson: 'not json')));
      expect(r.status, 400);

      r = await _call(env, 'PUT', '/project/c1/cadcraft',
          headers: _auth(token),
          body: jsonEncode(
              _putBody(0, geojson: '{"type":"Feature","features":[]}')));
      expect(r.status, 400);

      r = await _call(env, 'PUT', '/project/c1/cadcraft',
          headers: _auth(token),
          body: jsonEncode(_putBody(0, dxf: '!!!不是base64!!!')));
      expect(r.status, 400);
    });

    test('桥接 rev 独立于工程快照 rev；写桥接不触动工程快照', () async {
      // 工程快照 PUT → rev=1。
      var r = await _call(env, 'PUT', '/project/c1',
          headers: _auth(token),
          body: jsonEncode({
            'baseRev': 0,
            'name': '测试工程',
            'kind': 'label',
            'folder': '',
            'editMode': '',
            'count': 0,
            'payload': '{}',
            'deviceId': 'dev-1',
            'deviceName': '测试手机',
            'updatedAt': 1000,
          }));
      expect(r.json['data']['rev'], 1);

      // 桥接 PUT（baseRev=0，桥接序列从 0 起）→ 桥接 rev=1，不影响工程 rev。
      r = await _call(env, 'PUT', '/project/c1/cadcraft',
          headers: _auth(token), body: jsonEncode(_putBody(0)));
      expect(r.json['data']['rev'], 1);

      r = await _call(env, 'GET', '/project/c1', headers: _auth(token));
      expect(r.json['data']['rev'], 1);
      expect(r.json['data']['payload'], '{}');

      // 工程快照再 PUT（baseRev=1）→ 工程 rev=2，桥接仍为 1。
      r = await _call(env, 'PUT', '/project/c1',
          headers: _auth(token),
          body: jsonEncode({
            'baseRev': 1,
            'name': '测试工程',
            'kind': 'label',
            'folder': '',
            'editMode': '',
            'count': 0,
            'payload': '{"v":2}',
            'deviceId': 'dev-1',
            'deviceName': '测试手机',
            'updatedAt': 2000,
          }));
      expect(r.json['data']['rev'], 2);
      r = await _call(env, 'GET', '/project/c1/cadcraft',
          headers: _auth(token));
      expect(r.json['data']['rev'], 1);
    });
  });

  group('客户端 SyncApi putCadcraft/fetchCadcraft', () {
    const base = 'https://sync.example.com';
    SyncApi api({String token = 'tok-test'}) => SyncApi(
          base: base,
          token: token,
          deviceId: 'dev-A',
          deviceName: '电脑-A',
        );

    tearDown(() {
      SyncApi.httpGetOverride = null;
      SyncApi.httpSendOverride = null;
    });

    test('putCadcraft：200 → PutOk；409 → PutConflict', () async {
      var sentBody = <String, dynamic>{};
      SyncApi.httpSendOverride = (method, url, {headers, body}) async {
        expect(method, 'PUT');
        expect(url.path, '/project/c1/cadcraft');
        expect(headers!['Authorization'], 'Bearer tok-test');
        sentBody = body is String
            ? Map<String, dynamic>.from(jsonDecode(body) as Map)
            : Map<String, dynamic>.from(body as Map);
        if ((sentBody['baseRev'] as int) == 0) {
          return http.Response(
              jsonEncode({'code': 0, 'data': {'rev': 1}, 'message': 'ok'}), 200,
              headers: const {'content-type': 'application/json; charset=utf-8'});
        }
        return http.Response(
            jsonEncode({
              'code': 409,
              'data': {'serverRev': 1},
              'message': '版本冲突'
            }),
            409,
            headers: const {'content-type': 'application/json; charset=utf-8'});
      };
      final ok = await api().putCadcraft('c1',
          baseRev: 0, geojson: _geojson, updatedAt: 1000);
      expect(ok, isA<PutOk>());
      expect((ok as PutOk).rev, 1);
      expect(sentBody['geojson'], _geojson);
      expect(sentBody['deviceId'], 'dev-A');
      expect(sentBody.containsKey('dxf'), isFalse);

      final conflict = await api().putCadcraft('c1',
          baseRev: 5, geojson: _geojson, dxfBase64: _dxfBase64,
          updatedAt: 2000);
      expect(conflict, isA<PutConflict>());
      expect((conflict as PutConflict).serverRev, 1);
    });

    test('fetchCadcraft：200 → 快照；404 → null', () async {
      SyncApi.httpGetOverride = (url, {headers}) async {
        expect(url.path, '/project/c1/cadcraft');
        return http.Response(
            jsonEncode({
              'code': 0,
              'data': {
                'rev': 2,
                'updatedAt': 2000,
                'lastDeviceName': '电脑-A',
                'geojson': _geojson,
                'dxf': _dxfBase64,
                'hasDxf': true,
              },
              'message': 'ok'
            }),
            200,
            headers: const {'content-type': 'application/json; charset=utf-8'});
      };
      final snap = await api().fetchCadcraft('c1');
      expect(snap, isNotNull);
      expect(snap!.cid, 'c1');
      expect(snap.rev, 2);
      expect(snap.geojson, _geojson);
      expect(snap.hasDxf, isTrue);
      expect(snap.dxfBase64, _dxfBase64);

      SyncApi.httpGetOverride = (url, {headers}) async {
        return http.Response(
            jsonEncode({'code': 404, 'data': {}, 'message': 'not found'}), 404,
            headers: const {'content-type': 'application/json; charset=utf-8'});
      };
      expect(await api().fetchCadcraft('nope'), isNull);
    });

    test('X-Device-Name 头值 ASCII 安全：中文设备名百分号编码（真实 HTTP 不抛 FormatException）',
        () {
      // 回归：默认设备名是中文（「手机」「电脑-…」），原样进 HTTP 头会触发
      // dart:io FormatException，真实请求发不出去（覆盖点测试测不到）。
      expect(SyncApi.headerSafeValue('PC-01'), 'PC-01');
      expect(SyncApi.headerSafeValue('a%b'), 'a%25b');
      final enc = SyncApi.headerSafeValue('电脑-A');
      expect(enc, '%E7%94%B5%E8%84%91-A');
      expect(enc.codeUnits.every((c) => c >= 0x20 && c <= 0x7E), isTrue);
      expect(
          SyncApi.headerSafeValue('手机')
              .codeUnits
              .every((c) => c >= 0x20 && c <= 0x7E),
          isTrue);
    });
  });
}
