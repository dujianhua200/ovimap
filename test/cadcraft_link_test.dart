// 滑洲云图 ↔ CadCraft 联动 MVP 测试（按 docs/cadcraft-link.md §10 对齐）。
//
// 覆盖：§3 投影正/逆算、§1.3 GCJ 向量、§2 GeoJSON Schema 与往返（T2）、
// T1 坏文件拒绝、§2.6 透传、T5 删除语义、T6 冲突（ovimap 赢）、
// §2.5.3 照片规则、§4 联动 DXF、现有 DXF 零影响、发送到 CadCraft。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ovimap/export/gbk_util.dart';
import 'package:ovimap/export/cadcraft_dxf.dart';
import 'package:ovimap/export/cadcraft_send.dart';
import 'package:ovimap/export/dxf.dart';
import 'package:ovimap/export/dxf_validate.dart';
import 'package:ovimap/export/dxf_version.dart';
import 'package:ovimap/export/geojson.dart';
import 'package:ovimap/geo/geo_convert.dart';
import 'package:ovimap/geo/mercator.dart';
import 'package:ovimap/import/geojson_import.dart';
import 'package:ovimap/models/map_label.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _FakePathProvider extends PathProviderPlatform {
  final String root;
  _FakePathProvider(this.root);
  @override
  Future<String?> getExternalStoragePath() async => root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getTemporaryPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

/// 样例工程：5 标记 + 2 轨迹 + 3 标签 + 1 照片钉。
/// 标记含业务字段（segCable/slackM、holes、照片）；轨迹 g1 含顶点业务字段；
/// g2 为闭合环（首点 closedArea）；标签其一含换行（→ MTEXT）。
List<MapLabel> buildSampleProject() {
  return [
    MapLabel(
        typeId: 'concrete',
        seq: 1,
        lat: 32.1264,
        lon: 114.0913,
        name: '杆1',
        note: '路口东侧',
        photoPaths: const ['IMG_001.jpg']),
    MapLabel(
        typeId: 'pipe',
        seq: 2,
        lat: 32.1268,
        lon: 114.0918,
        name: '杆2',
        segCable: '48芯GYTS',
        slackM: 5),
    MapLabel(
        typeId: 'manhole',
        seq: 3,
        lat: 32.1270,
        lon: 114.0922,
        name: '人孔1',
        holes: 6,
        usedHoles: 2),
    MapLabel(
        typeId: 'fiberbox', seq: 4, lat: 32.1272, lon: 114.0926, name: '分纤盒A'),
    // 无名标记：导出 name 回退为类型中文名（水泥杆）。
    MapLabel(typeId: 'concrete', seq: 5, lat: 32.1274, lon: 114.0930),
    // 轨迹 g1：3 顶点杆路链，顶点带业务字段。
    MapLabel(
        typeId: 'pipe',
        seq: 1,
        lat: 32.1264,
        lon: 114.0913,
        lineGroupId: 'g1',
        name: 'G1起点',
        distanceM: 105.5,
        segKind: 1,
        segCable: '48芯GYTS'),
    MapLabel(
        typeId: 'pipe',
        seq: 2,
        lat: 32.1266,
        lon: 114.0916,
        lineGroupId: 'g1',
        distanceM: 98.0),
    MapLabel(
        typeId: 'pipe', seq: 3, lat: 32.1269, lon: 114.0920, lineGroupId: 'g1'),
    // 轨迹 g2：4 顶点闭合环（首点 closedArea）。
    MapLabel(
        typeId: 'pipe',
        seq: 1,
        lat: 32.1280,
        lon: 114.0940,
        lineGroupId: 'g2',
        name: '环起点',
        closedArea: true),
    MapLabel(
        typeId: 'pipe', seq: 2, lat: 32.1280, lon: 114.0948, lineGroupId: 'g2'),
    MapLabel(
        typeId: 'pipe', seq: 3, lat: 32.1286, lon: 114.0948, lineGroupId: 'g2'),
    MapLabel(
        typeId: 'pipe', seq: 4, lat: 32.1286, lon: 114.0940, lineGroupId: 'g2'),
    // 3 个文字标签（其一含换行）。
    MapLabel(typeId: 'text', seq: 1, lat: 32.1265, lon: 114.0915, name: '标签A'),
    MapLabel(
        typeId: 'text', seq: 2, lat: 32.1271, lon: 114.0924, name: '标签B\n第二行'),
    MapLabel(typeId: 'text', seq: 3, lat: 32.1276, lon: 114.0932, name: '标签C'),
    // 照片钉（CadCraft 原生，ovimap 内以 typeId text + link kind 存放）。
    MapLabel(
      typeId: 'text',
      seq: 1,
      lat: 32.1278,
      lon: 114.0934,
      name: '现场照片',
      note: '箱体取证',
      photoPaths: const ['IMG_009.jpg'],
      extra: const {
        'ovimap_link': {'kind': 'photo'}
      },
    ),
  ];
}

final _projectCreated = DateTime.utc(2026, 10, 13, 8);
final _projectUpdated = DateTime.utc(2026, 10, 14, 5);
final _exportedAt = DateTime.utc(2026, 10, 14, 5);

String _exportSample(List<MapLabel> labels) => GeojsonExporter.buildString(
      name: '样例工程',
      labels: labels,
      sourceCollectionId: 'c-001',
      projectCreatedAt: _projectCreated,
      projectUpdatedAt: _projectUpdated,
      exportedAt: _exportedAt,
    );

Map<String, dynamic> _docOf(String text) =>
    jsonDecode(text) as Map<String, dynamic>;

Map<String, dynamic> _featureById(Map<String, dynamic> doc, String id) {
  final features = doc['features'] as List;
  return features.firstWhere(
      (f) => (f as Map)['properties']['ovimap_id'] == id) as Map<String, dynamic>;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('ovimap_cadcraft');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
  });

  test('§3 投影正/逆算往返（原点/信阳/远点/境外）', () {
    const cases = [
      (32.13, 114.08, 32.13, 114.08),
      (32.5, 114.5, 32.13, 114.08),
      (-10.0, -50.0, 0.0, 0.0),
    ];
    for (final c in cases) {
      final xy = SphericalMercator.forward(c.$1, c.$2,
          originLat: c.$3, originLon: c.$4);
      final ll = SphericalMercator.inverse(xy[0], xy[1],
          originLat: c.$3, originLon: c.$4);
      expect((ll[0] - c.$1).abs(), lessThan(1e-9));
      expect((ll[1] - c.$2).abs(), lessThan(1e-9));
      // 往返回平面米：< 1e-6 m（§3.3 浮点舍入级）。
      final xy2 = SphericalMercator.forward(ll[0], ll[1],
          originLat: c.$3, originLon: c.$4);
      expect((xy2[0] - xy[0]).abs(), lessThan(1e-6));
      expect((xy2[1] - xy[1]).abs(), lessThan(1e-6));
    }
    final o = SphericalMercator.forward(32.13, 114.08,
        originLat: 32.13, originLon: 114.08);
    expect(o[0].abs(), lessThan(1e-9));
    expect(o[1].abs(), lessThan(1e-9));
  });

  test('T9 GCJ-02 换算向量（§1.3）：WGS84 ↔ GCJ-02', () {
    final gcj = GeoConvert.wgs84ToGcj02(32.1301, 114.0814);
    expect((gcj[0] - 32.1281536).abs(), lessThan(1e-6));
    expect((gcj[1] - 114.0872867).abs(), lessThan(1e-6));
    final back = GeoConvert.gcj02ToWgs84(gcj[0], gcj[1]);
    expect((back[0] - 32.1301).abs(), lessThan(1e-6));
    expect((back[1] - 114.0814).abs(), lessThan(1e-6));
  });

  test('GeoJSON 导出：定稿 Schema（§2）', () {
    final labels = buildSampleProject();
    final doc = _docOf(_exportSample(labels));
    expect(doc['type'], 'FeatureCollection');

    // ovimap_georef 精确字段。
    final georef = doc['ovimap_georef'] as Map;
    expect(georef['projection'], 'OVIMAP_SPHERICAL_TM');
    expect(georef['source_crs'], 'WGS84');
    expect(georef['scale_factor'], 1.0);
    expect(georef['false_easting'], 0.0);
    expect(georef['false_northing'], 0.0);
    expect(georef['radius'], 6378137);
    expect(georef['units'], 'metre');
    // 原点 = 包围盒中心（§3.1），不是均值。
    final center = GeojsonExporter.centerOf(labels);
    expect(georef['origin_lat'], center[0]);
    expect(georef['origin_lon'], center[1]);
    expect(georef['central_meridian'], center[1]);

    // ovimap_meta / ovimap_deletes。
    final meta = doc['ovimap_meta'] as Map;
    expect(meta['schema_version'], '1.0');
    expect(meta['exporter'], 'ovimap');
    expect(meta['source_collection_id'], 'c-001');
    expect(meta['source_collection_name'], '样例工程');
    expect(meta['delete_mode'], 'none');
    expect(doc['ovimap_deletes'], isEmpty);

    // 要素：5 标记 + 2 轨迹 + 3 标签 + 1 照片钉 = 11。
    final features = doc['features'] as List;
    expect(features.length, 11);
    final kinds = [for (final f in features) f['properties']['kind']];
    expect(kinds.where((k) => k == 'marker').length, 5);
    expect(kinds.where((k) => k == 'track').length, 2);
    expect(kinds.where((k) => k == 'label').length, 3);
    expect(kinds.where((k) => k == 'photo').length, 1);

    // 无名标记 name 回退为类型中文名；无 `photo` 单数字段，只有 photos[]。
    final unnamed = features.firstWhere((f) =>
        f['properties']['ovimap_id'] ==
        labels[4].id) as Map<String, dynamic>;
    expect(unnamed['properties']['name'], '水泥杆');
    for (final f in features) {
      expect((f['properties'] as Map).containsKey('photo'), isFalse);
    }
    final photo = features.firstWhere(
        (f) => f['properties']['kind'] == 'photo') as Map<String, dynamic>;
    expect(photo['properties']['photos'], ['IMG_009.jpg']);

    // 轨迹：timestamps 恒 null；vertices 与坐标对齐；业务字段完整。
    final g1 = _featureById(doc, 'g1');
    expect(g1['properties']['timestamps'], isNull);
    expect(g1['properties']['line_group'], 'g1');
    final g1Coords = g1['geometry']['coordinates'] as List;
    final g1Verts = g1['properties']['vertices'] as List;
    expect(g1Verts.length, g1Coords.length);
    expect(g1Verts[0]['ovimap_id'], labels[5].id);
    expect(g1Verts[0]['distanceM'], 105.5);
    expect(g1Verts[0]['segKind'], 1);
    expect(g1Verts[0]['segCable'], '48芯GYTS');
    expect(g1Verts[1]['distanceM'], 98.0);

    // 闭合环：closed=true，坐标首尾重复，vertices 同样重复首顶点。
    final g2 = _featureById(doc, 'g2');
    expect(g2['properties']['closed'], isTrue);
    final g2Coords = g2['geometry']['coordinates'] as List;
    expect(g2Coords.length, 5);
    expect(g2Coords.first, g2Coords.last);
    final g2Verts = g2['properties']['vertices'] as List;
    expect(g2Verts.length, 5);
    expect(g2Verts.first['ovimap_id'], g2Verts.last['ovimap_id']);

    // created_at / updated_at 取工程级时间；缺失则 null（不编造）。
    final m1 = _featureById(doc, labels[0].id);
    expect(m1['properties']['created_at'], '2026-10-13T08:00:00.000Z');
    expect(m1['properties']['updated_at'], '2026-10-14T05:00:00.000Z');
    final noTimes = GeojsonExporter.buildDocument(
        name: 'x', labels: labels);
    final noTimesM1 =
        (noTimes['features'] as List).firstWhere((f) =>
            f['properties']['ovimap_id'] == labels[0].id) as Map;
    expect(noTimesM1['properties']['created_at'], isNull);
    expect(noTimesM1['properties']['updated_at'], isNull);

    // 坐标全精度：往返解析后 double 精确相等（禁止截断）。
    final doc2 = _docOf(_exportSample(labels));
    expect(jsonEncode(doc), jsonEncode(doc2));
  });

  test('T2 GeoJSON 往返：要素数/id/坐标/业务字段一致，重复导入 0 改动', () {
    final labels = buildSampleProject();
    final text1 = _exportSample(labels);
    final first = GeojsonLabelImporter.importGeojson(text1, existing: []);
    expect(first.report.added, labels.length);
    expect(first.report.updated, 0);

    // 再导出 → 与第一次逐要素一致。
    final text2 = _exportSample(first.labels);
    final doc1 = _docOf(text1);
    final doc2 = _docOf(text2);
    expect((doc2['features'] as List).length,
        (doc1['features'] as List).length);
    for (final f1 in doc1['features'] as List) {
      final id = (f1 as Map)['properties']['ovimap_id'];
      final f2 = _featureById(doc2, id);
      expect(jsonEncode(f2), jsonEncode(f1), reason: '要素 $id 往返不一致');
    }

    // 重复导入同一文件 → 0 改动（幂等）。
    final second =
        GeojsonLabelImporter.importGeojson(text1, existing: first.labels);
    expect(second.report.added, 0);
    expect(second.report.updated, 0);
    expect(second.report.skipped, labels.length);
    expect(second.labels.length, labels.length);

    // 业务字段往返：杆2 的 segCable/slackM、人孔的 holes 在。
    final byId = {for (final l in second.labels) l.id: l};
    expect(byId[labels[1].id]!.segCable, '48芯GYTS');
    expect(byId[labels[1].id]!.slackM, 5);
    expect(byId[labels[2].id]!.holes, 6);
    expect(byId[labels[2].id]!.usedHoles, 2);
    // 照片钉 kind 往返。
    final nail = byId[labels[15].id]!;
    expect(nail.extra?['ovimap_link']?['kind'], 'photo');
  });

  test('T1 坏文件均被拒绝（fail-closed）', () {
    final base = _docOf(_exportSample(buildSampleProject()));

    Map<String, dynamic> mutate(
        void Function(Map<String, dynamic> d) fn) {
      final d = jsonDecode(jsonEncode(base)) as Map<String, dynamic>;
      fn(d);
      return d;
    }

    // 越界经纬度（改 g1 首点经度为 200）。
    expect(
        () => GeojsonLabelImporter.parse(jsonEncode(mutate((d) {
              final g1 = (d['features'] as List).firstWhere(
                  (f) => f['properties']['ovimap_id'] == 'g1');
              (g1['geometry']['coordinates'][0] as List)[0] = 200.0;
            }))),
        throwsFormatException);
    // vertices 长度 ≠ 坐标数。
    expect(
        () => GeojsonLabelImporter.parse(jsonEncode(mutate((d) {
              final g1 = (d['features'] as List).firstWhere(
                  (f) => f['properties']['ovimap_id'] == 'g1');
              (g1['properties']['vertices'] as List).removeLast();
            }))),
        throwsFormatException);
    // timestamps 数组长度 ≠ 坐标数。
    expect(
        () => GeojsonLabelImporter.parse(jsonEncode(mutate((d) {
              final g1 = (d['features'] as List).firstWhere(
                  (f) => f['properties']['ovimap_id'] == 'g1');
              g1['properties']['timestamps'] = ['2026-01-01T00:00:00.000Z'];
            }))),
        throwsFormatException);
    // 未知大版本。
    expect(
        () => GeojsonLabelImporter.parse(jsonEncode(mutate((d) {
              d['ovimap_meta']['schema_version'] = '2.0';
            }))),
        throwsFormatException);
    // 投影名错误。
    expect(
        () => GeojsonLabelImporter.parse(jsonEncode(mutate((d) {
              d['ovimap_georef']['projection'] = 'OVIMAP_ELLIPSOIDAL_TM';
            }))),
        throwsFormatException);
    // 轨迹 id 与标记 id 重合（把一个标记的 id 改成 g1）。
    expect(
        () => GeojsonLabelImporter.parse(jsonEncode(mutate((d) {
              final marker = (d['features'] as List).firstWhere(
                  (f) => f['properties']['kind'] == 'marker');
              marker['properties']['ovimap_id'] = 'g1';
            }))),
        throwsFormatException);
    // 缺地理参照。
    expect(
        () => GeojsonLabelImporter.parse(jsonEncode(mutate((d) {
              d.remove('ovimap_georef');
            }))),
        throwsFormatException);
  });

  test('§2.6 透传：未知属性导入保存、导出原样带回', () {
    final base = _docOf(_exportSample(buildSampleProject()));
    final d = jsonDecode(jsonEncode(base)) as Map<String, dynamic>;
    final markerFeature = (d['features'] as List).firstWhere(
        (f) => f['properties']['kind'] == 'marker') as Map<String, dynamic>;
    final markerId = (markerFeature['properties'] as Map)['ovimap_id'];
    (markerFeature['properties'] as Map)['cad_color'] = 'red';
    (markerFeature['properties'] as Map)['custom_x'] = 42;
    final parsed = GeojsonLabelImporter.parse(jsonEncode(d));
    final label = parsed.labels.firstWhere((l) => l.id == markerId);
    expect(label.extra?['ovimap_link']?['passthrough'],
        {'cad_color': 'red', 'custom_x': 42});
    // 再导出：未知属性原样回来。
    final doc2 = GeojsonExporter.buildDocument(
        name: 'x', labels: parsed.labels);
    final f2 = _featureById(doc2, label.id);
    expect(f2['properties']['cad_color'], 'red');
    expect(f2['properties']['custom_x'], 42);
  });

  test('T5 删除语义：默认不删，仅 delete_mode=sync + deletes 生效', () {
    final labels = buildSampleProject();
    final base = GeojsonLabelImporter.importGeojson(
        _exportSample(labels),
        existing: []);
    final victimId = labels[0].id;

    final docNone = _docOf(_exportSample(labels));
    docNone['ovimap_deletes'] = [victimId];
    docNone['ovimap_meta']['delete_mode'] = 'none';
    final none = GeojsonLabelImporter.importGeojson(
        jsonEncode(docNone),
        existing: base.labels);
    expect(none.labels.any((l) => l.id == victimId), isTrue);
    expect(none.report.deleted, 0);
    expect(none.report.warnings.any((w) => w.contains('已被忽略')), isTrue);

    final docSync = _docOf(_exportSample(labels));
    docSync['ovimap_deletes'] = [victimId];
    docSync['ovimap_meta']['delete_mode'] = 'sync';
    final sync = GeojsonLabelImporter.importGeojson(
        jsonEncode(docSync),
        existing: base.labels);
    expect(sync.labels.any((l) => l.id == victimId), isFalse);
    expect(sync.report.deleted, 1);
  });

  test('T6 冲突（ovimap 赢）：旧文件 + 内容不同 → 保留 ovimap 版本', () {
    final labels = buildSampleProject();
    final fileText = _exportSample(labels);
    final base = GeojsonLabelImporter.importGeojson(fileText, existing: []);

    // ovimap 侧改了某要素。
    final changed = [for (final l in base.labels) l.clone()];
    changed.firstWhere((l) => l.id == labels[0].id).name = 'ovimap侧改名';
    final victimFeatureId = labels[0].id;

    // 旧文件（exported_at 05:00）≤ 上次同步戳（06:00）且内容不同 → 冲突。
    final conflicted = GeojsonLabelImporter.importGeojson(
      fileText,
      existing: changed,
      lastSyncExportedAt: '2026-10-14T06:00:00.000Z',
    );
    expect(conflicted.report.conflicts, contains(victimFeatureId));
    expect(
        conflicted.labels.firstWhere((l) => l.id == labels[0].id).name,
        'ovimap侧改名');

    // 文件更新（exported_at > 上次同步戳）→ 正常 upsert。
    final newer = GeojsonLabelImporter.importGeojson(
      fileText,
      existing: changed,
      lastSyncExportedAt: '2026-10-14T04:00:00.000Z',
    );
    expect(newer.report.conflicts, isEmpty);
    expect(newer.report.updated, greaterThan(0));
    expect(
        newer.labels.firstWhere((l) => l.id == labels[0].id).name, '杆1');
  });

  test('§2.5.3 照片：非法条目丢弃并告警；kind=photo 往返', () {
    final base = _docOf(_exportSample(buildSampleProject()));
    final d = jsonDecode(jsonEncode(base)) as Map<String, dynamic>;
    final markerFeature = (d['features'] as List).firstWhere(
        (f) => f['properties']['kind'] == 'marker') as Map<String, dynamic>;
    final markerId = (markerFeature['properties'] as Map)['ovimap_id'];
    (markerFeature['properties'] as Map)['photos'] = [
      'ok.jpg',
      'a/b.jpg',
      '../evil.jpg',
    ];
    final parsed = GeojsonLabelImporter.parse(jsonEncode(d));
    final label = parsed.labels.firstWhere((l) => l.id == markerId);
    expect(label.photoPaths, ['ok.jpg']);
    expect(parsed.warnings.any((w) => w.contains('非法照片条目')), isTrue);

    // kind=photo 导入：typeId 取 ovimap_type（缺省 'text'），kind 存入 link。
    final photoDoc = _docOf(_exportSample(buildSampleProject()));
    final nailFeature = (photoDoc['features'] as List).firstWhere(
        (f) => f['properties']['kind'] == 'photo');
    final nailId = (nailFeature as Map)['properties']['ovimap_id'];
    final parsedNail = GeojsonLabelImporter.parse(jsonEncode(photoDoc));
    final nail =
        parsedNail.labels.firstWhere((l) => l.id == nailId);
    expect(nail.typeId, 'text');
    expect(nail.extra?['ovimap_link']?['kind'], 'photo');
    // 再导出：kind=photo 恢复。
    final doc2 = GeojsonExporter.buildDocument(
        name: 'x', labels: parsedNail.labels);
    expect(_featureById(doc2, nailId)['properties']['kind'], 'photo');
  });

  test('§4 联动 DXF：结构 + GEOREF/VERTICES XRECORD + xdata + 坐标 = §3 正算', () {
    final labels = buildSampleProject();
    final built = CadcraftDxfExporter.build(name: '样例工程', labels: labels);
    final text = built.text;
    expect(built.warnings, isEmpty);
    expect(text, contains('\$INSUNITS\n70\n6'));
    expect(text, contains('AC1015'));
    expect(text, contains('APPID'));
    expect(text, contains('OVIMAP_GEOREF'));
    expect(text, contains('GEOREF'));
    expect(text, contains('VERTICES_g1'));
    expect(text, contains('VERTICES_g2'));
    expect(text, contains('1001\nOVIMAP'));

    // GEOREF XRECORD 组码顺序固定（§4.3）。
    final center = GeojsonExporter.centerOf(labels);
    final expectedGeoref = '1000\nOVIMAP_SPHERICAL_TM\n'
        '1040\n${center[0]}\n'
        '1040\n${center[1]}\n'
        '1040\n${center[1]}\n'
        '1040\n1.0\n'
        '1040\n6378137.0\n'
        '1000\nmetre\n'
        '1000\nWGS84\n'
        '1000\n1.0\n';
    expect(text, contains(expectedGeoref));

    // VERTICES_g1：1070 顶点数 + 3 个顶点 id；g2 闭合：5 个（含重复首点）。
    expect(text, contains('1070\n3\n'));
    expect(text, contains('1070\n5\n'));
    for (final v in [labels[5].id, labels[6].id, labels[7].id]) {
      expect(text, contains('1000\n$v\n'));
    }

    // 实体：2 条 LWPOLYLINE + POINT/TEXT + 含换行标签的 MTEXT。
    expect('LWPOLYLINE'.allMatches(text).length, 2);
    expect(text, contains('0\nPOINT\n'));
    expect(text, contains('0\nTEXT\n'));
    expect(text, contains('0\nMTEXT\n'));
    expect(text, contains(r'\P'));
    // 闭合轨迹 LWPOLYLINE 70=1。
    expect(text, contains('70\n1\n'));

    // 第一个 POINT 的 XY = §3 正算（DXF 写 6 位小数，容差 1e-6 m）。
    // 注：用行扫描而非正则——DXF 文本大，正则 `(?:.*?\n)*?` 会灾难性回溯挂起。
    final dxfLines = text.split('\n');
    var px = double.nan, py = double.nan;
    for (var i = 0; i + 3 < dxfLines.length; i++) {
      if (dxfLines[i] == '0' && dxfLines[i + 1] == 'POINT') {
        for (var j = i + 2; j + 1 < dxfLines.length; j += 2) {
          if (dxfLines[j] == '10') px = double.parse(dxfLines[j + 1]);
          if (dxfLines[j] == '20') py = double.parse(dxfLines[j + 1]);
          if (dxfLines[j] == '0') break;
        }
        break;
      }
    }
    expect(px.isNaN, isFalse);
    expect(py.isNaN, isFalse);
    final expected = SphericalMercator.forward(
        labels[0].lat, labels[0].lon,
        originLat: center[0], originLon: center[1]);
    expect((px - expected[0]).abs(), lessThan(1e-6));
    expect((py - expected[1]).abs(), lessThan(1e-6));

    // 结构校验通过。
    final problems =
        DxfStructureValidator.validate(text, version: DxfVersion.r2000);
    expect(problems, isEmpty);
  });

  test('现有 DXF 零影响：默认导出不含任何 OVIMAP 痕迹', () async {
    final labels = buildSampleProject();
    final r = await DxfExporter.export(name: '样例', labels: labels);
    final text = latin1.decode(r.file.readAsBytesSync());
    expect(text.contains('OVIMAP'), isFalse);
    final problems =
        DxfStructureValidator.validate(text, version: DxfVersion.r12);
    expect(problems, isEmpty);
  });

  test('发送到 CadCraft：同时生成 .ovimap.geojson + .ovimap.dxf', () async {
    final labels = buildSampleProject();
    final r = await CadcraftSend.generate(
      name: '样例',
      labels: labels,
      sourceCollectionId: 'c-001',
      projectCreatedAt: _projectCreated,
      projectUpdatedAt: _projectUpdated,
      exportedAt: _exportedAt,
    );
    expect(r.geojsonFile.path.endsWith('.ovimap.geojson'), isTrue);
    expect(r.dxfFile.path.endsWith('.ovimap.dxf'), isTrue);
    expect(r.geojsonFile.existsSync(), isTrue);
    expect(r.dxfFile.existsSync(), isTrue);
    final doc = _docOf(r.geojsonFile.readAsStringSync());
    expect((doc['features'] as List).length, 11);
    final dxfLatin = latin1.decode(r.dxfFile.readAsBytesSync());
    expect(dxfLatin, contains('OVIMAP_GEOREF'));
    // DXF 为 GBK 编码：中文名可解码。
    final gbkText = gbkDecodeBytes(r.dxfFile.readAsBytesSync());
    expect(gbkText, contains('分纤盒A'));
  });
}
