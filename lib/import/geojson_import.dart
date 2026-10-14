import 'dart:convert';

import '../models/map_label.dart';

/// CadCraft 导出的同 schema GeoJSON → ovimap 标签（往返导入），规则见
/// `docs/cadcraft-link.md` §2 / §5.3 / §6（定稿 v1.0，与 CadCraft 侧文档字节一致）。
///
/// 校验（fail-closed，整个文件拒绝并报错）：
/// - 顶层不是 `FeatureCollection`；
/// - 缺 `ovimap_georef`，或 `projection != "OVIMAP_SPHERICAL_TM"`
///   （遇 `OVIMAP_ELLIPSOIDAL_TM` 同样拒绝，不得按球面公式误算），
///   或 `radius != 6378137` / `scale_factor != 1.0`（有值时校验）；
/// - `ovimap_meta.schema_version` 大版本 ≠ 1（如 `2.0`）；
/// - 任一坐标越界（经度 ±180 / 纬度 ±90），报错指明第一个越界要素；
/// - 同一文件内轨迹 `ovimap_id` 与标记/标签/照片的 `ovimap_id` 重合；
/// - 轨迹 `vertices` 长度 ≠ 坐标数；`timestamps` 为数组且长度 ≠ 坐标数。
///
/// 逐要素跳过并记入 warnings（不拒绝整个文件）：
/// - 同一 `ovimap_id` 在两侧的 `kind` 不一致（§6.1）；
/// - 未知 `kind` / 未知 Geometry 类型 / 缺 `ovimap_id` / 缺 geometry；
/// - `photos[]` 中含 `/` `\` `..` 的条目（丢弃该条目，§2.5.3）。
///
/// 同步语义（§6）：
/// - upsert 按 `ovimap_id`：不存在 → 新增；存在且内容变化 → 更新；
///   存在且内容相同 → 跳过（0 改动，幂等）；
/// - 删除默认关闭：仅 `ovimap_deletes` + `delete_mode == "sync"` 时生效；
/// - 冲突 MVP：工程级粒度，`exported_at ≤ 上次同步戳` 且内容不同 → 保留
///   ovimap 版本，冲突要素 id 进报告，CadCraft 改动不应用（需调用方传入
///   `lastSyncExportedAt`；不传则无法判定冲突，走正常 upsert）。
///
/// 坐标：GeoJSON 一律 WGS-84 `[lon, lat]`，第 3 个元素（高程）忽略；
/// 解析出的标签坐标可直接存入 `MapLabel`，不经过 GCJ-02。
class GeojsonLabelImporter {
  GeojsonLabelImporter._();

  /// §2.3 已知属性（其余 → passthrough 透传袋，§2.6）。
  static const _knownProps = {
    'ovimap_id',
    'name',
    'note',
    'kind',
    'type',
    'symbol',
    'created_at',
    'updated_at',
    'photos',
    'passthrough',
    'seq',
    'line_group',
    'distanceM',
    'distLabel',
    'segKind',
    'segCable',
    'slackM',
    'holes',
    'usedHoles',
    'splitterRatio',
    'topoParentId',
    'cableSpec',
    'cableCores',
    'reno',
    'closed',
    'vertices',
    'timestamps',
    'ovimap_type',
  };

  static const _knownKinds = {'marker', 'track', 'label', 'photo'};

  /// 解析（纯函数，不写盘）。整个文件级错误抛 [FormatException]。
  static GeojsonLabelParseResult parse(String text) {
    final warnings = <String>[];
    final decoded = jsonDecode(text);
    if (decoded is! Map<String, dynamic> ||
        decoded['type'] != 'FeatureCollection') {
      throw const FormatException('不是 GeoJSON FeatureCollection');
    }
    final doc = decoded;

    // ---- 地理参照（必填，投影名必须一致）----
    final georef = doc['ovimap_georef'];
    if (georef is! Map) {
      throw const FormatException('缺 ovimap_georef（地理参照必填）');
    }
    final projection = georef['projection']?.toString();
    if (projection != 'OVIMAP_SPHERICAL_TM') {
      throw FormatException(
          '不支持的投影：$projection（仅支持 OVIMAP_SPHERICAL_TM）');
    }
    final radius = (georef['radius'] as num?)?.toDouble();
    if (radius != null && radius != 6378137.0) {
      throw FormatException('不支持的球半径：$radius（仅支持 6378137）');
    }
    final scaleFactor = (georef['scale_factor'] as num?)?.toDouble();
    if (scaleFactor != null && scaleFactor != 1.0) {
      throw FormatException('不支持的比例因子：$scaleFactor（仅支持 1.0）');
    }

    // ---- 元数据（缺省按 1.0 / none 处理；大版本未知则拒绝）----
    final metaMap = doc['ovimap_meta'];
    final meta = ParsedMeta.fromJson(metaMap is Map ? metaMap : null);
    final deletesRaw = doc['ovimap_deletes'];
    final deletes = deletesRaw is List
        ? [for (final e in deletesRaw) e.toString()]
        : const <String>[];

    final featuresRaw = doc['features'];
    if (featuresRaw is! List) {
      throw const FormatException('GeoJSON 缺 features 数组');
    }

    // ---- 逐要素解析（先收全部，再做文件级校验）----
    final rawFeatures = <ParsedFeature>[];
    for (var fi = 0; fi < featuresRaw.length; fi++) {
      final f = featuresRaw[fi];
      if (f is! Map) {
        warnings.add('第 $fi 个要素不是对象，已跳过');
        continue;
      }
      final parsed = _parseFeature(
        f,
        index: fi,
        warnings: warnings,
        exporterIsCadcraft: meta.exporter == 'cadcraft',
      );
      if (parsed == null) continue;
      rawFeatures.add(parsed);
    }

    // ---- 文件级校验：轨迹 id 不得与标记/标签/照片 id 重合（§2.5.2，整文件拒绝）----
    // 注意：此校验必须在 kind 一致性去重之前做——同 id 不同 kind 的要素
    // （如轨迹 g1 与 id 为 g1 的标记）正是本条要拒绝的情形，不得先被去重吞掉。
    final pointIds = <String>{};
    final trackIds = <String>{};
    for (final f in rawFeatures) {
      if (f.kind == 'track') {
        trackIds.add(f.ovimapId);
      } else {
        pointIds.add(f.ovimapId);
      }
    }
    final collision = trackIds.intersection(pointIds);
    if (collision.isNotEmpty) {
      throw FormatException(
          '轨迹 id 与标记 id 重合，拒绝整个文件：${collision.join('、')}');
    }

    // ---- 同 id 去重（§6.1）：同 id 不同 kind → 拒绝后者（跳过并记入报告）；
    // 同 id 同 kind → 保留后者并告警。
    final features = <ParsedFeature>[];
    final seenKindById = <String, String>{};
    final seenIndexById = <String, int>{};
    for (final f in rawFeatures) {
      final prevKind = seenKindById[f.ovimapId];
      if (prevKind != null && prevKind != f.kind) {
        warnings.add(
            '要素 id ${f.ovimapId} 的 kind 与前文不一致'
            '（$prevKind vs ${f.kind}），已跳过该要素');
        continue;
      }
      final prevIdx = seenIndexById[f.ovimapId];
      if (prevIdx != null) {
        warnings.add('要素 id ${f.ovimapId} 重复出现，已保留后者');
        features[prevIdx] = f;
        continue;
      }
      seenKindById[f.ovimapId] = f.kind;
      seenIndexById[f.ovimapId] = features.length;
      features.add(f);
    }

    // 轨迹顶点 id 不得与独立点 id 重合（同 MapLabel.id 两处出现会互相覆盖，
    // 文档未强制拒绝，此处告警）。
    for (final f in features) {
      if (f.kind != 'track') continue;
      for (final v in f.labels) {
        if (pointIds.contains(v.id)) {
          warnings.add(
              '轨迹 ${f.ovimapId} 的顶点 id ${v.id} 与独立点 id 重合，'
              '导入后两者会互相覆盖');
          break;
        }
      }
    }

    return GeojsonLabelParseResult(
      labels: [for (final f in features) ...f.labels],
      features: features,
      meta: meta,
      deletes: deletes,
      warnings: warnings,
    );
  }

  /// Phase 2 实时同步：把一条或多条 GeoJSON Feature（服务端 `op` /
  /// `snapshot` 的 payload）按 §6 upsert 到现有标签。
  ///
  /// 实现 = 把 Feature 们包成最小合法文档后走 [importGeojson]（复用同一套
  /// 校验/upsert/报告逻辑，不另写转换分支）。`ovimap_georef` 只需投影名 /
  /// 半径通过校验——GeoJSON 坐标本身是 WGS-84，原点不参与换算。
  /// 不做冲突判定（Phase 2 冲突由服务端 Hub 在写入前裁决，§8）。
  static CadcraftImportOutcome importFeatures(
    List<Map<String, dynamic>> features, {
    required List<MapLabel> existing,
  }) {
    return importGeojson(
      jsonEncode({
        'type': 'FeatureCollection',
        'ovimap_georef': {
          'projection': 'OVIMAP_SPHERICAL_TM',
          'radius': 6378137.0,
          'scale_factor': 1.0,
        },
        'ovimap_meta': {
          'schema_version': '1.0',
          'exporter': 'cadcraft',
          'delete_mode': 'none',
        },
        'ovimap_deletes': [],
        'features': features,
      }),
      existing: existing,
    );
  }

  /// 高层入口：解析 + 冲突判定 + upsert + 删除，一次返回新标签列表与报告。
  ///
  /// [existing] 为当前工程标签（不被修改）；[lastSyncExportedAt] 为 ovimap
  /// 侧上次同步戳（ISO-8601 UTC），不传则不做冲突判定。
  static CadcraftImportOutcome importGeojson(
    String text, {
    required List<MapLabel> existing,
    String? lastSyncExportedAt,
  }) {
    final parsed = parse(text);
    final warnings = [...parsed.warnings];
    final conflicts = <String>[];

    // ---- 冲突判定（MVP 工程级粒度，§6.4）----
    var usable = parsed.features;
    final fileStamp = _tryParseTime(parsed.meta.exportedAt);
    final lastSync = _tryParseTime(lastSyncExportedAt);
    if (fileStamp != null && lastSync != null && !fileStamp.isAfter(lastSync)) {
      final byId = {for (final l in existing) l.id: l};
      final kept = <ParsedFeature>[];
      for (final f in parsed.features) {
        var differs = false;
        for (final l in f.labels) {
          final old = byId[l.id];
          if (old != null && !_sameLabel(old, l)) {
            differs = true;
            break;
          }
        }
        if (differs) {
          conflicts.add(f.ovimapId);
        } else {
          kept.add(f);
        }
      }
      usable = kept;
    }

    // ---- upsert（内容相同 → 跳过，幂等）----
    final incoming =
        [for (final f in usable) ...f.labels];
    final up = upsertInto(existing, incoming);

    // ---- 删除（默认关闭，仅 delete_mode == sync 时生效，§6.3）----
    var labels = up.labels;
    var deleted = 0;
    if (parsed.meta.deleteMode == 'sync' && parsed.deletes.isNotEmpty) {
      final before = labels.length;
      final delSet = parsed.deletes.toSet();
      labels = [for (final l in labels) if (!delSet.contains(l.id)) l];
      deleted = before - labels.length;
    } else if (parsed.deletes.isNotEmpty) {
      warnings.add(
          'ovimap_deletes 含 ${parsed.deletes.length} 个 id，但 delete_mode '
          '为 ${parsed.meta.deleteMode}（非 sync），删除已被忽略（默认不删）');
    }

    return CadcraftImportOutcome(
      labels: labels,
      report: CadcraftImportReport(
        added: up.added,
        updated: up.updated,
        skipped: up.skipped,
        deleted: deleted,
        conflicts: conflicts,
        missingPhotos: const [],
        warnings: warnings,
      ),
    );
  }

  /// 按 `ovimap_id` upsert（传入列表不被修改；内容相同 → 跳过）。
  static UpsertResult upsertInto(
    List<MapLabel> existing,
    List<MapLabel> incoming,
  ) {
    final merged = [for (final l in existing) l.clone()];
    final byId = {for (final l in merged) l.id: l};
    var added = 0, updated = 0, skipped = 0;
    for (final inc in incoming) {
      final hit = byId[inc.id];
      if (hit == null) {
        merged.add(inc.clone());
        byId[inc.id] = merged.last;
        added++;
      } else if (_sameLabel(hit, inc)) {
        skipped++;
      } else {
        _applyUpdate(hit, inc);
        updated++;
      }
    }
    return UpsertResult(
      labels: merged,
      added: added,
      updated: updated,
      skipped: skipped,
      deleted: 0,
    );
  }

  // ---- 要素解析 ----

  static ParsedFeature? _parseFeature(
    Map f, {
    required int index,
    required List<String> warnings,
    required bool exporterIsCadcraft,
  }) {
    final propsRaw = f['properties'];
    final props = propsRaw is Map
        ? propsRaw.map((k, v) => MapEntry(k.toString(), v))
        : <String, dynamic>{};
    final ovimapId = props['ovimap_id']?.toString();
    if (ovimapId == null || ovimapId.isEmpty) {
      warnings.add('第 $index 个要素缺 ovimap_id（同步主键必填），已跳过');
      return null;
    }
    final kind = props['kind']?.toString() ?? '';
    if (!_knownKinds.contains(kind)) {
      warnings.add('第 $index 个要素 kind 未知（$kind），已跳过');
      return null;
    }
    final geom = f['geometry'];
    if (geom == null || geom is! Map) {
      warnings.add('第 $index 个要素无 geometry，已跳过');
      return null;
    }
    final geomType = geom['type']?.toString() ?? '';
    final coords = geom['coordinates'];

    switch (geomType) {
      case 'Point':
        {
          if (kind == 'track') {
            warnings.add('第 $index 个要素 kind=track 但几何为 Point，已跳过');
            return null;
          }
          final ll = _coordToLatLon(coords, index, warnings);
          if (ll == null) return null;
          return ParsedFeature(
            ovimapId: ovimapId,
            kind: kind,
            labels: [
              _pointLabel(
                props,
                ovimapId: ovimapId,
                kind: kind,
                lat: ll[0],
                lon: ll[1],
                exporterIsCadcraft: exporterIsCadcraft,
                warnings: warnings,
              ),
            ],
          );
        }
      case 'LineString':
        {
          if (kind != 'track') {
            warnings.add('第 $index 个要素几何为 LineString 但 kind=$kind，已跳过');
            return null;
          }
          return _parseTrack(
            props,
            coords: coords,
            ovimapId: ovimapId,
            index: index,
            warnings: warnings,
            exporterIsCadcraft: exporterIsCadcraft,
          );
        }
      default:
        warnings.add('第 $index 个要素 Geometry 类型 $geomType 不在联动 Schema 内，已跳过');
        return null;
    }
  }

  /// 轨迹 Feature → 链点（lineGroupId = ovimap_id）。
  static ParsedFeature? _parseTrack(
    Map<String, dynamic> props, {
    required dynamic coords,
    required String ovimapId,
    required int index,
    required List<String> warnings,
    required bool exporterIsCadcraft,
  }) {
    if (coords is! List) {
      warnings.add('第 $index 个轨迹坐标不是数组，已跳过');
      return null;
    }
    final verticesRaw = props['vertices'];
    final vertices =
        verticesRaw is List ? verticesRaw : const <dynamic>[];
    if (verticesRaw != null && vertices.length != coords.length) {
      throw FormatException(
          '第 $index 个轨迹 vertices 长度（${vertices.length}）≠ 坐标数（${coords.length}），拒绝整个文件');
    }
    final timestampsRaw = props['timestamps'];
    if (timestampsRaw != null &&
        timestampsRaw is List &&
        timestampsRaw.length != coords.length) {
      throw FormatException(
          '第 $index 个轨迹 timestamps 长度（${timestampsRaw.length}）'
          '≠ 坐标数（${coords.length}），拒绝整个文件');
    }
    if (timestampsRaw != null && timestampsRaw is! List) {
      throw FormatException('第 $index 个轨迹 timestamps 必须为 null 或数组，拒绝整个文件');
    }

    final closed = props['closed'] == true;
    final groupId = props['line_group']?.toString();
    if (groupId != null && groupId != ovimapId) {
      warnings.add(
          '第 $index 个轨迹 line_group（$groupId）与 ovimap_id（$ovimapId）'
          '不一致，已按 ovimap_id 归组');
    }

    // 闭合链首尾重复点：去掉尾点（与首点重复），避免链尾多一个重合点。
    var pts = coords;
    var verts = vertices;
    if (closed && pts.length >= 2) {
      final first = pts.first, last = pts.last;
      if (first is List &&
          last is List &&
          first.length >= 2 &&
          last.length >= 2 &&
          first[0] == last[0] &&
          first[1] == last[1]) {
        pts = pts.sublist(0, pts.length - 1);
        if (verts.isNotEmpty) verts = verts.sublist(0, verts.length - 1);
      }
    }

    final labels = <MapLabel>[];
    for (var i = 0; i < pts.length; i++) {
      final ll = _coordToLatLon(pts[i], index, warnings);
      if (ll == null) {
        warnings.add('第 $index 个轨迹第 $i 点坐标非法，已跳过该点');
        continue;
      }
      final vRaw = i < verts.length ? verts[i] : null;
      final v = vRaw is Map
          ? vRaw.map((k, e) => MapEntry(k.toString(), e))
          : <String, dynamic>{};
      final vertexId = v['ovimap_id']?.toString();
      if (vertexId == null || vertexId.isEmpty) {
        warnings.add('第 $index 个轨迹第 $i 顶点缺 ovimap_id，已为其生成新 ID');
      }
      labels.add(_vertexLabel(
        v,
        id: (vertexId != null && vertexId.isNotEmpty) ? vertexId : null,
        lat: ll[0],
        lon: ll[1],
        seq: i + 1,
        lineGroupId: ovimapId,
        closedArea: closed && i == 0,
        exporterIsCadcraft: exporterIsCadcraft,
        warnings: warnings,
      ));
    }
    if (labels.isEmpty) {
      warnings.add('第 $index 个轨迹无有效顶点，已跳过');
      return null;
    }
    return ParsedFeature(ovimapId: ovimapId, kind: 'track', labels: labels);
  }

  /// 单点要素 → MapLabel。
  static MapLabel _pointLabel(
    Map<String, dynamic> props, {
    required String ovimapId,
    required String kind,
    required double lat,
    required double lon,
    required bool exporterIsCadcraft,
    required List<String> warnings,
  }) {
    // kind=photo：typeId 取 ovimap_type（若有）否则 'text'（§2.5.3）。
    final typeId = kind == 'photo'
        ? (props['ovimap_type']?.toString() ?? 'text')
        : (props['type']?.toString() ?? 'pipe');
    final label = MapLabel(
      id: ovimapId,
      typeId: typeId,
      seq: (props['seq'] as num?)?.toInt() ?? 1,
      lat: lat,
      lon: lon,
      note: props['note']?.toString() ?? '',
      name: props['name']?.toString() ?? '',
      photoPaths: _photosOf(props, warnings),
      extra: _extraOf(
        props,
        kind: kind,
        exporterIsCadcraft: exporterIsCadcraft,
      ),
    );
    _applyBusinessFields(label, props);
    return label;
  }

  /// 轨迹顶点 → MapLabel（业务字段来自 vertices[i]）。
  static MapLabel _vertexLabel(
    Map<String, dynamic> v, {
    required String? id,
    required double lat,
    required double lon,
    required int seq,
    required String lineGroupId,
    required bool closedArea,
    required bool exporterIsCadcraft,
    required List<String> warnings,
  }) {
    final label = MapLabel(
      id: id,
      typeId: v['type']?.toString() ?? 'track',
      seq: (v['seq'] as num?)?.toInt() ?? seq,
      lat: lat,
      lon: lon,
      note: v['note']?.toString() ?? '',
      name: v['name']?.toString() ?? '',
      lineGroupId: lineGroupId,
      closedArea: closedArea,
      photoPaths: _photosOf(v, warnings),
      extra: _extraOf(
        v,
        kind: null,
        exporterIsCadcraft: exporterIsCadcraft,
      ),
    );
    _applyBusinessFields(label, v);
    return label;
  }

  /// 业务字段（§2.3.2）读入 MapLabel。
  static void _applyBusinessFields(
      MapLabel l, Map<String, dynamic> props) {
    final dist = (props['distanceM'] as num?)?.toDouble();
    if (dist != null) l.distanceM = dist;
    l.distLabel = props['distLabel']?.toString() ?? l.distLabel;
    l.segKind = (props['segKind'] as num?)?.toInt() ?? l.segKind;
    l.segCable = props['segCable']?.toString() ?? l.segCable;
    l.slackM = (props['slackM'] as num?)?.toDouble() ?? l.slackM;
    l.holes = (props['holes'] as num?)?.toInt() ?? l.holes;
    l.usedHoles = (props['usedHoles'] as num?)?.toInt() ?? l.usedHoles;
    l.splitterRatio =
        props['splitterRatio']?.toString() ?? l.splitterRatio;
    l.topoParentId =
        props['topoParentId']?.toString() ?? l.topoParentId;
    l.cableSpec = props['cableSpec']?.toString() ?? l.cableSpec;
    l.cableCores = (props['cableCores'] as num?)?.toInt() ?? l.cableCores;
    l.reno = (props['reno'] as num?)?.toInt() ?? l.reno;
  }

  /// `photos[]`：仅 basename；含 `/` `\` `..` 的条目丢弃并告警（§2.5.3）。
  static List<String> _photosOf(
      Map<String, dynamic> props, List<String> warnings) {
    final out = <String>[];
    final list = props['photos'];
    if (list is! List) return out;
    for (final e in list) {
      final f = e?.toString() ?? '';
      if (f.isEmpty) continue;
      if (f.contains('/') || f.contains('\\') || f.contains('..')) {
        warnings.add('非法照片条目已丢弃：$f（photos[] 只允许 basename）');
        continue;
      }
      if (!out.contains(f)) out.add(f);
    }
    return out;
  }

  /// 构造 `extra['ovimap_link']`：透传袋 + CadCraft 原生要素的时间 + photo kind。
  ///
  /// - 未知属性 → `passthrough`（§2.6）；`passthrough` 键本身的内容合并进袋；
  /// - `created_at` / `updated_at` 仅当 exporter 为 cadcraft 时保存
  ///   （ovimap 原生要素的时间取工程级，不在此保存，§2.7）；
  /// - `kind == 'photo'` 时记录 `kind: 'photo'`（往返不丢 kind，§2.5.3）。
  static Map<String, dynamic>? _extraOf(
    Map<String, dynamic> props, {
    required String? kind,
    required bool exporterIsCadcraft,
  }) {
    final link = <String, dynamic>{};
    final passthrough = <String, dynamic>{};
    for (final e in props.entries) {
      if (!_knownProps.contains(e.key)) {
        passthrough[e.key] = e.value;
      }
    }
    final bag = props['passthrough'];
    if (bag is Map) {
      for (final e in bag.entries) {
        passthrough[e.key.toString()] = e.value;
      }
    }
    if (passthrough.isNotEmpty) link['passthrough'] = passthrough;
    if (exporterIsCadcraft) {
      link['cadcraft_native'] = true;
      final created = props['created_at']?.toString();
      if (created != null) link['created_at'] = created;
      final updated = props['updated_at']?.toString();
      if (updated != null) link['updated_at'] = updated;
    }
    if (kind == 'photo') link['kind'] = 'photo';
    if (link.isEmpty) return null;
    return {
      'ovimap_link': link,
    };
  }

  /// 单个坐标对 `[lon, lat]` → `[lat, lon]`；第 3 元素（高程）忽略。
  /// 越界 → 抛 FormatException（拒绝整个文件，§2.1）。
  static List<double>? _coordToLatLon(
      dynamic c, int index, List<String> warnings) {
    if (c is! List || c.length < 2) {
      warnings.add('第 $index 个要素坐标不是 [lon, lat]，已跳过该点');
      return null;
    }
    final lon = (c[0] as num?)?.toDouble();
    final lat = (c[1] as num?)?.toDouble();
    if (lon == null || lat == null) {
      warnings.add('第 $index 个要素坐标非数值，已跳过该点');
      return null;
    }
    if (lon < -180 || lon > 180 || lat < -90 || lat > 90) {
      throw FormatException(
          '第 $index 个要素坐标越界（lon=$lon, lat=$lat），拒绝整个文件');
    }
    return [lat, lon];
  }

  // ---- upsert 比较与更新 ----

  /// 内容是否相同（用于“跳过”判定；忽略 extra 中除 ovimap_link 外的业务袋，
  /// 如勘察表单 survey——导入文件不携带 survey，不得因它判定为变化，
  /// 也不得用导入值覆盖它）。
  static bool _sameLabel(MapLabel a, MapLabel b) {
    if (a.typeId != b.typeId ||
        a.seq != b.seq ||
        a.lat != b.lat ||
        a.lon != b.lon ||
        a.note != b.note ||
        a.name != b.name ||
        a.lineGroupId != b.lineGroupId ||
        a.closedArea != b.closedArea ||
        a.distanceM != b.distanceM ||
        a.distLabel != b.distLabel ||
        a.segKind != b.segKind ||
        a.segCable != b.segCable ||
        a.slackM != b.slackM ||
        a.holes != b.holes ||
        a.usedHoles != b.usedHoles ||
        a.splitterRatio != b.splitterRatio ||
        a.topoParentId != b.topoParentId ||
        a.cableSpec != b.cableSpec ||
        a.cableCores != b.cableCores ||
        a.reno != b.reno ||
        !_listEq(a.photoPaths, b.photoPaths)) {
      return false;
    }
    final la = _linkOf(a);
    final lb = _linkOf(b);
    return jsonEncode(_canonical(la)) == jsonEncode(_canonical(lb));
  }

  static bool _listEq(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// `extra['ovimap_link']`（空袋归一化为 null，避免空袋反复触发“更新”）。
  static Map<String, dynamic>? _linkOf(MapLabel l) {
    final link = l.extra?['ovimap_link'];
    if (link is! Map || link.isEmpty) return null;
    return Map<String, dynamic>.from(link);
  }

  static Object? _canonical(Object? v) {
    if (v is Map) {
      final keys = v.keys.map((k) => k.toString()).toList()..sort();
      return {for (final k in keys) k: _canonical(v[k])};
    }
    if (v is List) return [for (final e in v) _canonical(e)];
    return v;
  }

  /// 更新字段（ID 不变；extra 合并——仅替换 `ovimap_link`，
  /// 其余业务袋如 survey 原样保留，绝不被导入值覆盖）。
  static void _applyUpdate(MapLabel target, MapLabel src) {
    target.typeId = src.typeId;
    target.seq = src.seq;
    target.lat = src.lat;
    target.lon = src.lon;
    target.note = src.note;
    target.name = src.name;
    target.lineGroupId = src.lineGroupId;
    target.closedArea = src.closedArea;
    target.distanceM = src.distanceM;
    target.distLabel = src.distLabel;
    target.segKind = src.segKind;
    target.segCable = src.segCable;
    target.slackM = src.slackM;
    target.holes = src.holes;
    target.usedHoles = src.usedHoles;
    target.splitterRatio = src.splitterRatio;
    target.topoParentId = src.topoParentId;
    target.cableSpec = src.cableSpec;
    target.cableCores = src.cableCores;
    target.reno = src.reno;
    target.photoPaths = List<String>.from(src.photoPaths);
    final srcLink = _linkOf(src);
    if (srcLink != null) {
      final merged = Map<String, dynamic>.from(target.extra ?? {});
      merged['ovimap_link'] = srcLink;
      target.extra = merged;
    }
  }

  static DateTime? _tryParseTime(String? s) {
    if (s == null || s.isEmpty) return null;
    return DateTime.tryParse(s);
  }
}

/// 解析出的单个要素（冲突判定以要素为粒度）。
class ParsedFeature {
  final String ovimapId;
  final String kind;
  final List<MapLabel> labels;
  const ParsedFeature({
    required this.ovimapId,
    required this.kind,
    required this.labels,
  });
}

/// 顶层 `ovimap_meta`（缺省：schema 1.0 / exporter '' / delete_mode none）。
class ParsedMeta {
  final String schemaVersion;
  final String exporter;
  final String? exportedAt;
  final String sourceCollectionId;
  final String sourceCollectionName;
  final String deleteMode;
  const ParsedMeta({
    required this.schemaVersion,
    required this.exporter,
    required this.exportedAt,
    required this.sourceCollectionId,
    required this.sourceCollectionName,
    required this.deleteMode,
  });

  factory ParsedMeta.fromJson(Map? m) {
    final version = m?['schema_version']?.toString() ?? '1.0';
    final major = int.tryParse(version.split('.').first);
    if (major != null && major != 1) {
      throw FormatException(
          '未知的大版本 schema_version=$version，请升级 ovimap 后重试');
    }
    return ParsedMeta(
      schemaVersion: version,
      exporter: m?['exporter']?.toString() ?? '',
      exportedAt: m?['exported_at']?.toString(),
      sourceCollectionId: m?['source_collection_id']?.toString() ?? '',
      sourceCollectionName: m?['source_collection_name']?.toString() ?? '',
      deleteMode: m?['delete_mode']?.toString() ?? 'none',
    );
  }
}

/// GeoJSON 解析结果。
class GeojsonLabelParseResult {
  final List<MapLabel> labels;
  final List<ParsedFeature> features;
  final ParsedMeta meta;
  final List<String> deletes;
  final List<String> warnings;
  const GeojsonLabelParseResult({
    required this.labels,
    required this.features,
    required this.meta,
    required this.deletes,
    this.warnings = const [],
  });
}

/// 导入报告（§10.3 同形：added/updated/skipped/conflicts/missingPhotos/warnings）。
class CadcraftImportReport {
  final int added;
  final int updated;
  final int skipped;
  final int deleted;
  final List<String> conflicts;
  final List<String> missingPhotos;
  final List<String> warnings;
  const CadcraftImportReport({
    required this.added,
    required this.updated,
    required this.skipped,
    required this.deleted,
    required this.conflicts,
    required this.missingPhotos,
    required this.warnings,
  });
}

/// 高层导入结果：新标签列表 + 报告。
class CadcraftImportOutcome {
  final List<MapLabel> labels;
  final CadcraftImportReport report;
  const CadcraftImportOutcome({required this.labels, required this.report});
}

/// upsert 统计。
class UpsertResult {
  final List<MapLabel> labels;
  final int added;
  final int updated;
  final int skipped;
  final int deleted;
  const UpsertResult({
    required this.labels,
    required this.added,
    required this.updated,
    required this.skipped,
    required this.deleted,
  });
}

