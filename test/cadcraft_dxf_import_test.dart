// CadCraft 联动 DXF → ovimap 导入测试（按 docs/cadcraft-link.md §4/§5.3/§6）。
//
// 覆盖：DXF 往返（要素数/id/几何 ≤1mm）+ 重复导入 0 改动；闭合环去重 +
// 顶点 ID 保留；TEXT 改名 → 更新；无 GEOREF 拒绝；无 VERTICES 警告 + 新 ID；
// 无 xdata 实体忽略；POLYLINE 旧式结构；$INSUNITS ≠ 6 拒绝；超限坐标跳过不崩；
// DXF 不覆盖业务字段/note；GBK 字节解析。
import 'package:flutter_test/flutter_test.dart';
import 'package:ovimap/export/gbk_util.dart';
import 'package:ovimap/export/cadcraft_dxf.dart';
import 'package:ovimap/import/cadcraft_dxf_import.dart';
import 'package:ovimap/models/map_label.dart';

List<MapLabel> _sample() {
  return [
    MapLabel(
        typeId: 'concrete',
        seq: 1,
        lat: 32.1264,
        lon: 114.0913,
        name: '杆1',
        note: '路口东侧',
        segCable: '48芯GYTS',
        slackM: 5,
        photoPaths: const ['IMG_001.jpg']),
    MapLabel(
        typeId: 'manhole',
        seq: 2,
        lat: 32.1270,
        lon: 114.0922,
        name: '人孔1',
        holes: 6,
        usedHoles: 2),
    MapLabel(typeId: 'concrete', seq: 3, lat: 32.1274, lon: 114.0930),
    // 轨迹 g1：3 顶点。
    MapLabel(
        typeId: 'pipe', seq: 1, lat: 32.1264, lon: 114.0913, lineGroupId: 'g1',
        name: 'G1起点', distanceM: 105.5),
    MapLabel(
        typeId: 'pipe', seq: 2, lat: 32.1266, lon: 114.0916, lineGroupId: 'g1'),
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
    // 2 个文字标签（其一含换行 → MTEXT）。
    MapLabel(typeId: 'text', seq: 1, lat: 32.1265, lon: 114.0915, name: '标签A'),
    MapLabel(
        typeId: 'text', seq: 2, lat: 32.1271, lon: 114.0924, name: '标签B\n第二行'),
    // 照片钉（CadCraft 原生）。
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

/// 在 ENTITIES 段 ENDSEC 之前插入一段实体文本。
String _insertIntoEntities(String dxf, String entityText) {
  final ent = dxf.indexOf('0\nSECTION\n2\nENTITIES\n');
  assert(ent >= 0);
  final end = dxf.indexOf('0\nENDSEC', ent);
  assert(end >= 0);
  return dxf.substring(0, end) + entityText + dxf.substring(end);
}

/// 去掉整个 OBJECTS 段（→ 无 GEOREF）。
String _stripObjectsSection(String dxf) {
  final start = dxf.indexOf('0\nSECTION\n2\nOBJECTS\n');
  assert(start >= 0);
  final eof = dxf.indexOf('0\nEOF', start);
  assert(eof >= 0);
  return dxf.substring(0, start) + dxf.substring(eof);
}

/// 去掉 VERTICES_* XRECORD + 字典里的 VERTICES_* 条目（→ 无 VERTICES，GEOREF 保留）。
String _stripVertices(String dxf) {
  final lines = dxf.split('\n');
  // 按组码对切块：每个块以 code 0 行开头。
  final out = <String>[];
  var i = 0;
  while (i + 1 < lines.length) {
    final code = lines[i].trim();
    final value = lines[i + 1];
    if (code == '0') {
      // 读完整对象块（到下一个 code 0 为止）。
      var j = i + 2;
      final block = <String>[lines[i], lines[i + 1]];
      // 仅含 1070（顶点计数）的 XRECORD 才是 VERTICES_*；GEOREF 无 1070。
      var isVerticesXrec = false;
      while (j + 1 < lines.length && lines[j].trim() != '0') {
        block.add(lines[j]);
        block.add(lines[j + 1]);
        if (lines[j].trim() == '1070') isVerticesXrec = true;
        j += 2;
      }
      // 字典块：过滤 VERTICES_* 条目（3 VERTICES_… + 350 handle 两对）。
      if (value == 'DICTIONARY') {
        final filtered = <String>[];
        for (var k = 0; k < block.length; k += 2) {
          if (k + 3 < block.length &&
              block[k].trim() == '3' &&
              block[k + 1].startsWith('VERTICES_')) {
            k += 2; // 再跳过随后的 350/handle 对（循环步进共 4 行）。
            continue;
          }
          filtered.add(block[k]);
          filtered.add(block[k + 1]);
        }
        out.addAll(filtered);
      } else if (!isVerticesXrec) {
        out.addAll(block);
      }
      i = j;
    } else {
      out.add(lines[i]);
      out.add(lines[i + 1]);
      i += 2;
    }
  }
  return out.join('\n');
}

void main() {
  test('DXF 往返：要素数/id/几何一致，重复导入 0 改动', () {
    final labels = _sample();
    final built = CadcraftDxfExporter.build(name: '样例工程', labels: labels);
    expect(built.warnings, isEmpty);

    final first = CadcraftDxfImporter.importDxf(built.text, existing: []);
    expect(first.report.added, labels.length);
    expect(first.report.updated, 0);
    expect(first.report.warnings, isEmpty);
    expect(first.labels.length, labels.length);

    // id 集合一致。
    expect(
        first.labels.map((l) => l.id).toSet(),
        labels.map((l) => l.id).toSet());
    // 几何：DXF 6 位小数平面米 → 纬度/经度误差 < 1e-9°。
    final byId = {for (final l in first.labels) l.id: l};
    for (final l in labels) {
      final got = byId[l.id]!;
      expect((got.lat - l.lat).abs(), lessThan(1e-9), reason: 'lat ${l.id}');
      expect((got.lon - l.lon).abs(), lessThan(1e-9), reason: 'lon ${l.id}');
    }

    // 闭合环：去重后 4 顶点，首点 closedArea，顶点 id 保留。
    final g2 = first.labels.where((l) => l.lineGroupId == 'g2').toList();
    expect(g2.length, 4);
    expect(g2.first.closedArea, isTrue);
    expect(g2.skip(1).every((l) => !l.closedArea), isTrue);
    final g2Orig = labels.where((l) => l.lineGroupId == 'g2').toList();
    expect(g2.map((l) => l.id).toList(),
        g2Orig.map((l) => l.id).toList());
    // g1 顶点 id 保留。
    final g1 = first.labels.where((l) => l.lineGroupId == 'g1').toList();
    expect(g1.map((l) => l.id).toList(),
        labels.where((l) => l.lineGroupId == 'g1').map((l) => l.id).toList());

    // 照片：标记照片 + 照片钉 kind 往返。
    expect(byId[labels[0].id]!.photoPaths, ['IMG_001.jpg']);
    final nail = byId[labels[12].id]!;
    expect(nail.photoPaths, ['IMG_009.jpg']);
    expect(nail.extra?['ovimap_link']?['kind'], 'photo');

    // 换行标签：MTEXT \P 还原换行。
    expect(byId[labels[11].id]!.name, '标签B\n第二行');
    // 无名标记：TEXT 内容（类型符号“电”，DXF 导出用 symbol 回退）优先于
    // 空 xdata name（§5.3；与 GeoJSON 的类型名“水泥杆”回退不同）。
    expect(byId[labels[2].id]!.name, '电');
    // DXF 不携带 note：新导入的 note 为空（§4.6，DXF 是兼容路径）。
    expect(byId[labels[0].id]!.note, '');

    // 重复导入同一 DXF → 0 改动（幂等）。
    final second =
        CadcraftDxfImporter.importDxf(built.text, existing: first.labels);
    expect(second.report.added, 0);
    expect(second.report.updated, 0);
    expect(second.report.skipped, labels.length);
    expect(second.labels.length, labels.length);
  });

  test('GBK 字节解析：与字符串解析一致', () {
    final labels = _sample();
    final built = CadcraftDxfExporter.build(name: '样例工程', labels: labels);
    final bytes = gbkEncodeBytes(built.text);
    final parsed = CadcraftDxfImporter.parseBytes(bytes);
    expect(parsed.labels.length, labels.length);
    expect(parsed.warnings, isEmpty);
  });

  test('TEXT 改名 → 更新；DXF 不覆盖业务字段/note', () {
    final labels = _sample();
    final built = CadcraftDxfExporter.build(name: '样例工程', labels: labels);
    final first = CadcraftDxfImporter.importDxf(built.text, existing: []);

    // 现有侧手动填业务字段与备注（DXF 未携带，导入不得覆盖）。
    final existing = [for (final l in first.labels) l.clone()];
    final m1 = existing.firstWhere((l) => l.id == labels[0].id);
    m1.segCable = '手动填的型号';
    m1.note = '手动备注';
    final untouched = CadcraftDxfImporter.importDxf(built.text, existing: existing);
    expect(untouched.report.updated, 0);
    expect(untouched.report.skipped, labels.length);
    final kept = untouched.labels.firstWhere((l) => l.id == labels[0].id);
    expect(kept.segCable, '手动填的型号');
    expect(kept.note, '手动备注');

    // CAD 里改 TEXT 内容 → 导入更新 name，业务字段仍保留。
    final renamed =
        built.text.replaceFirst('1\n杆1\n', '1\n杆1改名\n');
    expect(renamed, isNot(equals(built.text)));
    final out = CadcraftDxfImporter.importDxf(renamed, existing: existing);
    expect(out.report.updated, 1);
    final got = out.labels.firstWhere((l) => l.id == labels[0].id);
    expect(got.name, '杆1改名');
    expect(got.segCable, '手动填的型号');
    expect(got.note, '手动备注');
  });

  test('无 GEOREF → 拒绝导入（不静默按错误投影导入）', () {
    final built = CadcraftDxfExporter.build(name: '样例工程', labels: _sample());
    final noGeoref = _stripObjectsSection(built.text);
    expect(noGeoref, isNot(contains('GEOREF')));
    expect(() => CadcraftDxfImporter.parse(noGeoref),
        throwsFormatException);
    expect(() => CadcraftDxfImporter.importDxf(noGeoref, existing: []),
        throwsFormatException);
  });

  test('无 VERTICES → 警告 + 顶点新 ID（T4 降级）；标记 id 保留', () {
    final labels = _sample();
    final built = CadcraftDxfExporter.build(name: '样例工程', labels: labels);
    final stripped = _stripVertices(built.text);
    expect(stripped, isNot(contains('VERTICES_')));

    final out = CadcraftDxfImporter.importDxf(stripped, existing: []);
    expect(out.report.warnings.any((w) => w.contains('VERTICES')), isTrue);
    expect(out.labels.length, labels.length);
    // 标记 id 保留（xdata 存活）。
    final byId = {for (final l in out.labels) l.id: l};
    expect(byId.containsKey(labels[0].id), isTrue);
    expect(byId.containsKey(labels[1].id), isTrue);
    // 轨迹顶点获新 ID（与原 id 全不同），但轨迹结构（分组/闭合）仍在。
    final g1 = out.labels.where((l) => l.lineGroupId == 'g1').toList();
    expect(g1.length, 3);
    final g1OrigIds =
        labels.where((l) => l.lineGroupId == 'g1').map((l) => l.id).toSet();
    expect(g1.map((l) => l.id).toSet().intersection(g1OrigIds), isEmpty);
    final g2 = out.labels.where((l) => l.lineGroupId == 'g2').toList();
    expect(g2.length, 4);
    expect(g2.first.closedArea, isTrue);
    // 降级文件重复导入：VERTICES 缺失时每次解析都生成新 ID，故顶点再次被
    // 当作新增（added=7，§4.6 降级的固有代价，不幂等）；标记仍跳过。
    // 要恢复稳定 ID，需用 GeoJSON 往返（规范路径携带完整 vertices[]）。
    final again = CadcraftDxfImporter.importDxf(stripped, existing: out.labels);
    expect(again.report.added, 7);
    expect(again.report.updated, 0);
    expect(again.labels.length, out.labels.length + 7);
  });

  test('无 xdata 实体忽略；非法文件/单位/超限坐标 fail-closed 不崩', () {
    final built = CadcraftDxfExporter.build(name: '样例工程', labels: _sample());
    // 无 xdata 的 POINT（CAD 手画辅助点）→ 静默忽略。
    const strayPoint = '0\nPOINT\n5\n9999\n330\n1F\n100\nAcDbEntity\n'
        '8\nOVIMAP_MARKER\n100\nAcDbPoint\n10\n100.000\n20\n100.000\n30\n0\n';
    final withStray = _insertIntoEntities(built.text, strayPoint);
    final out = CadcraftDxfImporter.importDxf(withStray, existing: []);
    expect(out.labels.length, _sample().length);

    // 超限平面坐标的 POINT（有 xdata）→ 跳过 + 警告，不崩。
    const badPoint = '0\nPOINT\n5\n9998\n330\n1F\n100\nAcDbEntity\n'
        '8\nOVIMAP_MARKER\n100\nAcDbPoint\n10\n1000000000000.000\n'
        '20\n100.000\n30\n0\n'
        '1001\nOVIMAP\n1000\nbad-1\n1000\n坏点\n1000\nmarker\n1000\npipe\n';
    final withBad = _insertIntoEntities(built.text, badPoint);
    final out2 = CadcraftDxfImporter.importDxf(withBad, existing: []);
    expect(out2.labels.length, _sample().length);
    expect(out2.report.warnings.any((w) => w.contains('超限')), isTrue);
    expect(out2.labels.any((l) => l.id == 'bad-1'), isFalse);

    // 非法输入。
    expect(() => CadcraftDxfImporter.parse(''), throwsFormatException);
    expect(() => CadcraftDxfImporter.parse('hello\nworld\n'),
        throwsFormatException);
    expect(() => CadcraftDxfImporter.parse('0\nSECTION\n2\nHEADER\n0\nENDSEC\n'),
        throwsFormatException); // 有 SECTION 但无 GEOREF
    // $INSUNITS ≠ 6 → 拒绝。
    final wrongUnits = built.text.replaceFirst(
        '\$INSUNITS\n70\n6', '\$INSUNITS\n70\n2');
    expect(wrongUnits, isNot(equals(built.text)));
    expect(() => CadcraftDxfImporter.parse(wrongUnits), throwsFormatException);
    // 投影名错误 → 拒绝。
    final wrongProj = built.text.replaceFirst(
        'OVIMAP_SPHERICAL_TM', 'OVIMAP_ELLIPSOIDAL_TM');
    expect(() => CadcraftDxfImporter.parse(wrongProj), throwsFormatException);
  });

  test('POLYLINE 旧式结构（POLYLINE + VERTEX + SEQEND）→ 轨迹', () {
    const dxf = '0\nSECTION\n2\nHEADER\n'
        '9\n\$INSUNITS\n70\n6\n'
        '0\nENDSEC\n'
        '0\nSECTION\n2\nENTITIES\n'
        '0\nPOLYLINE\n5\n30\n330\n1F\n100\nAcDbEntity\n8\nOVIMAP_TRACK\n'
        '66\n1\n10\n0.000\n20\n0.000\n30\n0.000\n70\n0\n'
        '1001\nOVIMAP\n1000\nold1\n1000\n老轨迹\n1000\ntrack\n1000\ntrack\n'
        '0\nVERTEX\n5\n31\n330\n1F\n100\nAcDbEntity\n8\nOVIMAP_TRACK\n'
        '100\nAcDbVertex\n10\n0.000\n20\n0.000\n30\n0.000\n'
        '0\nVERTEX\n5\n32\n330\n1F\n100\nAcDbEntity\n8\nOVIMAP_TRACK\n'
        '100\nAcDbVertex\n10\n100.000\n20\n0.000\n30\n0.000\n'
        '0\nSEQEND\n5\n33\n330\n1F\n100\nAcDbEntity\n'
        '0\nENDSEC\n'
        '0\nSECTION\n2\nOBJECTS\n'
        '0\nDICTIONARY\n5\n40\n330\n0\n100\nAcDbDictionary\n281\n1\n'
        '3\nGEOREF\n350\n41\n'
        '3\nVERTICES_old1\n350\n42\n'
        '0\nXRECORD\n5\n41\n330\n40\n100\nAcDbXrecord\n280\n1\n'
        '1000\nOVIMAP_SPHERICAL_TM\n'
        '1040\n32.1301\n1040\n114.0814\n1040\n114.0814\n1040\n1.0\n'
        '1040\n6378137.0\n1000\nmetre\n1000\nWGS84\n1000\n1.0\n'
        '0\nXRECORD\n5\n42\n330\n40\n100\nAcDbXrecord\n280\n1\n'
        '1070\n2\n1000\nv-old-1\n1000\nv-old-2\n'
        '0\nENDSEC\n'
        '0\nEOF\n';
    final out = CadcraftDxfImporter.importDxf(dxf, existing: []);
    expect(out.report.warnings, isEmpty);
    expect(out.labels.length, 2);
    expect(out.labels.map((l) => l.id).toList(), ['v-old-1', 'v-old-2']);
    expect(out.labels.every((l) => l.lineGroupId == 'old1'), isTrue);
    // POLYLINE 头部 10/20（0,0 基点）不得误作顶点：首顶点即原点逆算值。
    expect(out.labels.first.lat, closeTo(32.1301, 1e-9));
    expect(out.labels.first.lon, closeTo(114.0814, 1e-9));
    // 第二顶点在原点正东 100 m。
    expect(out.labels[1].lon, greaterThan(114.0814));
    expect((out.labels[1].lat - 32.1301).abs(), lessThan(1e-6));
  });

  test('无配对 TEXT（kind=marker）→ typeId text + 原 kind 存 link + 告警', () {
    const dxf = '0\nSECTION\n2\nHEADER\n'
        '9\n\$INSUNITS\n70\n6\n'
        '0\nENDSEC\n'
        '0\nSECTION\n2\nENTITIES\n'
        '0\nTEXT\n5\n30\n330\n1F\n100\nAcDbEntity\n8\nOVIMAP_MARKER\n'
        '100\nAcDbText\n7\nSimSun\n10\n10.000\n20\n20.000\n30\n0\n40\n2.500\n'
        '1\n孤文字\n'
        '1001\nOVIMAP\n1000\nlonely-1\n1000\n孤文字\n1000\nmarker\n1000\npipe\n'
        '0\nENDSEC\n'
        '0\nSECTION\n2\nOBJECTS\n'
        '0\nDICTIONARY\n5\n40\n330\n0\n100\nAcDbDictionary\n281\n1\n'
        '3\nGEOREF\n350\n41\n'
        '0\nXRECORD\n5\n41\n330\n40\n100\nAcDbXrecord\n280\n1\n'
        '1000\nOVIMAP_SPHERICAL_TM\n'
        '1040\n32.1301\n1040\n114.0814\n1040\n114.0814\n1040\n1.0\n'
        '1040\n6378137.0\n1000\nmetre\n1000\nWGS84\n1000\n1.0\n'
        '0\nENDSEC\n'
        '0\nEOF\n';
    final out = CadcraftDxfImporter.importDxf(dxf, existing: []);
    expect(out.labels.length, 1);
    expect(out.labels.first.typeId, 'text');
    expect(out.labels.first.name, '孤文字');
    expect(out.labels.first.extra?['ovimap_link']?['kind'], 'marker');
    expect(out.report.warnings.any((w) => w.contains('无配对 POINT')), isTrue);
  });
}
