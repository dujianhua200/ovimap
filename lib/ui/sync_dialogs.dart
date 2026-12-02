// 图源/离线/连接设置对话框（自 dialogs.dart 拆出）：图源切换、离线下载、
// 收藏设置、Key 与端点设置、帮助与关于。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';

import '../geo/geo_convert.dart';
import '../export/overpass.dart';
import '../services/tile_cache.dart';
import '../state/app_state.dart';
import 'design_tokens.dart';
import 'desktop/source_panel.dart';
import 'dialogs.dart';


// ================= 图源管理 =================

/// 图源 / 图层对话框入口。实现已整体迁移到 `desktop/source_panel.dart` 的
/// `showSourcePanel`（定宽 480 的紧凑面板），此处仅做薄委托，保持既有调用方
/// （toolbar / home_page / settings_menu / menu_model）无感。
Future<void> showSourceDialog(BuildContext context, AppState st) async {
  await showSourcePanel(context, st);
}

Future<void> showAddCustomSource(BuildContext context, AppState st) async {
  final nameCtl = TextEditingController();
  final urlCtl = TextEditingController();
  final zoomCtl = TextEditingController(text: '18');
  var datumSel = 0;
  var overlay = false;

  await showDarkDialog(
    context,
    title: '添加自定义图源',
    content: StatefulBuilder(
      builder: (ctx, setSt) => SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
                controller: nameCtl,
                style: const TextStyle(color: kTextMain, fontSize: 14),
                decoration: dec('名称（如：公司内网卫星图）')),
            const SizedBox(height: 8),
            TextField(
                controller: urlCtl,
                style: const TextStyle(color: kTextMain, fontSize: 12),
                decoration: dec(
                    'URL 模板，如 https://host/tile/{z}/{x}/{y}.png')),
            const SizedBox(height: 8),
            TextField(
                controller: zoomCtl,
                keyboardType: TextInputType.number,
                style: const TextStyle(color: kTextMain, fontSize: 14),
                decoration: dec('最大缩放级别（如 18）')),
            const SizedBox(height: 8),
            const Text('瓦片坐标系（选错会偏移 300-500 米）',
                style: TextStyle(color: kTextSub, fontSize: 11)),
            Row(
              children: [
                for (final kv in const {0: 'WGS-84', 1: 'GCJ-02', 2: 'BD-09'}.entries)
                  Expanded(
                    child: RadioListTile<int>(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(kv.value,
                          style:
                              const TextStyle(color: kTextMain, fontSize: 12)),
                      value: kv.key,
                      groupValue: datumSel,
                      activeColor: kAccent,
                      onChanged: (v) => setSt(() => datumSel = v!),
                    ),
                  ),
              ],
            ),
            CheckboxListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: const Text('作为透明注记叠加层',
                  style: TextStyle(color: kTextMain, fontSize: 13)),
              value: overlay,
              activeColor: kAccent,
              onChanged: (v) => setSt(() => overlay = v ?? false),
            ),
          ],
        ),
      ),
    ),
    actions: [
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('添加', () {
        if (nameCtl.text.trim().isEmpty || urlCtl.text.trim().isEmpty) {
          toast(context, '名称与 URL 不能为空');
          return;
        }
        st.addCustomSource(
          nameCtl.text.trim(),
          urlCtl.text.trim(),
          datumSel,
          int.tryParse(zoomCtl.text.trim()) ?? 18,
          overlay: overlay,
        );
        Navigator.pop(context);
        toast(context, '已添加并切换');
        st.applySource(st.customSources.last);
      }),
    ],
  );
}

// ================= 离线下载 =================

Future<void> showOfflineDialog(BuildContext context, AppState st,
    MapController controller, CacheTileProvider provider) async {
  final cam = controller.camera;
  var targetZoom = cam.zoom.round() + 1;
  if (targetZoom > st.curSource.maxZoom) targetZoom = st.curSource.maxZoom;

  int estimate(double z) => OfflineDownload.instance
      .estimateTiles(cam.visibleBounds, z.round());

  await showDarkDialog(
    context,
    title: '离线区域下载',
    content: StatefulBuilder(
      builder: (ctx, setSt) {
        final est = estimate(targetZoom.toDouble());
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('下载「当前屏幕范围」的瓦片，之后无网络也能看',
                style: TextStyle(color: kTextSub, fontSize: 12)),
            const SizedBox(height: 12),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const Text('下载至级别 ',
                    style: TextStyle(color: kTextMain, fontSize: 13)),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  onPressed: targetZoom > 3
                      ? () => setSt(() => targetZoom--)
                      : null,
                  icon: const Icon(Icons.remove_circle_outline,
                      color: kAccent),
                ),
                Text('$targetZoom',
                    style: const TextStyle(
                        color: kTextMain,
                        fontSize: 18,
                        fontWeight: FontWeight.bold)),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  onPressed: targetZoom < st.curSource.maxZoom
                      ? () => setSt(() => targetZoom++)
                      : null,
                  icon:
                      const Icon(Icons.add_circle_outline, color: kAccent),
                ),
              ],
            ),
            Text(
                est > 6000
                    ? '约 $est 张瓦片（过多，请放大地图或降低级别）'
                    : '约 $est 张瓦片',
                style: TextStyle(
                    color: est > 6000
                        ? const Color(0xFFFF8A80)
                        : kTextSub,
                    fontSize: 12)),
          ],
        );
      },
    ),
    actions: [
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('开始下载', () {
        Navigator.pop(context);
        _runOffline(context, st, provider, cam.visibleBounds, targetZoom);
      }),
    ],
  );
}

Future<void> _runOffline(BuildContext context, AppState st,
    CacheTileProvider provider, LatLngBounds bounds, int zoom) async {
  await showDialog(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => _OfflineProgressDialog(
      provider: provider,
      bounds: bounds,
      zoom: zoom,
    ),
  );
}

class _OfflineProgressDialog extends StatefulWidget {
  final CacheTileProvider provider;
  final LatLngBounds bounds;
  final int zoom;
  const _OfflineProgressDialog({
    required this.provider,
    required this.bounds,
    required this.zoom,
  });

  @override
  State<_OfflineProgressDialog> createState() => _OfflineProgressDialogState();
}

class _OfflineProgressDialogState extends State<_OfflineProgressDialog> {
  int done = 0;
  int total = 1;
  int fresh = 0;
  bool finished = false;
  String? error;

  @override
  void initState() {
    super.initState();
    OfflineDownload.instance.cancel(); // 复位取消标志
    _start();
  }

  Future<void> _start() async {
    try {
      await OfflineDownload.instance.download(
        provider: widget.provider,
        boundsDisp: widget.bounds,
        targetZoom: widget.zoom,
        onProgress: (d, t, f) {
          if (!mounted) return;
          setState(() {
            done = d;
            total = t;
            fresh = f;
          });
        },
      );
      if (!mounted) return;
      setState(() => finished = true);
      await Future.delayed(const Duration(milliseconds: 400));
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        error = '$e';
        finished = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: kPanelBg,
      title: Text(finished ? '离线下载完成' : '正在下载离线瓦片',
          style: const TextStyle(color: kTextMain, fontSize: 15)),
      content: Column(mainAxisSize: MainAxisSize.min, children: [
        LinearProgressIndicator(
            value: total == 0 ? 0 : done / total, color: kAccent),
        const SizedBox(height: 10),
        Text(
            error ??
                (finished
                    ? '共 $total 张，新下载 $fresh 张'
                    : '$done / $total（新下载 $fresh 张）'),
            style: const TextStyle(color: kTextSub, fontSize: 12)),
      ]),
      actions: finished
          ? [darkTextBtn('关闭', () => Navigator.pop(context))]
          : [
              darkTextBtn('取消下载', () {
                OfflineDownload.instance.cancel();
              }, color: TokC.danger),
            ],
    );
  }
}

// ================= 采集设置 =================

Future<void> showCollectionSettings(BuildContext context, AppState st) async {
  final prefixCtl = TextEditingController(text: st.numPrefix);
  final segPrefixCtl = TextEditingController(text: st.segPrefix);
  var autoNum = st.autoNumber;

  await showDarkDialog(
    context,
    title: '采集设置',
    content: StatefulBuilder(
      builder: (ctx, setSt) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          CheckboxListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('杆路自动编号（落点自动命名 GK-1、GK-2…）',
                style: TextStyle(color: kTextMain, fontSize: 13)),
            value: autoNum,
            activeColor: kAccent,
            onChanged: (v) => setSt(() => autoNum = v ?? false),
          ),
          TextField(
              controller: prefixCtl,
              style: const TextStyle(color: kTextMain, fontSize: 14),
              decoration: dec('编号前缀（默认 GK）')),
          const SizedBox(height: 10),
          TextField(
              controller: segPrefixCtl,
              style: const TextStyle(color: kTextMain, fontSize: 14),
              decoration: dec('段标前缀（如 埋／架，留空则只显示数字）')),
        ],
      ),
    ),
    actions: [
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('保存', () {
        st.setAutoNumber(autoNum, prefixCtl.text);
        st.setSegPrefix(segPrefixCtl.text);
        Navigator.pop(context);
        toast(context, '已保存设置');
      }),
    ],
  );
}

Future<void> showTiandituKeyDialog(BuildContext context, AppState st) async {
  final ctl = TextEditingController(text: st.prefs.getString(AppState.prefTdtKey) ?? '');
  var coordSys = st.tdtCoordSys;
  await showDarkDialog(
    context,
    title: '天地图 Key',
    content: StatefulBuilder(
      builder: (ctx, setSt) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
              controller: ctl,
              style: const TextStyle(color: kTextMain, fontSize: 12),
              decoration: dec('天地图开发者 key（留空隐藏天地图源）')),
          const SizedBox(height: 12),
          const Text('天地图地名坐标系',
              style: TextStyle(color: kTextSub, fontSize: 12)),
          // 天地图检索 POI 实测为 GCJ-02 火星坐标（瓦片才是 WGS84），
          // 默认自动纠偏；测绘用户可关掉对照原始返回坐标。
          RadioListTile<String>(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('GCJ-02 火星坐标（自动纠偏为 WGS-84）',
                style: TextStyle(color: kTextMain, fontSize: 13)),
            value: AppState.tdtCoordGcj02,
            groupValue: coordSys,
            activeColor: kAccent,
            onChanged: (v) =>
                setSt(() => coordSys = v ?? AppState.tdtCoordGcj02),
          ),
          RadioListTile<String>(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('WGS-84（不转换，保留原始返回坐标）',
                style: TextStyle(color: kTextMain, fontSize: 13)),
            value: AppState.tdtCoordWgs84,
            groupValue: coordSys,
            activeColor: kAccent,
            onChanged: (v) =>
                setSt(() => coordSys = v ?? AppState.tdtCoordGcj02),
          ),
        ],
      ),
    ),
    actions: [
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('保存', () {
        st.setTiandituKey(ctl.text);
        st.setTdtCoordSys(coordSys);
        Navigator.pop(context);
        toast(context, '已保存，图源列表已更新');
      }),
    ],
  );
}

/// 高德 Key 设置（第二十批新增）。
///
/// 高德**有内置 key（开箱即用）**：未填写时搜索与 DXF 地名兜底自动使用内置 key
/// （`AppState.builtinAmapKey`）。若用户有自己的「Web 服务」类型 key，可在
/// [https://console.amap.com] 申请后填入覆盖内置值；「清空」即恢复使用内置 key。
Future<void> showAmapKeyDialog(BuildContext context, AppState st) async {
  final ctl = TextEditingController(text: st.userAmapKey);
  await showDarkDialog(
    context,
    title: '高德 Key',
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
            controller: ctl,
            style: const TextStyle(color: kTextMain, fontSize: 12),
            decoration: dec('高德 Web 服务 key（留空=用内置 key）')),
        const SizedBox(height: 8),
        const Text(
          '默认已内置高德 key，开箱即用地名搜索/兜底即优选高德，无需填写。\n'
          '如需用自己的 key：申请 https://console.amap.com → 应用管理 → 创建新应用 '
          '→ 添加 Key → 服务平台选「Web 服务」，填入后覆盖内置值。\n'
          '高德返回为 GCJ-02 火星坐标，本 app 自动纠偏为 WGS-84 后落图。',
          style: TextStyle(color: kTextSub, fontSize: 11),
        ),
      ],
    ),
    actions: [
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('清空', () {
        st.setAmapKey('');
        Navigator.pop(context);
        toast(context, '已清空，恢复使用内置高德 Key');
      }, color: kTextSub),
      darkTextBtn('保存', () {
        st.setAmapKey(ctl.text);
        Navigator.pop(context);
        toast(context, ctl.text.trim().isEmpty
            ? '已清空，恢复使用内置高德 Key'
            : '已保存，搜索与底图地名优先使用高德');
      }),
    ],
  );
}

/// Overpass 端点（底图数据源）设置。
///
/// 背景：底图的道路/建筑来自 OSM Overpass，内置镜像**全在境外**，抓取慢且不稳。
/// 用户可用 Cloudflare Worker / 自建服务器架一个反代，把地址填在这里 →
/// 底图抓取会**优先走自建反代**，内置镜像退居兜底。支持换行 / 逗号 / 分号分隔。
///
/// **校验策略（整体拦截）**：保存时若存在不以 `http://` / `https://` 开头的非法项，
/// 弹窗保留并给出中文提示，**不写入任何内容**。理由：面向非程序员，若静默丢弃
/// 手误写成 `ovp.xxx.com`（漏了协议头）的地址，用户会以为"填好了却没生效"，
/// 反而更困惑；整体拦截能逼用户当场改对。
Future<void> showOverpassEndpointsDialog(BuildContext context, AppState st) async {
  final ctl = TextEditingController(text: st.overpassEndpoints);
  final custom = OverpassEndpoints.splitCustom(st.overpassEndpoints).toSet();
  final effective = OverpassEndpoints.resolve(st.overpassEndpoints);
  await showDarkDialog(
    context,
    title: 'Overpass 端点（底图数据源）',
    content: StatefulBuilder(
      builder: (ctx, setSt) => SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: ctl,
              minLines: 2,
              maxLines: 5,
              keyboardType: TextInputType.url,
              style: const TextStyle(color: kTextMain, fontSize: 12),
              decoration: dec('每行一个（或用逗号/分号分隔），如：\n'
                  'https://ovp.你的域名.com/'),
            ),
            const SizedBox(height: 8),
            const Text(
              '留空则使用内置的公共镜像（均为境外，可能较慢）。\n'
              '如你自建了反代（Cloudflare Worker / 自建服务器），把地址填在这里会优先使用。\n'
              '例：https://ovp.你的域名.com/\n'
              '地址必须以 http:// 或 https:// 开头。',
              style: TextStyle(color: kTextSub, fontSize: 11),
            ),
            const SizedBox(height: 10),
            Text('当前生效端点：${effective.length} 个（自定义在前，绿色=你的反代）',
                style: const TextStyle(color: kTextSub, fontSize: 11)),
            const SizedBox(height: 4),
            for (var i = 0; i < effective.length; i++)
              Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: Text(
                  '${i + 1}. ${effective[i]}',
                  style: TextStyle(
                      color: custom.contains(effective[i]) ? kGreen : kTextSub,
                      fontSize: 10.5),
                ),
              ),
          ],
        ),
      ),
    ),
    actions: [
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('清空（恢复内置）', () {
        st.setOverpassEndpoints('');
        Navigator.pop(context);
        toast(context, '已清空，恢复使用内置 Overpass 镜像');
      }, color: kTextSub),
      darkTextBtn('保存', () {
        final items = OverpassEndpoints.splitCustom(ctl.text);
        final invalid = items
            .where((e) => !OverpassEndpoints.isValidEndpoint(e))
            .toList();
        if (invalid.isNotEmpty) {
          // 整体拦截：保留弹窗、不写入，提示哪几项非法
          toast(context,
              '地址需以 http:// 或 https:// 开头，请检查：${invalid.join('、')}');
          return;
        }
        st.setOverpassEndpoints(ctl.text);
        Navigator.pop(context);
        toast(
            context,
            items.isEmpty
                ? '已清空，恢复使用内置 Overpass 镜像'
                : '已保存 ${items.length} 个自定义端点，底图抓取将优先使用');
      }),
    ],
  );
}

// ================= 说明类 =================

Future<void> showDatumHelp(BuildContext context, AppState st) => showDarkDialog(
      context,
      title: '坐标系说明',
      content: Text(
        '本图当前按 ${GeoConvert.datumName(st.datum)} 显示。\n\n'
        '· GPS 原始坐标为 WGS-84；国内卫星/街道图通常带 GCJ-02 偏移。\n'
        '· 所有采集数据一律以 WGS-84 保存，显示时自动纠偏，导出不受影响。\n'
        '· 切换图源时坐标系随图源自动设置；自定义源请在添加时选择。',
        style: const TextStyle(color: kTextMain, fontSize: 13),
      ),
      actions: [darkTextBtn('知道了', () => Navigator.pop(context))],
    );

Future<void> showAbout(BuildContext context) => showDarkDialog(
      context,
      title: '滑洲云图 3.0',
      content: const Text(
        '面向通信工程勘察设计与竣工测量的地图工具。\n\n'
        '· 设计/竣工双模式 · 符号库对齐联通线路图例\n'
        '· 定位航向箭头跟随手机方向 · 重名工程自动续号不覆盖\n'
        '· 收藏树 · 测距测面 · 轨迹记录 · 离线下载\n'
        '· DXF / KML / CSV / 配线图导出 · 拓扑芯线校验',
        style: TextStyle(color: kTextMain, fontSize: 13),
      ),
      actions: [darkTextBtn('关闭', () => Navigator.pop(context))],
    );

Future<void> showTopoGuide(BuildContext context) => showDarkDialog(
      context,
      title: '拓扑连线怎么用',
      content: SingleChildScrollView(
        child: Text(
          '1. 画杆路：正常放置水泥杆/人孔等，自动连线。\n\n'
          '2. 放箱体：光交、分光器箱、分纤盒、ONU箱、机房、基站、引上是独立点，'
          '不会打断杆路线，画完杆路后单独放置即可。\n\n'
          '3. 保存项目后：在收藏夹里找到该工程 → 点行尾「⋯」→「拓扑连线」'
          '（桌面端也可点工具栏「连线路（拓扑）」按钮）。\n\n'
          '4. 连线：点起点箱体（如光交）→ 点终点箱体（如分光箱）→ 选光缆规格'
          '（6芯/12芯/24芯/48芯…）→ 保存；重复直到全部连完。可「撤销连线」。\n\n'
          '5. 出图：导出里选 DXF（路由图+配线图同图框）/ 配线拓扑图 PNG / 芯线占用表。\n\n'
          '6. 分支杆路：采集中长按任一已存点 →「从此点续画新杆路」。\n\n'
          '编号规则：有名称用你的名称；没名称按类型自动编号（光交-1、分纤盒-2…）。',
          style: const TextStyle(color: kTextMain, fontSize: 12.5, height: 1.4),
        ),
      ),
      actions: [darkTextBtn('知道了', () => Navigator.pop(context))],
    );

