/// Phase 4 设备模板库测试：模板创建、智能编号、选择器。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ovimap/models/device_category.dart';
import 'package:ovimap/models/map_label.dart';
import 'package:ovimap/ui/device_library.dart';

void main() {
  group('createDeviceFromTemplate', () {
    test('按前缀自动编号', () {
      final cat = findCategory('mcab')!;
      final l = createDeviceFromTemplate(
          category: cat, lat: 32.0, lon: 114.0);
      expect(l.name, 'GX-01');
      expect(l.typeId, 'crossbox'); // 映射到 LabelType
      expect(l.lat, 32.0);
      expect(l.extra!['deviceCategory'], 'mcab');
    });

    test('编号避开已有', () {
      final cat = findCategory('mcab')!;
      final existing = [
        MapLabel(typeId: 'crossbox', name: 'GX-01'),
        MapLabel(typeId: 'crossbox', name: 'GX-02'),
      ];
      final l = createDeviceFromTemplate(
          category: cat, lat: 32.0, lon: 114.0, existing: existing);
      expect(l.name, 'GX-03');
    });

    test('自定义名称优先', () {
      final cat = findCategory('pole')!;
      final l = createDeviceFromTemplate(
          category: cat, lat: 32.0, lon: 114.0, customName: '  G-99 ');
      expect(l.name, 'G-99');
      expect(l.typeId, 'concrete');
    });

    test('13 类模板全部可映射', () {
      for (final c in kDeviceLibrary) {
        expect(kCategoryToLabelType.containsKey(c.typeId), true,
            reason: c.typeId);
        final l = createDeviceFromTemplate(
            category: c, lat: 32.0, lon: 114.0);
        // typeId 必须在 LabelType 中可解析（不回退为 pipe 才算映射成功，
        // pipe 本身也是合法值，这里只保证不抛异常且有分类记录）
        expect(l.extra!['deviceCategory'], c.typeId);
      }
    });
  });

  group('showDeviceTemplatePicker widget', () {
    testWidgets('选择模板返回分类', (tester) async {
      DeviceCategory? picked;
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (ctx) => ElevatedButton(
            onPressed: () async {
              picked = await showDeviceTemplatePicker(ctx);
            },
            child: const Text('open'),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(find.text('选择设备模板'), findsOneWidget);
      // 首行模板可见可点
      expect(find.byKey(const ValueKey('tpl_olt')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('tpl_olt')));
      await tester.pumpAndSettle();

      expect(picked, isNotNull);
      expect(picked!.typeId, 'olt');
      expect(picked!.name, 'OLT机房');
    });
  });

}
