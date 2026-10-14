import 'dart:convert';

import 'package:gbk_codec/gbk_codec.dart';

import '../geo/mercator.dart';
import '../models/map_label.dart';
import 'geojson_import.dart';

/// CadCraft 导出的带地理参照 DXF（`.ovimap.dxf`）→ ovimap 标签（回传导入），
/// 规则见 `docs/cadcraft-link.md` §3 / §4 / §5.3 / §6（定稿 v1.0）。
///
/// 与 GeoJSON 导入（规范路径）的关键区别（§4.6）：
/// - DXF **不携带**业务字段（`segCable` / `distanceM` / `note` 等）与透传属性：
///   upsert 时**绝不**用缺省值覆盖 ovimap 侧已有业务字段（只更新几何、
///   归组、闭合标志与 DXF 实际携带的名/类型/照片）；
/// - 轨迹顶点 ID 依赖 `VERTICES_<lineGroupId>` XRECORD；缺失时警告 +
///   生成新 ID（与 GeoJSON 导入 T4 一致），不拒绝整个文件；
/// - DXF 不含 `exported_at`，故**不做** §6.4 工程级冲突判定（MVP 冲突判定
///   需要文件时间戳；DXF 回传按正常 upsert，调用方如需冲突判定请走 GeoJSON）。
///
/// 校验（fail-closed，整个文件拒绝并抛 [FormatException]，绝不崩溃）：
/// - 不是 DXF（无 SECTION）/ 组码对损坏 / 输入超限（见 [_maxDxfChars] 等）；
/// - 缺 `GEOREF` XRECORD（**无 GEOREF 时拒绝导入**，绝不静默按错误投影导入；
///   本仓库没有“现有 DXF 导入路径”，等距圆柱近似与联动投影不得混用，§3.6）；
/// - `GEOREF` 投影名 ≠ `OVIMAP_SPHERICAL_TM`（遇 `OVIMAP_ELLIPSOIDAL_TM`
///   同样拒绝，不得按球面公式误算），或 R ≠ 6378137 / k₀ ≠ 1.0；
/// - `$INSUNITS` 存在且 ≠ 6（米）；缺省时按 6 处理并警告。
///
/// 逐实体跳过并记入 warnings（不拒绝整个文件）：
/// - 无 OVIMAP xdata 的实体（CAD 手画辅助线，§5.3：忽略，**静默**，不刷屏）；
/// - xdata 残缺 / kind 与实体类型不匹配 / 坐标非法或超限 / 轨迹顶点数 < 2；
/// - 同 id 在轨迹顶点与独立点中同时出现（保留轨迹顶点版本，跳过独立点）。
///
/// 实体映射（§5.3）：
/// - POINT（`OVIMAP_MARKER`，kind=marker/photo）→ 标记/照片钉；配对 TEXT
///   内容优先于 xdata 的 `name`；`OVIMAP_PHOTO` 层 `PHOTO: …` TEXT → 照片名；
/// - 无配对 POINT 的 TEXT（kind=marker）→ `MapLabel(typeId='text')` + 告警，
///   原 kind 存入 `extra['ovimap_link']['kind']`，往返不丢；
/// - LWPOLYLINE / POLYLINE（+VERTEX…+SEQEND，`OVIMAP_TRACK`）→ 轨迹链
///   （`lineGroupId` = xdata `ovimap_id`）；闭合标志 → 首点 `closedArea`；
///   闭合环首尾重复点去重（同时去重 VERTICES 末尾重复 id）；
/// - TEXT / MTEXT（`OVIMAP_LABEL`，kind=label）→ 文字标签（MTEXT 的 `\P` 还原换行）。
///
/// 坐标：DXF 平面米经 §3.3 逆算 → WGS-84，直接存入 `MapLabel`，不经过 GCJ-02。
class CadcraftDxfImporter {
  CadcraftDxfImporter._();

  /// 输入上限（fail-closed 超限保护）：文本 64M 字符、组码对 4M、实体 200k。
  static const int _maxDxfChars = 64 * 1024 * 1024;
  static const int _maxPairs = 4000000;
  static const int _maxEntities = 200000;

  /// 平面坐标绝对值上限（米）：超出 → 该实体跳过并警告（防逆算溢出/非法坐标）。
  static const double _maxPlaneCoord = 10000000;

  /// 解析（纯函数，不写盘）。文件级错误抛 [FormatException]。
  static CadcraftDxfParseResult parse(String text) {
    final parsed = _parseInternal(text);
    return CadcraftDxfParseResult(
      labels: [for (final i in parsed.incoming) i.label],
      warnings: parsed.warnings,
      originLat: parsed.originLat,
      originLon: parsed.originLon,
      missingVertexTracks: parsed.missingVertexTracks,
    );
  }

  /// 从字节解析：先按 UTF-8 严格解码，失败则按 GBK 解码
  /// （联动 DXF 写出为 GBK 编码，见 `CadcraftDxfExporter`）。
  static CadcraftDxfParseResult parseBytes(List<int> bytes) {
    if (bytes.length > _maxDxfChars) {
      throw const FormatException('DXF 文件超限（>64MB），拒绝导入');
    }
    String text;
    try {
      text = utf8.decode(bytes);
    } on FormatException {
      text = gbk_bytes.decode(bytes);
    }
    return parse(text);
  }

  /// 从字节导入：UTF-8 严格解码失败则按 GBK 解码（与 [parseBytes] 同口径），
  /// 再走 [importDxf]。供文件选择器（`File.readAsBytes`）调用。
  static CadcraftImportOutcome importDxfBytes(
    List<int> bytes, {
    required List<MapLabel> existing,
  }) {
    if (bytes.length > _maxDxfChars) {
      throw const FormatException('DXF 文件超限（>64MB），拒绝导入');
    }
    String text;
    try {
      text = utf8.decode(bytes);
    } on FormatException {
      text = gbk_bytes.decode(bytes);
    }
    return importDxf(text, existing: existing);
  }

  /// 高层入口：解析 + 按 DXF 语义 upsert，一次返回新标签列表与报告。
  ///
  /// [existing] 为当前工程标签（不被修改）。
  /// 与 [GeojsonLabelImporter.importGeojson] 不同：DXF 不做冲突判定
  /// （无 `exported_at`），不做删除（DXF 无 `ovimap_deletes`）。
  static CadcraftImportOutcome importDxf(
    String text, {
    required List<MapLabel> existing,
  }) {
    final parsed = _parseInternal(text);
    final merged = [for (final l in existing) l.clone()];
    final byId = {for (final l in merged) l.id: l};
    var added = 0, updated = 0, skipped = 0;
    for (final inc in parsed.incoming) {
      final hit = byId[inc.label.id];
      if (hit == null) {
        merged.add(inc.label.clone());
        byId[inc.label.id] = merged.last;
        added++;
      } else if (_dxfSame(hit, inc)) {
        skipped++;
      } else {
        _dxfApply(hit, inc);
        updated++;
      }
    }
    return CadcraftImportOutcome(
      labels: merged,
      report: CadcraftImportReport(
        added: added,
        updated: updated,
        skipped: skipped,
        deleted: 0,
        conflicts: const [],
        missingPhotos: const [],
        warnings: parsed.warnings,
      ),
    );
  }

  // ===================== 解析 =====================

  static _DxfParsed _parseInternal(String text) {
    final warnings = <String>[];
    if (text.length > _maxDxfChars) {
      throw const FormatException('DXF 文件超限（>64MB），拒绝导入');
    }
    final pairs = _tokenize(text);
    if (pairs.length > _maxPairs) {
      throw const FormatException('DXF 组码对超限，拒绝导入');
    }
    final sections = _splitSections(pairs);
    if (sections.isEmpty) {
      throw const FormatException('不是 DXF 文件（缺 SECTION）');
    }

    // ---- HEADER：$INSUNITS（§4.5）----
    final header = sections['HEADER'] ?? const <_Pair>[];
    final insUnits = _headerValue(header, r'$INSUNITS', 70);
    if (insUnits != null && insUnits != '6') {
      throw FormatException(
          'DXF 单位 $insUnits 不是米（\$INSUNITS 必须为 6），拒绝导入');
    }
    if (insUnits == null) {
      warnings.add('DXF 缺 \$INSUNITS，默认按米处理');
    }

    // ---- OBJECTS：GEOREF + VERTICES_*（§4.3）----
    final objects = _splitEntities(sections['OBJECTS'] ?? const <_Pair>[]);
    final georef = _parseGeoref(objects, warnings);
    final verticesByGid = _parseVertices(objects, warnings);

    // ---- ENTITIES ----
    final rawEntities = _splitEntities(sections['ENTITIES'] ?? const <_Pair>[]);
    if (rawEntities.length > _maxEntities) {
      throw const FormatException('DXF 实体数超限，拒绝导入');
    }
    final entities = _groupPolylines(rawEntities);

    final incoming = <_Incoming>[];
    final trackVertexIds = <String>{};
    final missingVertexTracks = <String>[];

    // 轨迹先行（顶点 id 集合供后续点/文字碰撞检测用）。
    final trackByGid = <String, List<_Incoming>>{};
    for (final e in entities) {
      if (e.type != 'LWPOLYLINE' && e.type != 'POLYLINE') continue;
      final built = _buildTrack(
        e,
        originLat: georef.originLat,
        originLon: georef.originLon,
        verticesByGid: verticesByGid,
        warnings: warnings,
        missingVertexTracks: missingVertexTracks,
      );
      if (built == null) continue;
      final gid = built.first.label.lineGroupId;
      if (trackByGid.containsKey(gid)) {
        warnings.add('轨迹 $gid 重复出现，已保留后者');
      }
      trackByGid[gid] = built;
    }
    for (final list in trackByGid.values) {
      for (final inc in list) {
        incoming.add(inc);
        trackVertexIds.add(inc.label.id);
      }
    }

    // 点 + 文字。
    final points = <String, _PointRec>{};
    final texts = <_TextRec>[];
    for (final e in entities) {
      if (e.type == 'POINT') {
        final rec = _pointRec(e, warnings);
        if (rec == null) continue;
        if (points.containsKey(rec.id)) {
          warnings.add('标记 ${rec.id} 重复出现，已保留后者');
        }
        points[rec.id] = rec;
      } else if (e.type == 'TEXT' || e.type == 'MTEXT') {
        final rec = _textRec(e, warnings);
        if (rec != null) texts.add(rec);
      }
    }

    // TEXT 按 id 分流：配对 POINT 的 name / PHOTO 提示 / 独立文字。
    final nameTextById = <String, String>{};
    final photosById = <String, List<String>>{};
    final leftoverTexts = <_TextRec>[];
    for (final t in texts) {
      if (t.isPhotoPrompt) {
        final prev = photosById[t.id];
        if (prev != null) {
          warnings.add('标记 ${t.id} 有多个 PHOTO 提示，已保留后者');
        }
        photosById[t.id] = t.photos;
        continue;
      }
      if ((t.kind == 'marker' || t.kind == 'photo') &&
          points.containsKey(t.id)) {
        if (nameTextById.containsKey(t.id)) {
          warnings.add('标记 ${t.id} 有多个配对 TEXT，已保留后者');
        }
        nameTextById[t.id] = t.content;
        continue;
      }
      leftoverTexts.add(t);
    }

    // POINT → 标记/照片钉（与轨迹顶点 id 碰撞 → 保留轨迹版本，跳过标记）。
    for (final p in points.values) {
      if (trackVertexIds.contains(p.id)) {
        warnings.add(
            'id ${p.id} 同时出现在轨迹顶点与标记中，已保留轨迹顶点版本，标记已跳过');
        continue;
      }
      final ll = _inverse(p.x, p.y,
          originLat: georef.originLat, originLon: georef.originLon);
      if (ll == null) {
        warnings.add('标记 ${p.id} 平面坐标超限，已跳过');
        continue;
      }
      final name = nameTextById[p.id] ?? p.name;
      final photos = photosById[p.id];
      incoming.add(_Incoming(
        MapLabel(
          id: p.id,
          typeId: p.type.isEmpty ? 'pipe' : p.type,
          lat: ll[0],
          lon: ll[1],
          name: name,
          photoPaths: photos ?? const [],
          extra: p.kind == 'photo'
              ? const {
                  'ovimap_link': {'kind': 'photo'}
                }
              : null,
        ),
        nameAuth: true,
        typeAuth: true,
        photosAuth: photos != null,
      ));
    }

    // 剩余 TEXT：标签 / 无配对 POINT 的 marker/photo TEXT。
    for (final t in leftoverTexts) {
      if (trackVertexIds.contains(t.id)) {
        warnings.add(
            'id ${t.id} 同时出现在轨迹顶点与文字中，已保留轨迹顶点版本，文字已跳过');
        continue;
      }
      final ll = _inverse(t.x, t.y,
          originLat: georef.originLat, originLon: georef.originLon);
      if (ll == null) {
        warnings.add('文字 ${t.id} 平面坐标超限，已跳过');
        continue;
      }
      if (t.kind == 'label') {
        incoming.add(_Incoming(
          MapLabel(
            id: t.id,
            typeId: 'text',
            lat: ll[0],
            lon: ll[1],
            name: t.content,
          ),
          nameAuth: true,
          typeAuth: true,
        ));
        continue;
      }
      if (t.kind == 'marker' || t.kind == 'photo') {
        // §5.3：无配对 TEXT（kind=marker）→ typeId='text' + 告警，原 kind 存 link。
        warnings.add(
            '文字 ${t.id}（kind=${t.kind}）无配对 POINT，已按独立文字导入');
        incoming.add(_Incoming(
          MapLabel(
            id: t.id,
            typeId: 'text',
            lat: ll[0],
            lon: ll[1],
            name: t.content,
            extra: {
              'ovimap_link': {'kind': t.kind}
            },
          ),
          nameAuth: true,
          typeAuth: true,
        ));
        continue;
      }
      warnings.add('文字 ${t.id} kind 未知（${t.kind}），已跳过');
    }

    // 最终去重（防御：同 id 两次出现 → 保留后者并告警）。
    final deduped = <_Incoming>[];
    final seenIdx = <String, int>{};
    for (final inc in incoming) {
      final prev = seenIdx[inc.label.id];
      if (prev != null) {
        warnings.add('要素 id ${inc.label.id} 重复出现，已保留后者');
        deduped[prev] = inc;
        continue;
      }
      seenIdx[inc.label.id] = deduped.length;
      deduped.add(inc);
    }

    return _DxfParsed(
      incoming: deduped,
      warnings: warnings,
      originLat: georef.originLat,
      originLon: georef.originLon,
      missingVertexTracks: missingVertexTracks,
    );
  }

  // ===================== 分词与分段 =====================

  /// DXF 组码对：奇数行组码 / 偶数行值。组码行非法 → 整个文件拒绝。
  static List<_Pair> _tokenize(String text) {
    var lines = text.split('\n');
    while (lines.isNotEmpty && lines.last.trim().isEmpty) {
      lines.removeLast();
    }
    if (lines.length.isOdd) {
      throw const FormatException('DXF 组码对损坏（行数为奇数）');
    }
    final pairs = <_Pair>[];
    for (var i = 0; i < lines.length; i += 2) {
      final codeLine = lines[i].trim();
      if (codeLine.isEmpty) {
        throw FormatException('DXF 第 ${i + 1} 行组码为空');
      }
      final code = int.tryParse(codeLine);
      if (code == null) {
        throw FormatException('DXF 第 ${i + 1} 行组码非法：$codeLine');
      }
      var value = lines[i + 1];
      if (value.endsWith('\r')) value = value.substring(0, value.length - 1);
      pairs.add(_Pair(code, value));
    }
    return pairs;
  }

  /// 按 SECTION 切段：`{段名: 段内组码对}`（不含 SECTION/ENDSEC 标记本身）。
  static Map<String, List<_Pair>> _splitSections(List<_Pair> pairs) {
    final out = <String, List<_Pair>>{};
    String? current;
    List<_Pair>? buf;
    for (var i = 0; i < pairs.length; i++) {
      final p = pairs[i];
      if (p.code == 0 && p.value == 'SECTION') {
        if (i + 1 < pairs.length && pairs[i + 1].code == 2) {
          current = pairs[i + 1].value.trim();
          buf = <_Pair>[];
          out[current] = buf;
          i++;
        }
        continue;
      }
      if (p.code == 0 && p.value == 'ENDSEC') {
        current = null;
        buf = null;
        continue;
      }
      buf?.add(p);
    }
    return out;
  }

  /// 段内按 `0 <类型>` 切实体/对象。
  static List<_Entity> _splitEntities(List<_Pair> pairs) {
    final out = <_Entity>[];
    _Entity? cur;
    for (final p in pairs) {
      if (p.code == 0) {
        cur = _Entity(p.value.trim(), []);
        out.add(cur);
      } else {
        cur?.pairs.add(p);
      }
    }
    return out;
  }

  /// POLYLINE 旧式结构：POLYLINE + VERTEX…+ SEQEND 合并为一个轨迹实体
  /// （VERTEX 的 10/20 汇总为 `__vertices` 伪组码对，供 _buildTrack 统一读取）。
  static List<_Entity> _groupPolylines(List<_Entity> raw) {
    final out = <_Entity>[];
    for (var i = 0; i < raw.length; i++) {
      final e = raw[i];
      if (e.type != 'POLYLINE') {
        out.add(e);
        continue;
      }
      // POLYLINE 头部自带 10/20/30（基点，非顶点），剥离后再合并 VERTEX 坐标。
      final merged = _Entity('POLYLINE', [
        for (final p in e.pairs)
          if (p.code != 10 && p.code != 20 && p.code != 30) p
      ]);
      var j = i + 1;
      while (j < raw.length && raw[j].type == 'VERTEX') {
        for (final p in raw[j].pairs) {
          if (p.code == 10 || p.code == 20) merged.pairs.add(p);
        }
        j++;
      }
      // SEQEND（若有）消费掉；缺 SEQEND 也不拒绝（容错）。
      // 闭合标志仍从 POLYLINE 自身 70 读取，无需此处处理。
      if (j < raw.length && raw[j].type == 'SEQEND') j++;
      i = j - 1;
      out.add(merged);
    }
    return out;
  }

  static String? _headerValue(
      List<_Pair> header, String name, int valueCode) {
    for (var i = 0; i + 1 < header.length; i++) {
      if (header[i].code == 9 && header[i].value.trim() == name) {
        for (var j = i + 1; j < header.length; j++) {
          if (header[j].code == valueCode) return header[j].value.trim();
          if (header[j].code == 9) break;
        }
      }
    }
    return null;
  }

  // ===================== GEOREF / VERTICES =====================

  /// 解析 GEOREF XRECORD（§4.3）：优先按字典链定位，字典缺失时回退为
  /// “首个 1000 == OVIMAP_SPHERICAL_TM 的 XRECORD”（CadCraft 侧结构差异容错；
  /// 此时 VERTICES 无法按字典键定位，按缺失处理并警告）。
  static _Georef _parseGeoref(
      List<_Entity> objects, List<String> warnings) {
    final dicts = <String, Map<String, String>>{};
    final xrecs = <String, _Entity>{};
    for (final o in objects) {
      if (o.type == 'DICTIONARY') {
        final handle = _firstValue(o.pairs, 5) ?? '';
        final entries = <String, String>{};
        for (var i = 0; i + 1 < o.pairs.length; i++) {
          if (o.pairs[i].code == 3 && o.pairs[i + 1].code == 350) {
            entries[o.pairs[i].value.trim()] = o.pairs[i + 1].value.trim();
          }
        }
        if (handle.isNotEmpty) dicts[handle] = entries;
      } else if (o.type == 'XRECORD') {
        final handle = _firstValue(o.pairs, 5) ?? '';
        if (handle.isNotEmpty) xrecs[handle] = o;
      }
    }
    _Entity? georefXrec;
    for (final entries in dicts.values) {
      final h = entries['GEOREF'];
      if (h != null && xrecs.containsKey(h)) {
        georefXrec = xrecs[h];
        break;
      }
    }
    georefXrec ??= _fallbackGeorefXrec(xrecs, warnings);
    if (georefXrec == null) {
      throw const FormatException(
          'DXF 缺 GEOREF 地理参照（OVIMAP_GEOREF 字典 / GEOREF XRECORD），'
          '无法确定投影原点，拒绝导入');
    }
    return _parseGeorefXrec(georefXrec);
  }

  static _Entity? _fallbackGeorefXrec(
      Map<String, _Entity> xrecs, List<String> warnings) {
    for (final x in xrecs.values) {
      final first1000 = _valuesOf(x.pairs, 1000);
      if (first1000.isNotEmpty &&
          first1000.first.trim() == 'OVIMAP_SPHERICAL_TM') {
        warnings.add('DXF 字典结构异常，已按 XRECORD 内容回退定位 GEOREF');
        return x;
      }
    }
    return null;
  }

  static _Georef _parseGeorefXrec(_Entity xrec) {
    final strings = _valuesOf(xrec.pairs, 1000);
    final nums = _valuesOf(xrec.pairs, 1040);
    if (strings.isEmpty || nums.length < 5) {
      throw const FormatException('GEOREF XRECORD 结构不完整（缺投影名/数值），拒绝导入');
    }
    final projection = strings.first.trim();
    if (projection != 'OVIMAP_SPHERICAL_TM') {
      throw FormatException(
          '不支持的投影：$projection（仅支持 OVIMAP_SPHERICAL_TM）');
    }
    final originLat = double.tryParse(nums[0].trim());
    final originLon = double.tryParse(nums[1].trim());
    final scale = double.tryParse(nums[3].trim());
    final radius = double.tryParse(nums[4].trim());
    if (originLat == null || originLon == null) {
      throw const FormatException('GEOREF 原点经纬度非法，拒绝导入');
    }
    if (originLat < -90 || originLat > 90 || originLon < -180 || originLon > 180) {
      throw FormatException(
          'GEOREF 原点越界（lat=$originLat, lon=$originLon），拒绝导入');
    }
    if (scale != null && (scale - 1.0).abs() > 1e-9) {
      throw FormatException('不支持的比例因子：$scale（仅支持 1.0）');
    }
    if (radius != null && (radius - 6378137.0).abs() > 1e-6) {
      throw FormatException('不支持的球半径：$radius（仅支持 6378137）');
    }
    if (strings.length > 1 && strings[1].trim() != 'metre') {
      throw FormatException('不支持的单位：${strings[1]}（仅支持 metre）');
    }
    if (strings.length > 2 && strings[2].trim() != 'WGS84') {
      throw FormatException('不支持的源 CRS：${strings[2]}（仅支持 WGS84）');
    }
    return _Georef(originLat: originLat, originLon: originLon);
  }

  /// 解析 `VERTICES_<gid>` XRECORD（§4.3）：1070 顶点数 + 1000×N 顶点 id。
  static Map<String, List<String>> _parseVertices(
      List<_Entity> objects, List<String> warnings) {
    final dicts = <String, Map<String, String>>{};
    final xrecs = <String, _Entity>{};
    for (final o in objects) {
      if (o.type == 'DICTIONARY') {
        final handle = _firstValue(o.pairs, 5) ?? '';
        final entries = <String, String>{};
        for (var i = 0; i + 1 < o.pairs.length; i++) {
          if (o.pairs[i].code == 3 && o.pairs[i + 1].code == 350) {
            entries[o.pairs[i].value.trim()] = o.pairs[i + 1].value.trim();
          }
        }
        if (handle.isNotEmpty) dicts[handle] = entries;
      } else if (o.type == 'XRECORD') {
        final handle = _firstValue(o.pairs, 5) ?? '';
        if (handle.isNotEmpty) xrecs[handle] = o;
      }
    }
    final out = <String, List<String>>{};
    for (final entries in dicts.values) {
      for (final e in entries.entries) {
        if (!e.key.startsWith('VERTICES_')) continue;
        final gid = e.key.substring('VERTICES_'.length);
        final x = xrecs[e.value];
        if (x == null) {
          warnings.add('轨迹 $gid 的 VERTICES XRECORD 缺失，顶点将生成新 ID');
          continue;
        }
        final ids = _valuesOf(x.pairs, 1000);
        final countStr = _firstValue(x.pairs, 1070);
        final count = countStr == null ? null : int.tryParse(countStr.trim());
        if (count != null && count != ids.length) {
          warnings.add(
              '轨迹 $gid 的 VERTICES 计数（$count）与 id 数（${ids.length}）不一致，'
              '以实际 id 数为准，缺失的顶点将生成新 ID');
        }
        out[gid] = [for (final id in ids) id.trim()];
      }
    }
    return out;
  }

  // ===================== 实体构建 =====================

  /// 轨迹实体 → 顶点 [_Incoming] 列表；非法 → null（已记警告）。
  static List<_Incoming>? _buildTrack(
    _Entity e, {
    required double originLat,
    required double originLon,
    required Map<String, List<String>> verticesByGid,
    required List<String> warnings,
    required List<String> missingVertexTracks,
  }) {
    final xdata = _xdataOf(e.pairs);
    if (xdata == null) return null; // 无 xdata → 忽略（静默，§5.3）。
    if (xdata.kind != 'track') {
      warnings.add('轨迹实体 ${xdata.id} kind=${xdata.kind} 非 track，已跳过');
      return null;
    }
    final gid = xdata.id;
    if (gid.isEmpty) {
      warnings.add('轨迹实体缺 ovimap_id，已跳过');
      return null;
    }
    final flags = _intValue(e.pairs, 70) ?? 0;
    final closed = (flags & 1) == 1;
    final rawXy = _xyPairs(e.pairs);
    if (rawXy.length < 2) {
      warnings.add('轨迹 $gid 顶点数 < 2，已跳过');
      return null;
    }
    // 闭合环首尾重复去重（同时去重 VERTICES 末尾重复 id）。
    var xy = rawXy;
    var ids = verticesByGid[gid];
    var idsFromXrec = ids != null;
    if (closed && xy.length >= 2) {
      final first = xy.first, last = xy.last;
      if ((first.$1 - last.$1).abs() < 1e-9 &&
          (first.$2 - last.$2).abs() < 1e-9) {
        xy = xy.sublist(0, xy.length - 1);
        if (ids != null && ids.length == rawXy.length) {
          ids = ids.sublist(0, ids.length - 1);
        }
      }
    }
    if (ids == null) {
      warnings.add('轨迹 $gid 缺 VERTICES_$gid XRECORD，顶点已生成新 ID');
      missingVertexTracks.add(gid);
      ids = [];
    }
    if (ids.length < xy.length) {
      if (idsFromXrec) {
        warnings.add(
            '轨迹 $gid 的 VERTICES id 数（${ids.length}）少于顶点数（${xy.length}），'
            '缺失的顶点已生成新 ID');
      }
      ids = [...ids, for (var i = ids.length; i < xy.length; i++) ''];
    } else if (ids.length > xy.length) {
      warnings.add(
          '轨迹 $gid 的 VERTICES id 数（${ids.length}）多于顶点数（${xy.length}），'
          '多余 id 已忽略');
      ids = ids.sublist(0, xy.length);
    }
    final out = <_Incoming>[];
    for (var i = 0; i < xy.length; i++) {
      final ll = _inverse(xy[i].$1, xy[i].$2,
          originLat: originLat, originLon: originLon);
      if (ll == null) {
        warnings.add('轨迹 $gid 第 $i 顶点平面坐标超限，已跳过该点');
        continue;
      }
      final vid = ids[i].isEmpty ? null : ids[i];
      out.add(_Incoming(
        MapLabel(
          id: vid,
          typeId: 'track',
          seq: out.length + 1,
          lat: ll[0],
          lon: ll[1],
          lineGroupId: gid,
          closedArea: closed && out.isEmpty,
        ),
        isVertex: true,
      ));
    }
    if (out.isEmpty) {
      warnings.add('轨迹 $gid 无有效顶点，已跳过');
      return null;
    }
    return out;
  }

  static _PointRec? _pointRec(_Entity e, List<String> warnings) {
    final xdata = _xdataOf(e.pairs);
    if (xdata == null) return null; // 无 xdata → 忽略（静默）。
    if (xdata.kind != 'marker' && xdata.kind != 'photo') {
      warnings.add('POINT ${xdata.id} kind=${xdata.kind} 非 marker/photo，已跳过');
      return null;
    }
    if (xdata.id.isEmpty) {
      warnings.add('POINT 缺 ovimap_id，已跳过');
      return null;
    }
    final xy = _firstXy(e.pairs);
    if (xy == null) {
      warnings.add('POINT ${xdata.id} 缺坐标，已跳过');
      return null;
    }
    if (!_planeOk(xy.$1, xy.$2)) {
      warnings.add('POINT ${xdata.id} 平面坐标超限，已跳过');
      return null;
    }
    return _PointRec(
        id: xdata.id, name: xdata.name, kind: xdata.kind, type: xdata.type,
        x: xy.$1, y: xy.$2);
  }

  static _TextRec? _textRec(_Entity e, List<String> warnings) {
    final xdata = _xdataOf(e.pairs);
    if (xdata == null) return null; // 无 xdata → 忽略（静默）。
    if (xdata.id.isEmpty) {
      warnings.add('TEXT 缺 ovimap_id，已跳过');
      return null;
    }
    final xy = _firstXy(e.pairs);
    if (xy == null) {
      warnings.add('TEXT ${xdata.id} 缺坐标，已跳过');
      return null;
    }
    if (!_planeOk(xy.$1, xy.$2)) {
      warnings.add('TEXT ${xdata.id} 平面坐标超限，已跳过');
      return null;
    }
    final raw = _firstValue(e.pairs, 1) ?? '';
    final content = e.type == 'MTEXT' ? _mtextToPlain(raw) : raw;
    final isPhotoPrompt =
        content.trimLeft().startsWith('PHOTO:') || content.trimLeft().startsWith('PHOTO：');
    final photos = <String>[];
    if (isPhotoPrompt) {
      final rest = content.trimLeft().substring('PHOTO:'.length);
      for (final part in rest.split(',')) {
        final f = part.trim();
        if (f.isEmpty) continue;
        if (f.contains('/') || f.contains('\\') || f.contains('..')) {
          warnings.add('非法照片条目已丢弃：$f（photos[] 只允许 basename）');
          continue;
        }
        if (!photos.contains(f)) photos.add(f);
      }
    }
    // 逆算在调用方按统一原点做（此处只存平面坐标）。
    return _TextRec(
      id: xdata.id,
      kind: xdata.kind,
      content: content,
      isPhotoPrompt: isPhotoPrompt,
      photos: photos,
      x: xy.$1,
      y: xy.$2,
    );
  }

  // ===================== upsert（DXF 语义） =====================

  /// DXF 携带的字段是否与现有标签一致（仅比较 DXF 权威字段；
  /// 业务字段/note 永远不参与比较，见文件头说明）。
  static bool _dxfSame(MapLabel old, _Incoming inc) {
    final l = inc.label;
    if (old.lat != l.lat ||
        old.lon != l.lon ||
        old.lineGroupId != l.lineGroupId) {
      return false;
    }
    if (inc.isVertex) {
      return old.seq == l.seq && old.closedArea == l.closedArea;
    }
    if (inc.nameAuth && old.name != l.name) return false;
    if (inc.typeAuth && old.typeId != l.typeId) return false;
    if (inc.photosAuth && !_listEq(old.photoPaths, l.photoPaths)) return false;
    final oldKind = _linkKind(old);
    final newKind = _linkKind(l);
    if (oldKind != newKind) return false;
    return true;
  }

  /// 应用 DXF 更新（仅写 DXF 权威字段；业务字段/note/seq（非顶点）永不覆盖）。
  static void _dxfApply(MapLabel target, _Incoming inc) {
    final l = inc.label;
    target.lat = l.lat;
    target.lon = l.lon;
    target.lineGroupId = l.lineGroupId;
    if (inc.isVertex) {
      target.seq = l.seq;
      target.closedArea = l.closedArea;
    } else {
      if (inc.nameAuth) target.name = l.name;
      if (inc.typeAuth) target.typeId = l.typeId;
      if (inc.photosAuth) target.photoPaths = List<String>.from(l.photoPaths);
    }
    final newKind = _linkKind(l);
    if (newKind != null) {
      final merged = Map<String, dynamic>.from(target.extra ?? {});
      final link = merged['ovimap_link'] is Map
          ? Map<String, dynamic>.from(merged['ovimap_link'] as Map)
          : <String, dynamic>{};
      link['kind'] = newKind;
      merged['ovimap_link'] = link;
      target.extra = merged;
    }
  }

  static String? _linkKind(MapLabel l) {
    final link = l.extra?['ovimap_link'];
    if (link is Map) return link['kind']?.toString();
    return null;
  }

  static bool _listEq(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  // ===================== 小工具 =====================

  /// 实体 xdata：`1001 OVIMAP` 后的连续 `1000`（id/name/kind/type，§4.4）。
  /// 无 OVIMAP xdata → null；不足 4 条 → null（残缺，调用方警告由 kind 判定覆盖，
  /// 此处返回 null 即按“无 xdata”忽略，避免残缺 xdata 误导入）。
  static _Xdata? _xdataOf(List<_Pair> pairs) {
    for (var i = 0; i < pairs.length; i++) {
      if (pairs[i].code == 1001 && pairs[i].value.trim() == 'OVIMAP') {
        final strings = <String>[];
        for (var j = i + 1; j < pairs.length; j++) {
          if (pairs[j].code != 1000) break;
          strings.add(pairs[j].value);
        }
        if (strings.length < 4) return null;
        return _Xdata(
          id: strings[0],
          name: strings[1],
          kind: strings[2].trim(),
          type: strings[3].trim(),
        );
      }
    }
    return null;
  }

  static String? _firstValue(List<_Pair> pairs, int code) {
    for (final p in pairs) {
      if (p.code == code) return p.value;
    }
    return null;
  }

  static List<String> _valuesOf(List<_Pair> pairs, int code) =>
      [for (final p in pairs) if (p.code == code) p.value];

  static int? _intValue(List<_Pair> pairs, int code) {
    final v = _firstValue(pairs, code);
    if (v == null) return null;
    return int.tryParse(v.trim());
  }

  static double? _doubleValue(List<_Pair> pairs, int code) {
    final v = _firstValue(pairs, code);
    if (v == null) return null;
    return double.tryParse(v.trim());
  }

  /// 第一个 10/20 坐标对。
  static (double, double)? _firstXy(List<_Pair> pairs) {
    final x = _doubleValue(pairs, 10);
    final y = _doubleValue(pairs, 20);
    if (x == null || y == null) return null;
    return (x, y);
  }

  /// 全部 10/20 坐标对（按出现顺序，LWPOLYLINE 顶点 / POLYLINE 合并后的 VERTEX）。
  static List<(double, double)> _xyPairs(List<_Pair> pairs) {
    final out = <(double, double)>[];
    double? pendingX;
    for (final p in pairs) {
      if (p.code == 10) {
        pendingX = double.tryParse(p.value.trim());
      } else if (p.code == 20) {
        final y = double.tryParse(p.value.trim());
        if (pendingX != null && y != null) out.add((pendingX, y));
        pendingX = null;
      }
    }
    return out;
  }

  static bool _planeOk(double x, double y) =>
      x.isFinite &&
      y.isFinite &&
      x.abs() <= _maxPlaneCoord &&
      y.abs() <= _maxPlaneCoord;

  /// §3.3 逆算；结果非法/越界 → null（调用方跳过该点并警告）。
  static List<double>? _inverse(double x, double y,
      {required double originLat, required double originLon}) {
    if (!_planeOk(x, y)) return null;
    final ll = SphericalMercator.inverse(x, y,
        originLat: originLat, originLon: originLon);
    final lat = ll[0], lon = ll[1];
    if (!lat.isFinite ||
        !lon.isFinite ||
        lat < -90 ||
        lat > 90 ||
        lon < -180 ||
        lon > 180) {
      return null;
    }
    return ll;
  }

  /// MTEXT 内容 → 纯文本：`\P` → 换行；`\\` → `\`；`\~` → 空格。
  static String _mtextToPlain(String raw) => raw
      .replaceAll(r'\P', '\n')
      .replaceAll(r'\~', ' ')
      .replaceAll(r'\\', r'\');
}

/// 组码对（组码 + 原始值行，不 trim 值内容）。
class _Pair {
  final int code;
  final String value;
  const _Pair(this.code, this.value);
}

/// 段内实体/对象（类型 + 组码对）。
class _Entity {
  final String type;
  final List<_Pair> pairs;
  _Entity(this.type, this.pairs);
}

/// 实体 xdata（§4.4）。
class _Xdata {
  final String id;
  final String name;
  final String kind;
  final String type;
  const _Xdata(
      {required this.id,
      required this.name,
      required this.kind,
      required this.type});
}

/// GEOREF（§4.3）：原点经纬度（中央子午线 = 原点经度）。
class _Georef {
  final double originLat;
  final double originLon;
  const _Georef({required this.originLat, required this.originLon});
}

/// POINT 实体解析结果（平面坐标，待统一逆算）。
class _PointRec {
  final String id;
  final String name;
  final String kind;
  final String type;
  final double x;
  final double y;
  const _PointRec({
    required this.id,
    required this.name,
    required this.kind,
    required this.type,
    required this.x,
    required this.y,
  });
}

/// TEXT/MTEXT 实体解析结果。
class _TextRec {
  final String id;
  final String kind;
  final String content;
  final bool isPhotoPrompt;
  final List<String> photos;
  final double x;
  final double y;
  const _TextRec({
    required this.id,
    required this.kind,
    required this.content,
    required this.isPhotoPrompt,
    required this.photos,
    required this.x,
    required this.y,
  });
}

/// 待 upsert 的要素 + 字段权威标记（DXF 未携带的字段权威标记为 false，
/// upsert 时不比较、不覆盖——§4.6）。
class _Incoming {
  final MapLabel label;
  final bool isVertex;
  final bool nameAuth;
  final bool typeAuth;
  final bool photosAuth;
  const _Incoming(
    this.label, {
    this.isVertex = false,
    this.nameAuth = false,
    this.typeAuth = false,
    this.photosAuth = false,
  });
}

class _DxfParsed {
  final List<_Incoming> incoming;
  final List<String> warnings;
  final double originLat;
  final double originLon;
  final List<String> missingVertexTracks;
  const _DxfParsed({
    required this.incoming,
    required this.warnings,
    required this.originLat,
    required this.originLon,
    required this.missingVertexTracks,
  });
}

/// DXF 解析结果（纯解析，不 upsert）。
class CadcraftDxfParseResult {
  final List<MapLabel> labels;
  final List<String> warnings;
  final double originLat;
  final double originLon;

  /// 缺 VERTICES XRECORD 的轨迹 gid（顶点已生成新 ID，§4.6）。
  final List<String> missingVertexTracks;
  const CadcraftDxfParseResult({
    required this.labels,
    required this.warnings,
    required this.originLat,
    required this.originLon,
    required this.missingVertexTracks,
  });
}
