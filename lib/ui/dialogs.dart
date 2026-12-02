import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:image_picker/image_picker.dart';

import '../geo/geo_convert.dart';
import '../export/topo.dart';
import '../geo/geo_util.dart';
import '../models/map_label.dart';
import '../services/export_saver.dart';
import '../services/photos.dart';
import '../services/platform_caps.dart';
import '../state/app_state.dart';
import 'design_tokens.dart';

// ================= 拆分域导出 =================
// 导出/导入/CadCraft 联动/图源设置四域对话框已拆到同目录文件，
// 这里统一导出，既有 `import 'ui/dialogs.dart'` 调用点无感。
export 'cadcraft_dialogs.dart';
export 'export_dialogs.dart';
export 'import_dialogs.dart';
export 'sync_dialogs.dart';

// ================= 通用样式 =================

// 颜色真源已迁到 `design_tokens.dart`（TokC）。下面这些名字保留为**编译期转发
// 别名**：历史调用点（散布在几十个文件里）一行都不用改，但值只有一份，
// 以后调整配色只改令牌文件一处。
const Color kPanelBg = TokC.panel;
const Color kBarBg = TokC.bar;
const Color kAccent = TokC.accent;
const Color kGreen = TokC.ok;
const Color kTextMain = TokC.textMainConst;
const Color kTextSub = TokC.textSubConst;

/// 浮起卡片 / 列表项底色。
const Color kCardBg = TokC.card;

/// 输入框填充底色。
const Color kFieldBg = TokC.field;

/// 危险操作色（删除、体检 error）。
const Color kDanger = TokC.danger;

/// 警示色（竣工模式、体检 warn、超限）。
const Color kWarn = TokC.warn;

/// 提示 / 占位文字色。
const Color kTextHint = TokC.textHintConst;

InputDecoration dec(String hint) => InputDecoration(
      hintText: hint,
      hintStyle: const TextStyle(color: kTextHint, fontSize: TokFs.body),
      filled: true,
      fillColor: kFieldBg,
      isDense: true,
      contentPadding:
          const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(TokR.m),
        borderSide: BorderSide.none,
      ),
    );

Future<void> showDarkDialog(
  BuildContext context, {
  required String title,
  Widget? content,
  List<Widget>? actions,
  bool barrierDismissible = true,
  double? width, // null = 沿用 Flutter 默认；传入则固定该宽度（不撑满整窗）
  double maxHeightFactor = 0.8, // 指定 width 时，内容区最高占视口比例
}) {
  // 默认调用方（不传 width）完全保持旧行为：title/content/actions 走 AlertDialog 默认槽位，
  // 不改 insetPadding / contentPadding / constraints，视觉不变。只有传 width 的新面板才收口。
  if (width == null) {
    return showDialog(
      context: context,
      barrierDismissible: barrierDismissible,
      builder: (ctx) => AlertDialog(
        backgroundColor: kPanelBg,
        title: Text(title,
            style: const TextStyle(color: kTextMain, fontSize: 16)),
        content: content,
        actions: actions,
      ),
    );
  }

  // 传 width 时：本 Flutter 版本的 AlertDialog 会按视口把对话框撑满（仅用 SizedBox 包 content
  // 无法收口），故直接约束对话框自身：min==max==width 锁定宽度，maxHeight 限制高度（内容可滚动）。
  // insetPadding 保留默认（不贴边）。默认分支不传 constraints，旧对话框视觉完全不变。
  final vh = MediaQuery.of(context).size.height;
  return showDialog(
    context: context,
    barrierDismissible: barrierDismissible,
    builder: (ctx) => AlertDialog(
      backgroundColor: kPanelBg,
      title: Text(title,
          style: const TextStyle(color: kTextMain, fontSize: 16)),
      content: content,
      actions: actions,
      constraints: BoxConstraints(
        minWidth: width,
        maxWidth: width,
        maxHeight: vh * maxHeightFactor,
      ),
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
    ),
  );
}

Widget darkTextBtn(String text, VoidCallback onTap, {Color color = kAccent}) =>
    TextButton(
      onPressed: onTap,
      child: Text(text, style: TextStyle(color: color)),
    );

/// 底部弹出面板统一风格的条目：点按先关面板再执行。
/// 由原 `home_page` 私有 `_sheetTile` 提升为公有，供 `tools_menu` / `settings_menu` 复用。
Widget sheetTile(BuildContext context, String text, VoidCallback onTap) =>
    ListTile(
      dense: true,
      onTap: () {
        Navigator.pop(context);
        onTap();
      },
      title: Text(text,
          style: const TextStyle(color: kTextMain, fontSize: 13.5)),
    );

/// 面板分组标题（如"成果与资料""地图"）。
Widget sheetGroupTitle(String text) => Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      child: Text(text, style: const TextStyle(color: kTextSub, fontSize: 12)),
    );

/// 段标注自动补距离：委托 [GeoUtil.segDistText]（米、整数不留 ".0"）。
///
/// 这里曾经自己调 `fmtSegLen` 再手动去尾 —— 与地图段标、DXF 标注是两套实现，
/// 一到 ≥1km 的长杆档就会分叉（一处 "1.05km"、一处 "1050"）。规则已收敛到
/// [GeoUtil.segDistText]，本函数只作既有调用点的兼容壳。
String _segAutoDistText(double d) => GeoUtil.segDistText(d);

/// 段标注敷设前缀快捷键：埋/管/吊/架/钉/槽/桥/顶棚/暗/竖 + 数字（如 管45.3）
/// 点击 = 把前缀替换到距离数字前面：
/// - 输入框已有数字 → 保留数字（换前缀直接点）；
/// - 输入框无数字 → 用 [autoDist]（当前段到上一点的自动距离，按 [_segAutoDistText]
///   口径，去掉 ".0" 毛刺）自动补上数字，实现"42 → 埋42"；
/// - 拿不到距离（[autoDist] 为 null，如首点无上一点）则退化为只填前缀。
Widget segPrefixChips(TextEditingController ctl, {double? autoDist}) {
  return Wrap(
    spacing: 6,
    runSpacing: 6,
    children: [
      for (final p in const [
        '埋', '管', '吊', '架', '钉', '槽', '桥', '顶棚', '暗', '竖',
      ])
        ActionChip(
          label: Text(p,
              style: const TextStyle(color: kTextMain, fontSize: 12.5)),
          backgroundColor: TokC.field,
          side: BorderSide.none,
          visualDensity: VisualDensity.compact,
          onPressed: () {
            final m = RegExp(r'[0-9][0-9.]*').firstMatch(ctl.text);
            final num = m?.group(0);
            final digit = num ??
                (autoDist == null ? null : _segAutoDistText(autoDist));
            ctl.text = p + (digit ?? '');
          },
        ),
      ActionChip(
        label: const Text('清除',
            style: TextStyle(color: kTextSub, fontSize: 12)),
        backgroundColor: TokC.field,
        side: BorderSide.none,
        visualDensity: VisualDensity.compact,
        onPressed: () => ctl.text = '',
      ),
    ],
  );
}

void toast(BuildContext context, String msg) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(
      content: Text(msg),
      duration: const Duration(milliseconds: 1800),
      behavior: SnackBarBehavior.floating,
      margin: const EdgeInsets.fromLTRB(24, 0, 24, 120),
    ));
}

/// P1-17：持久化异常 UI 提示轮询（store 层无 BuildContext，不能直接 toast）。
///
/// 在主界面壳（移动端 [HomePage]／桌面端 [WorkspacePage]）的 `initState` 里
/// 启动，`dispose` 时 cancel：每 30 秒检查一次 [readErrors]（调用方传
/// `() => st.persistErrors`），有新增条目时调 [onNewError]（调用方 toast
/// 「保存可能失败，详见日志」）。无新增时完全静默，不打扰用户。
Timer startPersistErrorWatch(
  List<String> Function() readErrors,
  void Function() onNewError,
) {
  var seenCount = 0;
  var seenLast = '';
  return Timer.periodic(const Duration(seconds: 30), (_) {
    final errs = readErrors();
    if (errs.isEmpty) return;
    // 条数增长，或条数不变但末条变化（列表上限 20 条、旧条目被挤掉时）。
    if (errs.length != seenCount || errs.last != seenLast) {
      seenCount = errs.length;
      seenLast = errs.last;
      onNewError();
    }
  });
}

/// 盘留数字显示：整数不带小数点，否则保留 1 位。
String _fmtSlack(double v) =>
    v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(1);

/// 交付生成文件给用户（导出统一出口）。
///
/// 桌面（Windows）=「另存为」对话框；移动端 = 系统分享。具体分支收敛在
/// [ExportSaver.saveOrShare]，此处仅作旧调用点的兼容包装（签名不变）。
Future<void> shareFile(BuildContext context, File f) async {
  await ExportSaver.saveOrShare(context, f);
}

// ================= 标签属性 =================

/// 标签属性编辑（名称/备注/段标注/距离/敷设方式/管孔/分光比）。
Future<void> showLabelProperties(
  BuildContext context,
  AppState st,
  MapLabel label, {
  String title = '标签属性',
  String sourceCid = '',
}) async {
  final nameCtl = TextEditingController(text: label.name);
  final noteCtl = TextEditingController(text: label.note);
  final segLabelCtl = TextEditingController(text: label.distLabel);
  final distCtl = TextEditingController(
      text: label.distanceM != null ? label.distanceM!.toStringAsFixed(1) : '');
  final holesCtl =
      TextEditingController(text: label.holes > 0 ? '${label.holes}' : '');
  final usedCtl = TextEditingController(
      text: label.usedHoles > 0 ? '${label.usedHoles}' : '');
  final ratioCtl = TextEditingController(text: label.splitterRatio);
  final slackCtl = TextEditingController(
      text: label.slackM > 0 ? _fmtSlack(label.slackM) : '');
  final segCableCtl = TextEditingController(text: label.segCable);
  var segKind = label.segKind;
  // 段标注 chip 自动补距离：取同线组上一链点的段距（与地图渲染口径一致）。
  final _prevChain = st.previousChainLabel(label);
  final _segAutoDist = _prevChain == null
      ? null
      : (label.distanceM ??
          GeoUtil.haversine(
              _prevChain.lat, _prevChain.lon, label.lat, label.lon));
  final isWell = ['manhole', 'handwell', 'pipe'].contains(label.typeId);
  final isTopoBox = label.type.isTopoNode;
  var photos = List<String>.from(label.photoPaths);

  await showDarkDialog(
    context,
    title: title,
    content: StatefulBuilder(
      builder: (ctx, setSt) => SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
                controller: nameCtl,
                style: const TextStyle(color: kTextMain, fontSize: 14),
                decoration: dec('标签名称')),
            const SizedBox(height: 8),
            TextField(
                controller: noteCtl,
                style: const TextStyle(color: kTextMain, fontSize: 14),
                decoration: dec('备注')),
            _photoStripSection(context, st, label, photos, setSt),
            if (label.seq > 1) ...[
              const SizedBox(height: 8),
              TextField(
                  controller: segLabelCtl,
                  style: const TextStyle(color: kTextMain, fontSize: 14),
                  decoration: dec('本段标注（如：埋42.5 / 架38，留空自动显示距离）')),
              const SizedBox(height: 6),
              segPrefixChips(segLabelCtl, autoDist: _segAutoDist),
              const SizedBox(height: 8),
              TextField(
                  controller: distCtl,
                  keyboardType:
                      const TextInputType.numberWithOptions(decimal: true),
                  style: const TextStyle(color: kTextMain, fontSize: 14),
                  decoration: dec('到上一点距离（米，留空自动）')),
              const SizedBox(height: 8),
              TextField(
                  controller: slackCtl,
                  keyboardType:
                      const TextInputType.numberWithOptions(decimal: true),
                  style: const TextStyle(color: kTextMain, fontSize: 14),
                  decoration: dec('本段接头盘留（米，结算用量=丈量+盘留）')),
              const SizedBox(height: 8),
              TextField(
                  controller: segCableCtl,
                  style: const TextStyle(color: kTextMain, fontSize: 14),
                  decoration: dec('本段光缆型号（如 48芯GYTS，沿线标注并计入材料统计）')),
              const SizedBox(height: 8),
              const Text('本段敷设方式（决定连线颜色）',
                  style: TextStyle(color: kTextSub, fontSize: 11)),
              Row(
                children: [
                  for (final kv in const {
                    0: '默认',
                    1: '架空',
                    2: '埋地',
                    3: '管道'
                  }.entries)
                    Expanded(
                      child: RadioListTile<int>(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        title: Text(kv.value,
                            style: const TextStyle(
                                color: kTextMain, fontSize: 12)),
                        value: kv.key,
                        groupValue: segKind,
                        activeColor: kAccent,
                        onChanged: (v) => setSt(() => segKind = v!),
                      ),
                    ),
                ],
              ),
            ],
            if (isWell) ...[
              const SizedBox(height: 8),
              const Text('管孔（可选）',
                  style: TextStyle(color: kTextSub, fontSize: 11)),
              Row(children: [
                Expanded(
                    child: TextField(
                        controller: holesCtl,
                        keyboardType: TextInputType.number,
                        style: const TextStyle(color: kTextMain, fontSize: 14),
                        decoration: dec('总孔数（如 12）'))),
                const SizedBox(width: 8),
                Expanded(
                    child: TextField(
                        controller: usedCtl,
                        keyboardType: TextInputType.number,
                        style: const TextStyle(color: kTextMain, fontSize: 14),
                        decoration: dec('已占用孔数（如 4）'))),
              ]),
            ],
            if (isTopoBox) ...[
              const SizedBox(height: 8),
              const Text('光分路器分光比（可选，如 1:8 / 1:16 / 1:32）',
                  style: TextStyle(color: kTextSub, fontSize: 11)),
              const SizedBox(height: 4),
              TextField(
                  controller: ratioCtl,
                  style: const TextStyle(color: kTextMain, fontSize: 14),
                  decoration: dec('分光比')),
            ],
          ],
        ),
      ),
    ),
    actions: [
      // 续画分支 / 拖动点位仅对草稿（编辑态）有效；收藏工程里的点点开即可改名/备注/拍照。
      if ((st.mode == AppMode.edit || st.mode == AppMode.view) &&
          sourceCid.isEmpty) ...[
        if (label.typeId != 'text' && label.typeId != 'track')
          darkTextBtn('从此点续画分支', () {
            Navigator.pop(context);
            st.setMode(AppMode.edit);
            st.startRouteFrom(label);
            toast(context,
                '已从「${label.name.isEmpty ? label.type.name : label.name}」开始新分支杆路，继续点地图绘制');
          }, color: kGreen),
        darkTextBtn('拖动点位', () {
          Navigator.pop(context);
          st.draggingLabelId = label.id;
          st.refreshUi();
          toast(context,
              '拖动模式：在地图上点一下，把「${label.name.isEmpty ? label.type.name : label.name}」移到那里');
        }),
      ],
      if (st.hasFix && st.curLat != null && st.curLon != null)
        darkTextBtn('移到当前定位', () {
          label.lat = st.curLat!;
          label.lon = st.curLon!;
          if (sourceCid.isEmpty) {
            st.updateLabel(label);
          } else {
            st.updateOverlayLabel(sourceCid, label);
          }
          Navigator.pop(context);
          toast(context, '已把「${label.name.isEmpty ? label.type.name : label.name}」移到当前定位位置');
        }, color: kGreen),
      darkTextBtn('删除点', () {
        Navigator.pop(context);
        if (sourceCid.isEmpty) {
          st.removeLabel(label);
        } else {
          st.removeOverlayLabel(sourceCid, label);
        }
      }, color: TokC.danger),
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('保存', () {
        label.name = nameCtl.text.trim();
        label.note = noteCtl.text.trim();
        label.segKind = segKind;
        label.splitterRatio = ratioCtl.text.trim();
        label.distLabel = segLabelCtl.text.trim();
        final d = double.tryParse(distCtl.text.trim());
        label.distanceM = (d != null && d > 0) ? d : null;
        final sk = double.tryParse(slackCtl.text.trim());
        label.slackM = (sk != null && sk > 0) ? sk : 0;
        label.segCable = segCableCtl.text.trim();
        label.holes = int.tryParse(holesCtl.text.trim()) ?? 0;
        label.usedHoles = int.tryParse(usedCtl.text.trim()) ?? 0;
        Navigator.pop(context);
        if (sourceCid.isEmpty) {
          st.updateLabel(label);
        } else {
          st.updateOverlayLabel(sourceCid, label);
        }
      }),
    ],
  );
}

// ---- 现场取证照片（奥维标签附件式） ----

/// 属性对话框内的照片缩略图条：拍照/相册挂接，点击看大图，长按删除。
Widget _photoStripSection(BuildContext context, AppState st, MapLabel label,
    List<String> photos, void Function(void Function()) setSt) {
  return Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const SizedBox(height: 8),
      Text('现场取证照片${photos.isEmpty ? '' : ' ${photos.length} 张'}（点缩略图看大图，长按删除）',
          style: const TextStyle(color: kTextSub, fontSize: 11)),
      const SizedBox(height: 6),
      Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
        Expanded(
          child: photos.isEmpty
              ? const Text('尚无照片，可拍照或从相册挂接',
                  style: TextStyle(color: TokC.textHintConst, fontSize: 12))
              : SizedBox(
                  height: 68,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    itemCount: photos.length,
                    separatorBuilder: (_, __) => const SizedBox(width: 6),
                    itemBuilder: (c, i) => GestureDetector(
                      onTap: () => _showPhotoViewer(context, photos[i]),
                      onLongPress: () async {
                        final del = await showDialog<bool>(
                          context: context,
                          builder: (dctx) => AlertDialog(
                            backgroundColor: kPanelBg,
                            title: const Text('删除照片？',
                                style: TextStyle(
                                    color: kTextMain, fontSize: 15)),
                            content: Text('将同时删除照片文件，不可恢复。',
                                style: const TextStyle(
                                    color: kTextSub, fontSize: 12)),
                            actions: [
                              TextButton(
                                  onPressed: () =>
                                      Navigator.pop(dctx, false),
                                  child: const Text('取消')),
                              TextButton(
                                  onPressed: () => Navigator.pop(dctx, true),
                                  child: const Text('删除',
                                      style: TextStyle(
                                          color: TokC.danger))),
                            ],
                          ),
                        );
                        if (del != true) return;
                        await PhotoService.deleteFile(photos[i]);
                        photos.removeAt(i);
                        label.photoPaths = List<String>.from(photos);
                        st.updateLabel(label);
                        setSt(() {});
                      },
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(6),
                        child: FutureBuilder<String>(
                          future: PhotoService.absPath(photos[i]),
                          builder: (c, snap) => snap.hasData
                              ? Image.file(File(snap.data!),
                                  width: 64,
                                  height: 64,
                                  fit: BoxFit.cover,
                                  errorBuilder: (_, __, ___) => Container(
                                      width: 64,
                                      height: 64,
                                      color: TokC.field,
                                      child: const Icon(Icons.broken_image,
                                          color: kTextSub, size: 20)))
                              : Container(
                                  width: 64,
                                  height: 64,
                                  color: TokC.field),
                        ),
                      ),
                    ),
                  ),
                ),
        ),
        IconButton(
          // 桌面无相机：入口降级为「选择图片文件」。
          tooltip: PlatformCaps.hasCamera ? '拍照取证' : '选择图片文件',
          icon: Icon(PlatformCaps.hasCamera ? Icons.photo_camera : Icons.folder_open,
              color: kAccent, size: 22),
          onPressed: () => _pickAndAttachPhoto(
              context, st, label, photos, ImageSource.camera, setSt),
        ),
        IconButton(
          tooltip: '从相册选择',
          icon: const Icon(Icons.photo_library, color: kAccent, size: 22),
          onPressed: () => _pickAndAttachPhoto(
              context, st, label, photos, ImageSource.gallery, setSt),
        ),
      ]),
    ],
  );
}

Future<void> _pickAndAttachPhoto(
    BuildContext context,
    AppState st,
    MapLabel label,
    List<String> photos,
    ImageSource src,
    void Function(void Function()) setSt) async {
  try {
    String? path;
    if (src == ImageSource.camera && !PlatformCaps.hasCamera) {
      // 桌面无相机：降级为「选择图片文件」（file_picker），仍走 PhotoService.importFile。
      final picked = await FilePicker.platform.pickFiles(type: FileType.image);
      if (picked == null || picked.files.isEmpty) return; // 用户取消：静默返回
      final f = picked.files.first;
      path = f.path;
      if ((path == null || path.isEmpty) && f.bytes != null) {
        // 少数平台只给内存字节：落临时文件后走同一条拷贝链路。
        final tmp = File('${Directory.systemTemp.path}/${f.name}');
        await tmp.writeAsBytes(f.bytes!, flush: true);
        path = tmp.path;
      }
    } else {
      final f = await ImagePicker()
          .pickImage(source: src, maxWidth: 2560, imageQuality: 85);
      path = f?.path;
    }
    if (path == null || path.isEmpty) return;
    final rel = await PhotoService.importFile(label.id, path);
    if (rel == null) {
      if (context.mounted) toast(context, '照片保存失败');
      return;
    }
    photos.add(rel);
    label.photoPaths = List<String>.from(photos);
    st.updateLabel(label); // 即时落盘，不等「保存」
    setSt(() {});
  } catch (e) {
    if (context.mounted) toast(context, '获取照片失败：$e');
  }
}

/// 照片大图查看（双指缩放/平移）。
Future<void> _showPhotoViewer(BuildContext context, String relName) async {
  final abs = await PhotoService.absPath(relName);
  if (!context.mounted) return;
  await showDarkDialog(
    context,
    title: '取证照片',
    content: SizedBox(
      height: 340,
      child: InteractiveViewer(
        maxScale: 4,
        child: Center(
          child: Image.file(File(abs),
              fit: BoxFit.contain,
              errorBuilder: (_, __, ___) => const Text('照片文件不存在',
                  style: TextStyle(color: kTextSub))),
        ),
      ),
    ),
    actions: [
      darkTextBtn('关闭', () => Navigator.pop(context), color: kTextSub),
    ],
  );
}

/// 文字标注落点后立即输入内容。
Future<void> showTextPrompt(
    BuildContext context, AppState st, MapLabel label) async {
  final ctl = TextEditingController();
  await showDarkDialog(
    context,
    title: '文字标注',
    content: TextField(
        controller: ctl,
        autofocus: true,
        style: const TextStyle(color: kTextMain, fontSize: 14),
        decoration: dec('输入标注文字（如：这里转角、预留2孔）')),
    actions: [
      darkTextBtn('删除', () {
        st.removeLabel(label);
        Navigator.pop(context);
      }, color: TokC.danger),
      darkTextBtn('确定', () {
        label.name = ctl.text.trim();
        if (label.name.isEmpty) {
          st.removeLabel(label);
        } else {
          st.updateLabel(label);
        }
        Navigator.pop(context);
      }),
    ],
  );
}

/// 独立标记落点后输入名称/备注（三端共用：桌面/安卓/iOS 都走 map_canvas 落点）。
Future<void> showMarkPrompt(
    BuildContext context, AppState st, MapLabel label, String cid) async {
  final nameCtl = TextEditingController(text: label.name);
  final noteCtl = TextEditingController(text: label.note);
  await showDarkDialog(
    context,
    title: '独立标记',
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        TextField(
            controller: nameCtl,
            autofocus: true,
            style: const TextStyle(color: kTextMain, fontSize: 14),
            decoration: dec('名称（如：光交箱位置、预留管孔）')),
        const SizedBox(height: 8),
        TextField(
            controller: noteCtl,
            style: const TextStyle(color: kTextMain, fontSize: 14),
            decoration: dec('备注（可选）')),
      ],
    ),
    actions: [
      darkTextBtn('删除', () {
        st.removeOverlayLabel(cid, label);
        Navigator.pop(context);
      }, color: TokC.danger),
      darkTextBtn('确定', () {
        label.name = nameCtl.text.trim();
        label.note = noteCtl.text.trim();
        if (label.name.isEmpty && label.note.isEmpty) {
          st.removeOverlayLabel(cid, label);
        } else {
          st.updateOverlayLabel(cid, label);
        }
        Navigator.pop(context);
        toast(context, '已保存到收藏夹「标记」');
      }),
    ],
  );
}

// ================= 保存收藏 =================

Future<void> showFinishDialog(BuildContext context, AppState st) async {
  if (st.labels.isEmpty) {
    toast(context, '草稿为空，无需保存');
    return;
  }
  final nameCtl = TextEditingController(text: st.projectName);
  var folder = st.folderId;
  final folders = st.folders;

  await showDarkDialog(
    context,
    title: '保存收藏',
    content: StatefulBuilder(
      builder: (ctx, setSt) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
              controller: nameCtl,
              autofocus: st.projectName.isEmpty,
              style: const TextStyle(color: kTextMain, fontSize: 14),
              decoration: dec('项目名称')),
          const SizedBox(height: 10),
          DropdownButtonFormField<String>(
            value: folders.any((f) => f.id == folder) ? folder : '',
            dropdownColor: TokC.field,
            isExpanded: true,
            style: const TextStyle(color: kTextMain, fontSize: 13),
            decoration: dec('所属文件夹'),
            items: [
              for (final f in folders)
                DropdownMenuItem(value: f.id, child: Text(f.name)),
            ],
            onChanged: (v) => setSt(() => folder = v ?? ''),
          ),
          const SizedBox(height: 10),
          Text('共 ${st.labels.length} 个点 · ${st.editModeName == 'completion' ? '竣工模式' : '设计模式'}',
              style: const TextStyle(color: kTextSub, fontSize: 12)),
        ],
      ),
    ),
    actions: [
      darkTextBtn('新建文件夹', () async {
        final fCtl = TextEditingController();
        var done = false; // 与左栏 _addFolder 同口径：回车/按钮只许建一次
        Future<void> submit() async {
          if (done) return;
          done = true;
          Navigator.pop(context);
          final f = await st.store.addFolder(fCtl.text.trim());
          await st.refreshCollections();
          if (context.mounted) {
            // 重新打开保存对话框并选中新文件夹
            st.folderId = f.id;
            showFinishDialog(context, st);
          }
        }

        await showDarkDialog(context,
            title: '新建文件夹',
            content: TextField(
                controller: fCtl,
                autofocus: true,
                onSubmitted: (_) => submit(),
                style: const TextStyle(color: kTextMain),
                decoration: dec('文件夹名称')),
            actions: [
              darkTextBtn('取消', () => Navigator.pop(context),
                  color: kTextSub),
              darkTextBtn('创建', () => submit(), color: kGreen),
            ]);
      }, color: kGreen),
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('保存', () async {
        st.projectName = nameCtl.text.trim();
        st.folderId = folder;
        Navigator.pop(context);
        // P1-17：持久化异常不抛异常（记入 persistErrors），保存后检查有无新增。
        final errsBefore = st.persistErrors.length;
        try {
          await st.finishCollection();
          if (!context.mounted) return;
          toast(
              context,
              st.persistErrors.length > errsBefore
                  ? '已保存到收藏，但保存可能失败，详见日志'
                  : '已保存到收藏');
        } catch (e) {
          if (context.mounted) toast(context, '保存失败：$e');
        }
      }, color: kGreen),
    ],
  );
}


/// 拓扑连线后选择光缆规格。
Future<void> showCableDialog(
    BuildContext context, AppState st, MapLabel target) async {
  final ctl = TextEditingController(text: target.cableSpec);
  await showDarkDialog(
    context,
    title: '选择连接光缆',
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final c in const ['6芯', '12芯', '24芯', '48芯', '96芯', '144芯'])
              ActionChip(
                label: Text(c, style: const TextStyle(color: kTextMain, fontSize: 12)),
                backgroundColor: TokC.field,
                side: BorderSide.none,
                onPressed: () => ctl.text = c,
              ),
          ],
        ),
        const SizedBox(height: 8),
        TextField(
            controller: ctl,
            style: const TextStyle(color: kTextMain, fontSize: 14),
            decoration: dec('光缆规格（如：架空48芯GYTS-01）')),
      ],
    ),
    actions: [
      darkTextBtn('跳过', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('保存', () {
        target.cableSpec = ctl.text.trim();
        target.cableCores = Topology.parseCores(target.cableSpec);
        st.store.saveCollectionLabels(st.topoCid, st.topoColl);
        Navigator.pop(context);
      }),
    ],
  );
}

/// 续画杆路确认。
Future<void> showContinueRouteDialog(
    BuildContext context, AppState st, MapLabel near) async {
  final nm = near.name.trim().isNotEmpty ? near.name.trim() : near.type.name;
  await showDarkDialog(
    context,
    title: '从 [$nm] 续画杆路？',
    content: const Text(
      '会以此点为起点新建一条杆路线组，之后点地图就是画第二条杆路（分支/另一侧），两点自动连到该起点。',
      style: TextStyle(color: kTextMain, fontSize: 13),
    ),
    actions: [
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('开始续画', () {
        st.startRouteFrom(near);
        Navigator.pop(context);
        toast(context, '已从此点开始新杆路，继续点地图绘制');
      }),
    ],
  );
}

/// 浏览模式长按上下文卡。
Future<void> showContextCard(BuildContext context, AppState st,
    double dispLat, double dispLon) async {
  final w = st.toWgs(dispLat, dispLon);
  await showDarkDialog(
    context,
    title: '位置操作',
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'WGS-84：${w[0].toStringAsFixed(6)}, ${w[1].toStringAsFixed(6)}\n'
          '${GeoConvert.datumName(st.datum)}：${dispLat.toStringAsFixed(6)}, ${dispLon.toStringAsFixed(6)}',
          style: const TextStyle(color: kTextMain, fontSize: 13),
        ),
        const SizedBox(height: 6),
        // 现场高程（Open-Meteo 免 key，按坐标缓存；设计/竣工估塔高、抄平都用得上）
        FutureBuilder<double?>(
          future: fetchElevation(w[0], w[1]),
          builder: (c, snap) {
            String txt;
            if (snap.connectionState != ConnectionState.done) {
              txt = '高程：查询中…';
            } else if (snap.hasData) {
              txt = '高程：约 ${snap.data!.toStringAsFixed(0)} 米';
            } else {
              txt = '高程：查询失败（网络原因）';
            }
            return Text(txt,
                style: const TextStyle(
                    color: Color(0xFF9CCC65), fontSize: 12.5));
          },
        ),
      ],
    ),
    actions: [
      darkTextBtn('复制坐标', () {
        Navigator.pop(context);
        // 剪贴板
        _copyToClipboard('${w[0].toStringAsFixed(6)},${w[1].toStringAsFixed(6)}');
        toast(context, '已复制 WGS-84 坐标');
      }),
      darkTextBtn('在此放「${st.curType.name}」', () {
        Navigator.pop(context);
        st.setMode(AppMode.edit);
        st.addLabelAtWgs(w[0], w[1]);
      }),
      darkTextBtn('关闭', () => Navigator.pop(context), color: kTextSub),
    ],
  );
}

// ---- 高程查询（Open-Meteo Elevation API，免 key；结果按坐标缓存） ----

final Map<String, double> _elevCache = {};

Future<double?> fetchElevation(double lat, double lon) async {
  final key = '${lat.toStringAsFixed(5)},${lon.toStringAsFixed(5)}';
  if (_elevCache.containsKey(key)) return _elevCache[key];
  try {
    final r = await http
        .get(Uri.parse(
            'https://api.open-meteo.com/v1/elevation?latitude=$lat&longitude=$lon'))
        .timeout(const Duration(seconds: 8));
    if (r.statusCode != 200) return null;
    final arr = jsonDecode(r.body)['elevation'];
    if (arr is List && arr.isNotEmpty) {
      final v = (arr.first as num).toDouble();
      _elevCache[key] = v;
      return v;
    }
  } catch (_) {}
  return null;
}

void _copyToClipboard(String text) {
  Clipboard.setData(ClipboardData(text: text));
}


// ================= 拆分域导出 =================
// 导出/导入/CadCraft 联动/图源设置四域对话框已拆到同目录文件，
// 这里统一导出，既有 `import 'ui/dialogs.dart'` 调用点无感。
