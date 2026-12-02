// 导入对话框（自 dialogs.dart 拆出）：文件导入入口与 GeoJSON 底图导入。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../export/basemap.dart';
import '../export/basemap_file_import.dart';
import '../export/local_basemap.dart';
import '../import/import_model.dart';
import '../import/importer.dart';
import '../import/ovobj_parser.dart';
import '../import/tree_import.dart';
import '../state/app_state.dart';
import '../state/fav_tree_controller.dart';
import 'dialogs.dart';


/// 导入对象文件（KML/KMZ/奥维）→ 收藏夹树（落点 B：保留文件夹层级）。
///
/// 两条入口最终都走**同一条新链路**：
/// `Importer.parseFile`（>10MB 的文件在 isolate 里解析，避免阻塞 UI）
/// → [importParsedResult]（整个树写入包成一条撤销命令）
/// → toast 结果。`FormatException` / `OvobjUnsupportedException` 按具体原因 toast。
///
/// - 「从文件选择…」用系统文件选择器（`file_picker`，SAF，无需存储权限），
///   用户取消静默返回；
/// - 「粘贴/剪贴板」保留（小样本调试用），粘贴内容按 `.kml` 解析。
Future<void> showImportDialog(BuildContext context, AppState st) async {
  final ctl = TextEditingController();

  /// >10MB 在 isolate 里解析，否则当前 isolate 直接解析。
  /// （async 包一层：无论 Importer.parseFile 是同步还是异步返回都能接住。）
  Future<ImportParseResult?> parseImportBytes(
      String fileName, Uint8List bytes) async {
    if (bytes.length > 10 * 1024 * 1024) {
      // bytes / fileName 均可跨 isolate 发送；Importer.parseFile 为静态入口。
      return Isolate.run(() => Importer.parseFile(fileName, bytes));
    }
    return Importer.parseFile(fileName, bytes);
  }

  /// 新链路：解析 → 入树 → toast。解析异常按具体原因 toast。
  Future<void> runImport(String fileName, Uint8List bytes) async {
    final ImportParseResult? parsed;
    try {
      parsed = await parseImportBytes(fileName, bytes);
    } on FormatException catch (e) {
      if (context.mounted) toast(context, '导入失败：${e.message}');
      return;
    } on OvobjUnsupportedException catch (e) {
      if (context.mounted) toast(context, '导入失败：$e');
      return;
    } catch (e) {
      if (context.mounted) toast(context, '导入失败：$e');
      return;
    }
    if (!context.mounted) return;
    if (parsed == null || parsed.isEmpty) {
      toast(context, '解析失败：未找到有效的要素');
      return;
    }
    final FavTreeController tree;
    try {
      tree = Provider.of<FavTreeController>(context, listen: false);
    } catch (e) {
      toast(context, '导入失败：收藏夹控制器不可用（$e）');
      return;
    }
    final r = await importParsedResult(tree, parsed,
        parentId: tree.treeSelectedFolderId);
    if (!context.mounted) return;
    if (!r.ok) {
      toast(context, '导入失败：写入收藏夹时出错');
      return;
    }
    toast(context,
        '已导入：${r.folderCount} 个文件夹 · ${r.projectCount} 个工程 · ${r.pointCount} 点 · ${r.lineCount} 线；可撤销回退');
    for (final w in parsed.warnings) {
      toast(context, w);
    }
  }

  await showDarkDialog(
    context,
    title: '导入对象文件（KML/KMZ/奥维）',
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
            '支持 KML / KMZ（Google Earth）与奥维地图文件（.ovkml / .ovkmz / .ovjsn / .ovobj；'
            'ovobj 仅可靠支持点要素）。导入到收藏夹树，保留文件夹层级；'
            '整个导入为一条撤销命令，可一键回退。',
            style: TextStyle(color: kTextSub, fontSize: 11)),
        const SizedBox(height: 8),
        TextField(
          controller: ctl,
          maxLines: 6,
          style: const TextStyle(
              color: kTextMain, fontSize: 11, fontFamily: 'monospace'),
          decoration: dec('粘贴 KML 全文，或点下方「读取剪贴板」（小样本调试用）；大文件请点「从文件选择…」'),
        ),
      ],
    ),
    actions: [
      darkTextBtn('从文件选择…', () async {
        // —— 系统文件选择器（SAF）：过滤导入格式，不申请任何存储权限 ——
        FilePickerResult? picked;
        try {
          picked = await FilePicker.platform.pickFiles(
            type: FileType.custom,
            allowedExtensions: const [
              'kml',
              'kmz',
              'ovkml',
              'ovkmz',
              'ovjsn',
              'ovobj'
            ],
            // 只取路径（大文件避免 withData 在内存里多拷贝一层），下面按路径读字节。
            withData: false,
          );
        } catch (e) {
          if (context.mounted) toast(context, '打开文件选择器失败：$e');
          return;
        }
        // 用户取消：picked == null → 静默返回，**不报错**。
        if (picked == null || picked.files.isEmpty) return;
        final f = picked.files.first;
        final path = f.path;
        if (path == null || path.isEmpty) {
          if (context.mounted) toast(context, '读取失败：无法获取所选文件的内容');
          return;
        }
        final Uint8List bytes;
        try {
          bytes = await File(path).readAsBytes();
        } catch (e) {
          if (context.mounted) toast(context, '读取失败：$e');
          return;
        }
        if (context.mounted) Navigator.pop(context);
        await runImport(f.name, bytes);
      }, color: kGreen),
      darkTextBtn('读取剪贴板', () async {
        final data = await Clipboard.getData('text/plain');
        final t = data?.text ?? '';
        if (t.trim().isEmpty) {
          if (context.mounted) toast(context, '剪贴板为空');
          return;
        }
        ctl.text = t;
        if (context.mounted) toast(context, '已读入剪贴板内容，点「解析并导入」');
      }),
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('解析并导入', () async {
        final raw = ctl.text.trim();
        if (raw.isEmpty) {
          toast(context, '请先粘贴 KML 文本');
          return;
        }
        if (context.mounted) Navigator.pop(context);
        // 粘贴内容按 .kml 解析。
        await runImport('pasted.kml', Uint8List.fromList(utf8.encode(raw)));
      }),
    ],
  );
}


/// 导入本地开源矢量底图（GeoJSON）：**从文件选择**（系统选择器 SAF）或**粘贴/剪贴板**，
/// 解析后交给 DXF 导出离线复用。
///
/// **两种入口并存**：
/// - 「从文件选择…」用系统文件选择器（`file_picker`）直接选本地 `.geojson/.json`，
///   适合大文件（如整市十余 MB 底图）——粘贴方式对这类文件不现实；
///   SAF 走系统选择器**不需要任何存储权限**（Android 11+ 分区存储友好）。
/// - 「粘贴/剪贴板」沿用既有零依赖交互，小样本/快速调试更方便。
///
/// 两条入口最终都走**同一条落盘路径**（[GeoJsonImporter.parse] → [LocalBasemapStore.save]），
/// 口径完全一致。
///
/// 返回解析成功的 [BasemapData]（取消/失败返回 null）。
Future<BasemapData?> showImportGeoJsonDialog(BuildContext context) async {
  final ctl = TextEditingController();
  BasemapData? result;

  // 现状：当前是否已导入 + 元信息（要素数/来源/导入时间），让用户决定是否覆盖。
  final curStore = await LocalBasemapStore.open();
  final curMeta = curStore.meta();
  final hasCur = curStore.exists() && curMeta.isNotEmpty;
  if (!context.mounted) return null;

  await showDarkDialog(
    context,
    title: '导入本地开源矢量底图（GeoJSON）',
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
            '两种方式任选：点「从文件选择…」用系统选择器选本地 .geojson/.json；'
            '或把 GeoJSON 全文粘贴到下方。Polygon=建筑、LineString=道路、Point=地名，'
            '坐标按 WGS-84（[经度, 纬度]）。导入后写入项目目录，无网也能出带底图的图。',
            style: TextStyle(color: kTextSub, fontSize: 11)),
        if (hasCur) ...[
          const SizedBox(height: 6),
          Text(
              '当前已导入：道路 ${curMeta['roads'] ?? 0} · 建筑 ${curMeta['buildings'] ?? 0} · '
              '地名 ${curMeta['places'] ?? 0}'
              '${(curMeta['sourceName'] as String?)?.isNotEmpty == true ? '（${curMeta['sourceName']}）' : ''}'
              '${_fmtMetaTime(curMeta['savedAt'])}',
              style: const TextStyle(color: kGreen, fontSize: 11)),
        ],
        const SizedBox(height: 8),
        TextField(
          controller: ctl,
          maxLines: 8,
          style: const TextStyle(
              color: kTextMain, fontSize: 11, fontFamily: 'monospace'),
          decoration: dec('粘贴 GeoJSON 全文，或点下方「读取剪贴板」；也可点「从文件选择…」'),
        ),
      ],
    ),
    actions: [
      darkTextBtn('从文件选择…', () async {
        // —— 系统文件选择器（SAF）：过滤 .geojson/.json，且不申请任何存储权限 ——
        FilePickerResult? picked;
        try {
          picked = await FilePicker.platform.pickFiles(
            type: FileType.custom,
            allowedExtensions: const ['geojson', 'json'],
            // 大文件只取路径，避免 withData 把整份数据在内存里多拷贝一层。
            withData: false,
          );
        } catch (e) {
          if (context.mounted) toast(context, '打开文件选择器失败：$e');
          return;
        }
        // 用户取消：picked == null → 静默返回，**不报错**。
        if (picked == null || picked.files.isEmpty) return;
        final f = picked.files.first;
        try {
          final BasemapData bm;
          final path = f.path;
          if (path != null && path.isNotEmpty) {
            bm = await BasemapFileImporter.importFromPath(path,
                sourceName: f.name);
          } else if (f.bytes != null) {
            // 少数平台只给 content://（无本地路径）：回退读字节解码。
            bm = await BasemapFileImporter.importFromBytes(f.bytes!,
                sourceName: f.name);
          } else {
            if (context.mounted) toast(context, '读取失败：无法获取所选文件的内容');
            return;
          }
          result = bm;
          if (context.mounted) Navigator.pop(context);
          if (context.mounted) {
            toast(context,
                '已导入：道路 ${bm.roads.length} · 建筑 ${bm.buildings.length} · 地名 ${bm.places.length}（项目级离线复用）');
          }
        } on FormatException catch (e) {
          if (context.mounted) toast(context, '所选文件不是有效的 GeoJSON：${e.message}');
        } on BasemapImportException catch (e) {
          if (context.mounted) toast(context, e.message);
        } catch (e) {
          if (context.mounted) toast(context, '导入失败：$e');
        }
      }, color: kGreen),
      darkTextBtn('读取剪贴板', () async {
        final data = await Clipboard.getData('text/plain');
        final t = data?.text ?? '';
        if (t.trim().isEmpty) {
          if (context.mounted) toast(context, '剪贴板为空');
          return;
        }
        ctl.text = t;
        if (context.mounted) toast(context, '已读入剪贴板内容，点「解析并导入」');
      }),
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('解析并导入', () async {
        final raw = ctl.text.trim();
        if (raw.isEmpty) {
          toast(context, '请先粘贴 GeoJSON 文本');
          return;
        }
        final BasemapData bm;
        try {
          bm = GeoJsonImporter.parse(raw);
        } catch (e) {
          toast(context, '解析失败：$e');
          return;
        }
        try {
          await BasemapFileImporter.importFromText(raw,
              sourceName: 'imported.geojson');
        } catch (e) {
          if (context.mounted) toast(context, '保存失败：$e');
          return;
        }
        result = bm;
        if (context.mounted) Navigator.pop(context);
        if (context.mounted) {
          toast(context,
              '已导入：道路 ${bm.roads.length} · 建筑 ${bm.buildings.length} · 地名 ${bm.places.length}（项目级离线复用）');
        }
      }),
    ],
  );
  return result;
}

/// 把本地底图元信息里的 `savedAt`（毫秒时间戳）格式化为「（YYYY-MM-DD HH:MM 导入）」；
/// 缺失/非法时返回空串（不显示）。
String _fmtMetaTime(dynamic savedAt) {
  if (savedAt is! int || savedAt <= 0) return '';
  final d = DateTime.fromMillisecondsSinceEpoch(savedAt);
  String p(int v) => v.toString().padLeft(2, '0');
  return '（${d.year}-${p(d.month)}-${p(d.day)} ${p(d.hour)}:${p(d.minute)} 导入）';
}

