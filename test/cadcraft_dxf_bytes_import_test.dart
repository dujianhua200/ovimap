// CadCraft DXF 字节导入（`showCadcraftDxfImportDialog` 的解析层）：
// 写出器 → 字节（UTF-8 / GBK）→ `importDxfBytes` → 新增/更新/跳过计数。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:ovimap/export/gbk_util.dart';

import 'package:ovimap/export/cadcraft_dxf.dart';
import 'package:ovimap/import/cadcraft_dxf_import.dart';
import 'package:ovimap/models/map_label.dart';

List<MapLabel> _labels() => [
      MapLabel(
          id: 'm1',
          typeId: 'concrete',
          lat: 32.1301,
          lon: 114.0814,
          name: '杆1'),
      MapLabel(
          id: 'v1',
          typeId: 'track',
          seq: 1,
          lat: 32.1301,
          lon: 114.0814,
          lineGroupId: 'g1'),
      MapLabel(
          id: 'v2',
          typeId: 'track',
          seq: 2,
          lat: 32.1302,
          lon: 114.0815,
          lineGroupId: 'g1'),
    ];

void main() {
  test('DXF 写出 → UTF-8 字节导入：新增全部', () {
    final dxf = CadcraftDxfExporter.build(name: '测试工程', labels: _labels());
    final out = CadcraftDxfImporter.importDxfBytes(
      utf8.encode(dxf.text),
      existing: const [],
    );
    expect(out.report.added, 3);
    expect(out.report.updated, 0);
    expect(out.report.skipped, 0);
    expect(out.labels.map((l) => l.id).toSet(), {'m1', 'v1', 'v2'});
  });

  test('DXF 写出 → GBK 字节导入：与 UTF-8 同计数（联动 DXF 写出为 GBK）', () {
    final dxf = CadcraftDxfExporter.build(name: '测试工程', labels: _labels());
    final out = CadcraftDxfImporter.importDxfBytes(
      gbkEncodeBytes(dxf.text),
      existing: const [],
    );
    expect(out.report.added, 3);
    expect(out.labels.map((l) => l.id).toSet(), {'m1', 'v1', 'v2'});
  });

  test('重复导入同一 DXF：0 改动（幂等，全部跳过）', () {
    final dxf = CadcraftDxfExporter.build(name: '测试工程', labels: _labels());
    final first = CadcraftDxfImporter.importDxfBytes(
      utf8.encode(dxf.text),
      existing: const [],
    );
    final second = CadcraftDxfImporter.importDxfBytes(
      utf8.encode(dxf.text),
      existing: first.labels,
    );
    expect(second.report.added, 0);
    expect(second.report.updated, 0);
    expect(second.report.skipped, 3);
    expect(second.labels.length, 3);
  });

  test('非 DXF 字节 → FormatException（中文失败，不崩溃）', () {
    expect(
      () => CadcraftDxfImporter.importDxfBytes(
        utf8.encode('这不是 DXF'),
        existing: const [],
      ),
      throwsA(isA<FormatException>()),
    );
  });
}
