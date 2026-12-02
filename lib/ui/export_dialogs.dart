// 导出对话框（自 dialogs.dart 拆出）：导出中心入口、DXF 选项与范围。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../export/basemap.dart';
import '../export/building_fallback.dart';
import '../export/cadcraft_send.dart';
import '../export/csv.dart';
import '../export/dxf.dart';
import '../export/dxf_version.dart';
import '../export/kml.dart';
import '../export/local_basemap.dart';
import '../export/overpass.dart';
import '../export/topo_png.dart';
import '../models/fiber_link.dart';
import '../models/map_label.dart';
import '../state/app_state.dart';
import 'design_tokens.dart';
import 'dialogs.dart';

// ================= 导出 =================

Future<void> showExportDialog(BuildContext context, List<MapLabel> labels,
    String name,
    {String segPrefix = '',
    List<FiberLink> fiberLinks = const [],
    // P1-1：数据源来源条——调用方如实传入（当前草稿/收藏工程/拓扑连线集合），
    // 空=未知来源，不渲染来源条。
    String source = ''}) async {
  if (labels.isEmpty) {
    toast(context, '没有可导出的数据');
    return;
  }

  await showDarkDialog(
    context,
    title: '导出成果',
    content: StatefulBuilder(
      builder: (ctx, setSt) => SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (source.isNotEmpty)
              _exportSourceBar(name, labels.length, source),
            _exportTile('📐 DXF 路由图（CAD 可直接打开）', () async {
              Navigator.pop(context);
              await showDxfOptions(context, labels, name,
                  segPrefix: segPrefix, fiberLinks: fiberLinks, source: source);
            }),
            _exportTile('🌍 KML（谷歌地球 / 奥维）', () async {
              Navigator.pop(context);
              try {
                final f = await KmlExporter.export(name, labels);
                if (context.mounted) shareFile(context, f);
              } catch (e) {
                if (context.mounted) toast(context, '导出失败：$e');
              }
            }),
            _exportTile('📤 发送到 CadCraft（GeoJSON + 带地理参照 DXF）', () async {
              Navigator.pop(context);
              try {
                final r = await CadcraftSend.generate(
                    name: name, labels: labels);
                if (!context.mounted) return;
                if (r.warnings.isNotEmpty) {
                  toast(context, 'DXF 警告：${r.warnings.join('；')}');
                }
                await shareFile(context, r.geojsonFile);
                if (context.mounted) await shareFile(context, r.dxfFile);
              } catch (e) {
                if (context.mounted) toast(context, '导出失败：$e');
              }
            }),
            _exportTile('📋 杆点坐标 CSV（Excel）', () async {
              Navigator.pop(context);
              try {
                final f = await CsvExporter.exportPoles(name, labels);
                if (context.mounted) shareFile(context, f);
              } catch (e) {
                if (context.mounted) toast(context, '导出失败：$e');
              }
            }),
            _exportTile('🔌 芯线占用表 CSV（含校验）', () async {
              Navigator.pop(context);
              try {
                final (f, warns) =
                    await CsvExporter.exportCoreTable(name, labels);
                if (context.mounted) {
                  toast(context,
                      warns > 0 ? '导出完成，发现 $warns 条告警' : '导出完成，校验全部通过');
                  shareFile(context, f);
                }
              } catch (e) {
                if (context.mounted) toast(context, '$e');
              }
            }),
            _exportTile('🖼 配线拓扑图 PNG', () async {
              Navigator.pop(context);
              try {
                final f = await TopoPngExporter.render(labels, name, 1400);
                if (context.mounted) shareFile(context, f);
              } catch (e) {
                if (context.mounted) toast(context, '$e');
              }
            }),
            _exportTile('📊 材料统计表 CSV（分类数量/分段长度/盘留）', () async {
              Navigator.pop(context);
              try {
                final f = await CsvExporter.exportMaterialStats(name, labels);
                if (context.mounted) shareFile(context, f);
              } catch (e) {
                if (context.mounted) toast(context, '$e');
              }
            }),
            _exportTile('🧾 工程量清单 CSV（451 号文口径）', () async {
              Navigator.pop(context);
              try {
                final f = await CsvExporter.exportBoq(name, labels);
                if (context.mounted) shareFile(context, f);
              } catch (e) {
                if (context.mounted) toast(context, '$e');
              }
            }),
          ],
        ),
      ),
    ),
    actions: [darkTextBtn('关闭', () => Navigator.pop(context), color: kTextSub)],
  );
}

/// P1-1：导出对话框顶部来源条——"导出对象：XXX（N 个点）· 来源：…"
/// `source` 由调用方按实际数据源如实传入（当前草稿/收藏工程/拓扑连线集合），不硬编码。
Widget _exportSourceBar(String name, int count, String source) => Container(
      width: double.maxFinite,
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: TokC.field,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        '导出对象：$name（$count 个点）· 来源：$source',
        style: const TextStyle(color: kTextSub, fontSize: 12),
      ),
    );

Widget _exportTile(String title, VoidCallback onTap) => InkWell(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 11),
        margin: const EdgeInsets.only(bottom: 4),
        decoration: BoxDecoration(
          color: TokC.field,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(children: [
          Expanded(
              child: Text(title,
                  style: const TextStyle(color: kTextMain, fontSize: 13))),
          const Icon(Icons.chevron_right, color: kTextSub, size: 18),
        ]),
      ),
    );

/// P1-4：配线图数据源标注——与 lib/export/dxf.dart 的生效口径一致。
///
/// - 人工连线：fiberLinks 非空（人工光缆拓扑编辑器建的连线）；
/// - ODN 拓扑：任一点 topoParentId 非空（dxf.dart `hasTopo` 同口径）；
/// - 两者同时存在：导出以人工连线为准，ODN 拓扑被忽略（dxf.dart：fiberLinks
///   非空时不再从 ODN 合成）。此处只做 UI 展示，优先级逻辑不动。
({bool manual, bool odn}) _wiringSources(
    List<MapLabel> labels, List<FiberLink> fiberLinks) {
  final manual = fiberLinks.isNotEmpty;
  var odn = false;
  for (final l in labels) {
    if (l.topoParentId.isNotEmpty) {
      odn = true;
      break;
    }
  }
  return (manual: manual, odn: odn);
}

Future<void> showDxfOptions(BuildContext context, List<MapLabel> labels,
    String name,
    {String segPrefix = '',
    List<FiberLink> fiberLinks = const [],
    // P1-1：与 showExportDialog 同口径的来源条（DXF 选项是第二层对话框，同样要写清来源）。
    String source = ''}) async {
  // P1-4：配线图数据源判定（人工 / ODN）。
  final wiringSrc = _wiringSources(labels, fiberLinks);
  // 选项记忆：下次导出默认沿用上次勾选
  final prefs = await SharedPreferences.getInstance();
  bool opt(String k, bool def) => prefs.getBool(k) ?? def;
  var symbols = opt('dxfSymbols', true);
  var surroundings = opt('dxfSurroundings', true);
  var stakes = opt('dxfStakes', true);
  var legend = opt('dxfLegend', true);
  var redline = opt('dxfRedline', false);
  // —— 本次新增 ——
  // 默认 **R12**（已用 ezdxf 严格打开验证；最广兼容）。R2000 可选且同样结构合法。
  var version = (prefs.getString('dxfVersion') ?? 'r12') == 'r2000'
      ? DxfVersion.r2000
      : DxfVersion.r12;
  var layerRoads = opt('dxfLayerRoads', true);
  var layerBldOutline = opt('dxfLayerBldOutline', true);
  var layerBldFill = opt('dxfLayerBldFill', false); // 建筑填充默认关
  var minorRoadNames = opt('dxfMinorRoadNames', false); // 小路也标路名默认关
  var layerPlaces = opt('dxfLayerPlaces', true);
  var tdtFallback = opt('dxfTdtFallback', true);
  var useOnlineBuildings = opt('dxfOnlineBuildings', true); // 在线建筑抓取默认开
  var useBuildingFallback = opt('dxfBuildingFallback', true); // 建筑兜底包默认开
  var refreshBasemap = false;
  // 本地开源矢量底图（离线）：一次导入、项目级长期复用。
  final localStore = await LocalBasemapStore.open();
  var hasLocal = localStore.exists();
  BasemapData? localBm = hasLocal ? await localStore.load() : null;
  if (localBm == null) hasLocal = false;
  final localMeta = localStore.meta();
  var useLocal = hasLocal && opt('dxfUseLocal', true);
  // 建筑兜底包（离线）：OSM 建筑为空/过少时自动按范围补建筑轮廓。
  // 后台更新：App 启动后自动检查 manifest，有新版悄悄下载替换；
  // 这里只负责展示版本与手动"检查更新"。
  final fallbackStore = await FallbackStore.open();
  var fallbackMeta = fallbackStore.meta();
  var fallbackDownloading = false;
  var fallbackProgress = '';
  var fallbackError = '';
  // 底图外扩范围：预设档位 + 自定义。
  // 自定义值直接恢复（不再强制回落到默认档）；不在预设档位里时
  // UI 显示为「自定义(xxx)」并选中。
  const rangeOptions = <double>[30, 50, 100, 200, 300, 500, 880];
  // 默认 **沿线 50m**（线路设计口径：用户明确"轨迹附近 50 米就好"）。
  // 原默认 880m → 100m → 现在 50m；用户手选过的值仍按记忆走。
  var rangeM = prefs.getDouble('dxfRangeM') ?? 50;
  final corridorCtl =
      TextEditingController(text: prefs.getString('dxfCorridor') ?? '0');

  // —— 搜索/兜底 key（导出与"底图检测"共用同一份，口径一致）——
  // 天地图 key：用户自定义优先，未配置则用内置兜底（单一来源）
  final userKey = prefs.getString(AppState.prefTdtKey)?.trim() ?? '';
  final tdtKey = userKey.isEmpty ? AppState.builtinTdtKey : userKey;
  // 高德 key：用户自定义优先，未配置则用内置兜底（开箱即用，搜索/地名兜底优选高德）
  final userAmapKey = prefs.getString(AppState.prefAmapKey)?.trim() ?? '';
  final amapKey = userAmapKey.isEmpty ? AppState.builtinAmapKey : userAmapKey;
  // Overpass 端点（底图数据源）：用户自定义优先、内置兜底；留空=全走内置境外镜像
  final overpassEndpoints =
      prefs.getString(AppState.prefOverpassEndpoints)?.trim() ?? '';
  // 高德/天地图检索 POI 实测为 GCJ-02；按用户设置决定是否纠偏（默认开）
  final convertGcj =
      prefs.getString(AppState.prefTdtCoordSys) != AppState.tdtCoordWgs84;

  // —— 导出前"底图抓到了什么"（R1-3）——
  // 用户反馈"导出来没东西却不知道为什么"：这里在**导出前**把三数据集的
  // 抓取结果（含失败原因）直接摊开，并提供「重试抓取」入口。
  BasemapFetchReport? probeReport;
  String probeError = '';
  bool probing = false;
  bool probeStarted = false;
  bool dialogOpen = true;

  Future<void> runProbe(
      {required bool refresh, required StateSetter refreshUi}) async {
    if (probing) return;
    probing = true;
    probeError = '';
    refreshUi(() {});
    try {
      final data = await BasemapFetcher.fetchFor(
        labels,
        rangeM: rangeM,
        tdtKey: tdtKey,
        amapKey: amapKey,
        overpassEndpoints: overpassEndpoints,
        useTdt: tdtFallback,
        convertGcj: convertGcj,
        refresh: refresh,
        // 检测必须与导出用同一套开关，否则显示的项数与实际导出不一致
        // （2026-10-05 bug：未传参导致兜底包开关被忽略，检测显示 74 项、导出 0 项）
        useOnlineBuildings: useOnlineBuildings,
        useBuildingFallback: useBuildingFallback,
      );
      probeReport = data.report;
    } catch (e) {
      probeError = '$e';
    }
    probing = false;
    if (dialogOpen) refreshUi(() {});
  }

  /// 底图抓取结果卡片（导出前可见 + 重试入口）。
  Widget probeCard(StateSetter refreshUi) {
    const small = TextStyle(color: kTextSub, fontSize: 11);
    final children = <Widget>[];
    if (probing) {
      children.add(const Row(children: [
        SizedBox(
            width: 12,
            height: 12,
            child: CircularProgressIndicator(strokeWidth: 2)),
        SizedBox(width: 8),
        Text('正在抓取底图…', style: small),
      ]));
    } else if (probeError.isNotEmpty) {
      children.add(Text('底图检测失败：$probeError',
          style: const TextStyle(color: Color(0xFFFF8A80), fontSize: 11)));
    } else if (probeReport != null) {
      final rep = probeReport!;
      final bad = !rep.hasVector;
      children.add(Text(
        '底图：${rep.summaryLine}',
        style: TextStyle(
            color: bad ? const Color(0xFFFF8A80) : kGreen, fontSize: 11.5),
      ));
      for (final s in rep.statusLines()) {
        children.add(Padding(
            padding: const EdgeInsets.only(top: 2), child: Text('· $s', style: small)));
      }
      if (bad) {
        children.add(Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Text(
            rep.anyEmptyAnswer
                ? '数据源返回空（疑似底图镜像故障，不是您的范围问题）：'
                    '请点「重试抓取（忽略缓存）」换镜像再取一次。'
                : '道路与建筑均为空：本次导出不会有矢量底图。'
                    '如需地形/建筑请放大范围或改用「导入 GeoJSON 底图」。',
            style: const TextStyle(color: Color(0xFFFF8A80), fontSize: 11),
          ),
        ));
      }
    } else {
      children.add(const Text('底图：未检测（点「检测底图」先看抓取结果再导出）',
          style: small));
    }
    children.add(const SizedBox(height: 2));
    children.add(Row(children: [
      TextButton(
        onPressed: probing
            ? null
            : () => runProbe(refresh: false, refreshUi: refreshUi),
        child: const Text('检测底图',
            style: TextStyle(color: kAccent, fontSize: 12.5)),
      ),
      TextButton(
        onPressed:
            probing ? null : () => runProbe(refresh: true, refreshUi: refreshUi),
        child: const Text('重试抓取（忽略缓存）',
            style: TextStyle(color: kAccent, fontSize: 12.5)),
      ),
    ]));
    return Align(
      alignment: Alignment.centerLeft,
      child: Padding(
        padding: const EdgeInsets.only(left: 16, top: 2, bottom: 2),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: children,
        ),
      ),
    );
  }

  Widget subOption(String title, bool value, ValueChanged<bool> onChanged) =>
      CheckboxListTile(
        dense: true,
        contentPadding: const EdgeInsets.only(left: 16),
        title: Text(title,
            style: const TextStyle(color: kTextMain, fontSize: 12.5)),
        value: value,
        activeColor: kAccent,
        onChanged: (v) => onChanged(v ?? false),
      );

  await showDarkDialog(
    context,
    title: 'DXF 导出选项',
    content: StatefulBuilder(
      builder: (ctx, setSt) {
        // 打开即自动检测一次（缓存命中几乎瞬时，未命中也不阻塞导出操作）。
        if (surroundings && !probeStarted) {
          probeStarted = true;
          Future<void>.microtask(
              () => runProbe(refresh: false, refreshUi: setSt));
        }
        return SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
          // P1-1：DXF 选项顶部同样写清"导出谁"。
          if (source.isNotEmpty) _exportSourceBar(name, labels.length, source),
          CheckboxListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('输出符号块（杆/井/箱按图例）',
                style: TextStyle(color: kTextMain, fontSize: 13)),
            value: symbols,
            activeColor: kAccent,
            onChanged: (v) => setSt(() => symbols = v ?? true),
          ),
          CheckboxListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('杆路里程桩号（K0+000，竣工核对快）',
                style: TextStyle(color: kTextMain, fontSize: 13)),
            value: stakes,
            activeColor: kAccent,
            onChanged: (v) => setSt(() => stakes = v ?? true),
          ),
          CheckboxListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('图例栏自动生成（图框内左下角）',
                style: TextStyle(color: kTextMain, fontSize: 13)),
            value: legend,
            activeColor: kAccent,
            onChanged: (v) => setSt(() => legend = v ?? true),
          ),
          CheckboxListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('竣工图红色描边（杆路/管廊红色）',
                style: TextStyle(color: kTextMain, fontSize: 13)),
            value: redline,
            activeColor: kAccent,
            onChanged: (v) => setSt(() => redline = v ?? false),
          ),
          // P1-4：配线图数据来源标注（人工连线 / ODN 拓扑 / 无）；两者冲突时警告。
          Padding(
            padding: const EdgeInsets.only(bottom: 2),
            child: Text(
              '配线图数据来源：'
              '${wiringSrc.manual && wiringSrc.odn ? '人工连线 + ODN 拓扑' : wiringSrc.manual ? '人工连线' : wiringSrc.odn ? 'ODN 拓扑' : '无（不绘制配线图）'}',
              style: const TextStyle(color: kTextSub, fontSize: 12),
            ),
          ),
          if (wiringSrc.manual && wiringSrc.odn)
            const Padding(
              padding: EdgeInsets.only(bottom: 4),
              child: Text('⚠ 人工连线与 ODN 拓扑同时存在，导出以人工连线为准，ODN 拓扑连线将被忽略。',
                  style: TextStyle(color: TokC.warn, fontSize: 11.5)),
            ),
          CheckboxListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('管廊双线（输入走廊宽度米，0=单中心线）',
                style: TextStyle(color: kTextMain, fontSize: 13)),
            value: (double.tryParse(corridorCtl.text.trim()) ?? 0) > 0,
            activeColor: kAccent,
            onChanged: (v) => setSt(
                () => corridorCtl.text = v == true ? '2' : '0'),
          ),
          TextField(
              controller: corridorCtl,
              keyboardType:
                  const TextInputType.numberWithOptions(decimal: true),
              style: const TextStyle(color: kTextMain, fontSize: 14),
              decoration: dec('走廊宽度（米），如 2')),
          const Divider(color: TokC.divider),
          // —————— DXF 版本 ——————
          CheckboxListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('R2000 专业格式（图层线宽/真彩/建筑填充 HATCH；默认 R12 最广兼容）',
                style: TextStyle(color: kTextMain, fontSize: 13)),
            value: version == DxfVersion.r2000,
            activeColor: kAccent,
            onChanged: (v) => setSt(() =>
                version = (v ?? false) ? DxfVersion.r2000 : DxfVersion.r12),
          ),
          if (version == DxfVersion.r2000)
            const Padding(
              padding: EdgeInsets.only(left: 16, bottom: 2),
              child: Text('提示：部分老 CAD 打开 R2000 可能提示"修复"；不确定就用 R12。',
                  style: TextStyle(color: kTextSub, fontSize: 11)),
            ),
          const Divider(color: TokC.divider),
          // —————— 底图数据源与图层 ——————
          CheckboxListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('自动添加周边底图矢量（建筑轮廓/道路/地名，联网·首次后离线复用）',
                style: TextStyle(color: kTextMain, fontSize: 13)),
            value: surroundings,
            activeColor: kAccent,
            onChanged: (v) => setSt(() => surroundings = v ?? false),
          ),
          if (surroundings) ...[
            subOption('道路（分级双线描边 + 居中路名）', layerRoads,
                (v) => setSt(() => layerRoads = v)),
            subOption('建筑轮廓', layerBldOutline,
                (v) => setSt(() => layerBldOutline = v)),
            subOption('建筑填充（默认关，R2000=HATCH / R12=SOLID）', layerBldFill,
                (v) => setSt(() => layerBldFill = v)),
            subOption('小路也标路名（service/other，默认关）', minorRoadNames,
                (v) => setSt(() => minorRoadNames = v)),
            subOption('地名 / 小区名', layerPlaces,
                (v) => setSt(() => layerPlaces = v)),
            subOption('天地图地名兜底（OSM 缺名时补）', tdtFallback,
                (v) => setSt(() => tdtFallback = v)),
            subOption('在线建筑抓取（关则只用离线包，避免重复）', useOnlineBuildings,
                (v) => setSt(() => useOnlineBuildings = v)),
            subOption('建筑兜底包（离线 70 万栋，关则不用）', useBuildingFallback,
                (v) => setSt(() => useBuildingFallback = v)),
            subOption('刷新底图（忽略缓存，重新联网抓取）', refreshBasemap,
                (v) => setSt(() => refreshBasemap = v)),
            Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: const EdgeInsets.only(left: 16, top: 6, bottom: 2),
                child: Text('底图范围（线路外扩）',
                    style: TextStyle(color: kTextSub, fontSize: 11)),
              ),
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: const EdgeInsets.only(left: 16, bottom: 4),
                child: Wrap(
                  spacing: 8,
                  children: [
                    for (final r in rangeOptions)
                      ChoiceChip(
                        label: Text('${r.toInt()}m',
                            style: const TextStyle(fontSize: 12)),
                        selected: rangeM == r,
                        onSelected: (_) => setSt(() => rangeM = r),
                      ),
                    ChoiceChip(
                      label: Text(
                          rangeOptions.contains(rangeM)
                              ? '自定义…'
                              : '自定义(${rangeM.toInt()}m)',
                          style: TextStyle(
                              fontSize: 12,
                              color: rangeOptions.contains(rangeM)
                                  ? null
                                  : kAccent)),
                      selected: !rangeOptions.contains(rangeM),
                      onSelected: (_) async {
                        final v = await _promptCustomRange(context, rangeM);
                        if (v == null) return;
                        // 确认即持久化：下次打开直接恢复自定义值
                        await prefs.setDouble('dxfRangeM', v);
                        setSt(() => rangeM = v);
                      },
                    ),
                  ],
                ),
              ),
            ),
            // 底图数据源（Overpass 端点）提示：让用户导出前一眼看到走的哪条路
            Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: const EdgeInsets.only(left: 16, top: 2, bottom: 2),
                child: Text(
                    '底图数据源（Overpass）：'
                    '${OverpassEndpoints.resolve(overpassEndpoints).length} 个端点'
                    '${overpassEndpoints.trim().isEmpty ? '（全内置·境外，可能较慢；可在设置里填自建反代）' : '（自定义优先）'}',
                    style: const TextStyle(color: kTextSub, fontSize: 10.5)),
              ),
            ),
            // R1-3：导出前把底图抓取结果摊开（含失败原因 + 重试入口）
            if (surroundings) probeCard(setSt),
            const Divider(color: TokC.divider),
            Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: const EdgeInsets.only(left: 16, top: 2, bottom: 2),
                child: Text('本地开源矢量底图（离线，无网也能出图）',
                    style: TextStyle(color: kTextSub, fontSize: 11)),
              ),
            ),
            if (hasLocal)
              subOption('优先使用已导入的本地底图', useLocal,
                  (v) => setSt(() => useLocal = v)),
            if (hasLocal)
              Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.only(left: 16, bottom: 2),
                  child: Text(
                      '已导入：道路 ${localBm?.roads.length ?? 0} · 建筑 ${localBm?.buildings.length ?? 0} · 地名 ${localBm?.places.length ?? 0}'
                      '${(localMeta['sourceName'] as String?)?.isNotEmpty == true ? '（${localMeta['sourceName']}）' : ''}',
                      style: const TextStyle(color: kGreen, fontSize: 11)),
                ),
              )
            else
              Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.only(left: 16, bottom: 2),
                  child: Text('未导入：可导入自行下载的开源数据（GeoJSON：Polygon=建筑 / LineString=道路 / Point=地名）',
                      style: TextStyle(color: kTextSub, fontSize: 11)),
                ),
              ),
            Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: const EdgeInsets.only(left: 8),
                child: Row(children: [
                  TextButton(
                    onPressed: () async {
                      final bm = await showImportGeoJsonDialog(context);
                      if (bm == null) return;
                      localBm = bm;
                      hasLocal = true;
                      useLocal = true;
                      setSt(() {});
                    },
                    child: const Text('导入 GeoJSON 底图…',
                        style: TextStyle(color: kAccent, fontSize: 12.5)),
                  ),
                  if (hasLocal)
                    TextButton(
                      onPressed: () async {
                        final s = await LocalBasemapStore.open();
                        await s.clear();
                        localBm = null;
                        hasLocal = false;
                        useLocal = false;
                        setSt(() {});
                      },
                      child: const Text('清除本地底图',
                          style: TextStyle(color: kTextSub, fontSize: 12.5)),
                    ),
                ]),
              ),
            ),
            // —— 建筑兜底包（中国区 OSM 建筑稀疏时自动补）——
            Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: const EdgeInsets.only(left: 16, bottom: 2, top: 4),
                child: Text(
                    () {
                      final m = fallbackMeta;
                      if (m == null) {
                        return '建筑兜底包：未安装（OSM 在中国区建筑稀疏，建议安装）';
                      }
                      final upd = '${m['updated'] ?? m['date'] ?? ''}';
                      return '建筑兜底包：${m['name']} v${m['version']} · '
                          '${m['buildings']} 栋'
                          '${upd.isNotEmpty ? '（$upd 更新）' : ''}';
                    }(),
                    style: TextStyle(
                        color: fallbackMeta != null ? kGreen : kTextSub,
                        fontSize: 11)),
              ),
            ),
            if (fallbackDownloading)
              Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.only(left: 16, bottom: 2),
                  child: Text('正在下载：$fallbackProgress',
                      style: const TextStyle(color: kAccent, fontSize: 11)),
                ),
              ),
            if (fallbackError.isNotEmpty)
              Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.only(left: 16, bottom: 2),
                  child: Text(fallbackError,
                      style:
                          const TextStyle(color: Colors.redAccent, fontSize: 11)),
                ),
              ),
            Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: const EdgeInsets.only(left: 8),
                child: Row(children: [
                  if (fallbackMeta == null)
                    TextButton(
                      onPressed: fallbackDownloading
                          ? null
                          : () async {
                              final pkg = fallbackRegistry.first;
                              setSt(() {
                                fallbackDownloading = true;
                                fallbackError = '';
                                fallbackProgress = '正在获取版本信息…';
                              });
                              try {
                                await fallbackStore.install(pkg,
                                    onStage: (stage) {
                                  if (dialogOpen) {
                                    setSt(() => fallbackProgress = stage);
                                  }
                                }, onProgress: (rx, total) {
                                  if (dialogOpen && total > 0) {
                                    setSt(() {
                                      fallbackProgress =
                                          '正在下载：${(rx / 1048576).toStringAsFixed(1)}MB / '
                                          '${(total / 1048576).toStringAsFixed(1)}MB '
                                          '(${(rx / total * 100).toStringAsFixed(0)}%)';
                                    });
                                  }
                                });
                                fallbackMeta = fallbackStore.meta();
                                if (dialogOpen) {
                                  setSt(() {
                                    fallbackDownloading = false;
                                    fallbackError = '';
                                    fallbackProgress = '';
                                  });
                                }
                              } catch (e) {
                                // 失败原因持久显示（不自动隐藏），直到下次重试或关闭
                                if (dialogOpen) {
                                  setSt(() {
                                    fallbackDownloading = false;
                                    fallbackError = '下载失败：$e';
                                  });
                                }
                              }
                            },
                      child: Text(
                          '下载建筑兜底包（${fallbackRegistry.first.name}）…',
                          style: const TextStyle(
                              color: kAccent, fontSize: 12.5)),
                    ),
                  if (fallbackMeta != null) ...[
                    TextButton(
                      onPressed: fallbackDownloading
                          ? null
                          : () async {
                              setSt(() {
                                fallbackDownloading = true;
                                fallbackProgress = '正在检查更新…';
                              });
                              try {
                                final n =
                                    await fallbackStore.ensureLatest(
                                        onProgress: (id, rx, total) {
                                  if (dialogOpen && total > 0) {
                                    setSt(() {
                                      fallbackProgress =
                                          '正在更新：${(rx / 1048576).toStringAsFixed(1)}MB / '
                                          '${(total / 1048576).toStringAsFixed(1)}MB';
                                    });
                                  }
                                });
                                fallbackMeta = fallbackStore.meta();
                                fallbackProgress =
                                    n > 0 ? '已更新到最新版本' : '已是最新版本';
                                await Future.delayed(
                                    const Duration(seconds: 2));
                              } catch (e) {
                                fallbackProgress = '检查更新失败：$e';
                                await Future.delayed(
                                    const Duration(seconds: 3));
                              }
                              if (dialogOpen) {
                                setSt(() {
                                  fallbackDownloading = false;
                                  fallbackProgress = '';
                                });
                              }
                            },
                      child: const Text('检查更新',
                          style: TextStyle(color: kAccent, fontSize: 12.5)),
                    ),
                    TextButton(
                      onPressed: fallbackDownloading
                          ? null
                          : () async {
                              await fallbackStore.uninstall();
                              fallbackMeta = null;
                              setSt(() {});
                            },
                      child: const Text('删除兜底包',
                          style: TextStyle(color: kTextSub, fontSize: 12.5)),
                    ),
                  ],
                ]),
              ),
            ),
          ],
          const Text('坐标系：以第一个点为原点的本地平面（米）',
              style: TextStyle(color: kTextSub, fontSize: 11)),
        ],
        ),
      );
      },
    ),
    actions: [
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('导出', () async {
        Navigator.pop(context);
        // 记住本次勾选，下次默认沿用
        prefs.setBool('dxfSymbols', symbols);
        prefs.setBool('dxfSurroundings', surroundings);
        prefs.setBool('dxfStakes', stakes);
        prefs.setBool('dxfLegend', legend);
        prefs.setBool('dxfRedline', redline);
        prefs.setString('dxfCorridor', corridorCtl.text.trim());
        prefs.setString(
            'dxfVersion', version == DxfVersion.r12 ? 'r12' : 'r2000');
        prefs.setBool('dxfLayerRoads', layerRoads);
        prefs.setBool('dxfLayerBldOutline', layerBldOutline);
        prefs.setBool('dxfLayerBldFill', layerBldFill);
        prefs.setBool('dxfMinorRoadNames', minorRoadNames);
        prefs.setBool('dxfLayerPlaces', layerPlaces);
        prefs.setBool('dxfTdtFallback', tdtFallback);
        prefs.setBool('dxfOnlineBuildings', useOnlineBuildings);
        prefs.setBool('dxfBuildingFallback', useBuildingFallback);
        prefs.setBool('dxfUseLocal', useLocal);
        prefs.setDouble('dxfRangeM', rangeM);
        toast(context, '正在生成 DXF…');
        try {
          final corridor =
              double.tryParse(corridorCtl.text.trim()) ?? 0;
          final r = await DxfExporter.export(
            name: name,
            labels: labels,
            includeLabelSymbols: symbols,
            corridorWidth: corridor,
            includeSurroundings: surroundings,
            showStakes: stakes,
            showLegend: legend,
            completionRed: redline,
            version: version,
            rangeM: rangeM,
            layerRoads: layerRoads,
            layerBuildingOutline: layerBldOutline,
            buildingFill: layerBldFill,
            showMinorRoadNames: minorRoadNames,
            layerPlaces: layerPlaces,
            segPrefix: segPrefix,
            placesTdtFallback: tdtFallback,
            useOnlineBuildings: useOnlineBuildings,
            useBuildingFallback: useBuildingFallback,
            tdtKey: tdtKey,
            // 高德 key（用户自配）：有则地名兜底优先用高德，无则回落天地图
            amapKey: amapKey,
            // Overpass 端点（用户自建反代优先、内置兜底）：留空=全走内置
            overpassEndpoints: overpassEndpoints,
            convertGcj: convertGcj,
            refreshBasemap: refreshBasemap,
            // 本地开源矢量底图（离线优先）；未勾选则走缓存/联网抓取。
            localBasemap: (surroundings && useLocal) ? localBm : null,
            fiberLinks: fiberLinks,
          );
          if (context.mounted) {
            // 非致命警告 / 底图三态结构化说明（文件仍正常分享）
            if (r.warnings.isNotEmpty) {
              toast(context, r.warnings.join('\n'));
            }
            // 改造工程量统计（有新增/拆除时提示）
            final renoStats = <String>[];
            if (r.renoNewLenM > 0 || r.renoRemoveLenM > 0) {
              renoStats.add(
                  '杆路改造：新增${r.renoNewLenM.toStringAsFixed(0)}米 / 拆除${r.renoRemoveLenM.toStringAsFixed(0)}米');
            }
            if (r.fiberNewLenM > 0 || r.fiberRemoveLenM > 0) {
              renoStats.add(
                  '光缆改造：新增${r.fiberNewLenM.toStringAsFixed(0)}米 / 拆除${r.fiberRemoveLenM.toStringAsFixed(0)}米');
            }
            if (renoStats.isNotEmpty && context.mounted) {
              toast(context, renoStats.join('\n'));
            }
            shareFile(context, r.file);
          }
        } catch (e) {
          if (context.mounted) toast(context, '导出失败：$e');
        }
      }),
    ],
  );
  // 对话框已关闭：底图检测若仍在跑，不再回调 setSt（避免对已卸载节点刷新）
  dialogOpen = false;
}

/// R1：自定义底图外扩范围（米，限 20~5000）。
/// 合法输入确认后返回该值（调用方负责持久化）；取消返回 null；
/// 非法输入 toast 提示且弹窗保留，返回 null。
Future<double?> _promptCustomRange(BuildContext context, double current) async {
  final ctl = TextEditingController(text: current.toStringAsFixed(0));
  double? confirmed;
  await showDarkDialog(
    context,
    title: '自定义底图范围（米）',
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
          controller: ctl,
          autofocus: true,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          inputFormatters: [
            FilteringTextInputFormatter.allow(RegExp(r'^\d*(\.\d*)?$')),
          ],
          style: const TextStyle(color: kTextMain, fontSize: 14),
          decoration: dec('20 ~ 5000 米，如 150'),
        ),
        const SizedBox(height: 6),
        const Text('导出矢量底图时按杆路线路外扩该范围（20~5000 米）。',
            style: TextStyle(color: kTextSub, fontSize: 11)),
      ],
    ),
    actions: [
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('确定', () {
        final v = double.tryParse(ctl.text.trim());
        if (v == null || v < 20 || v > 5000) {
          toast(context, '请输入 20~5000 之间的范围（米）');
          return;
        }
        confirmed = v;
        Navigator.pop(context);
      }),
    ],
  );
  return confirmed;
}

