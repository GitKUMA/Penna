import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:penna/data/services/archive_store.dart';
import 'package:penna/ui/core/theme.dart';
import 'package:penna/ui/features/studio/chat_pane.dart';
import 'package:penna/ui/features/studio/prompt_pane.dart';
import 'package:penna/ui/features/studio/studio_layout.dart';
import 'package:penna/ui/features/studio/studio_page.dart';
import 'package:penna/ui/features/studio/studio_view_model.dart';
import 'package:penna/ui/features/studio/studio_windows.dart';

import 'fixtures.dart';

// Flutter 测试引擎只接受主视图的 Scene。额外的 View 仍完成真实的布局和交互。
class _ExtraView extends TestFlutterView {
  _ExtraView(TestFlutterView parent, this.viewId)
    : super(
        view: parent,
        platformDispatcher: parent.platformDispatcher,
        display: parent.display,
      );
  @override
  final int viewId;
  @override
  void render(ui.Scene scene, {Size? size}) {}
  @override
  void updateSemantics(ui.SemanticsUpdate update) {}
}

const _channel = MethodChannel('penna/panels');
Finder _key(String id) => find.byKey(ValueKey(id));
Finder _title(String id) => _key('dock-title-$id');
Future<void> _tap(WidgetTester t, Finder target, {bool right = false}) async {
  await t.tap(target, buttons: right ? kSecondaryMouseButton : 1);
  await t.pumpAndSettle();
  expect(t.takeException(), isNull);
}

Future<void> _action(WidgetTester t, Finder target, String action) async {
  await _tap(t, target, right: true);
  await _tap(t, find.text(action));
}

class _Platform {
  final commands = <MethodCall>[];
  int nextId = 1;
  bool reject = false;
  bool available = true;
  Completer<int>? pending;
  Future<Object?> handle(MethodCall call) async {
    commands.add(call);
    if (call.method == 'available') return available;
    if (call.method == 'create') {
      if (reject) throw PlatformException(code: 'no-window');
      return pending == null ? nextId++ : await pending!.future;
    }
    return null;
  }

  Future<void> close(WidgetTester t, int id) async {
    await t.binding.defaultBinaryMessenger.handlePlatformMessage(
      _channel.name,
      _channel.codec.encodeMethodCall(MethodCall('close', id)),
      (_) {},
    );
    await t.pumpAndSettle();
  }
}

Future<StudioViewModel> _page(WidgetTester t, _Platform platform) async {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = const Size(1460, 930);
  addTearDown(t.view.reset);
  final messenger = t.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_channel, platform.handle);
  addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
  final cfg = tempConfig();
  final vm = StudioViewModel(
    config: cfg,
    streamChat: (_) => throw StateError('不应触发对话'),
  );
  addTearDown(vm.dispose);
  final theme = pennaTheme();
  Widget app(Widget home) => MaterialApp(theme: theme, home: home);
  await t.pumpWidget(
    StudioWindows(
      frame: app,
      resolveView: (id) => _ExtraView(t.view, id),
      child: app(
        Scaffold(
          body: StudioPage(
            archive: ArchiveStore(),
            vm: vm,
            config: cfg,
            onOpenSettings: () {},
          ),
        ),
      ),
    ),
  );
  await t.pumpAndSettle();
  return vm;
}

void main() {
  if (!Platform.isWindows) return;

  testWidgets('工作区和聊天浮出、系统关闭、恢复默认时保留同一编辑器', (t) async {
    final platform = _Platform();
    final vm = await _page(t, platform);
    final chat = find.byType(ChatPane);
    final input = t.widget<ChatPane>(chat).input..text = 'pending';
    final state = t.state(chat);
    final draft = find.byType(PromptPane);
    final rect = t.getRect(chat);
    await _action(t, _title('chat'), '浮动窗口');
    expect(View.of(t.element(chat)).viewId, 1);
    expect(t.state(chat), same(state));
    expect(t.widget<ChatPane>(chat).input.text, 'pending');
    await _tap(t, _title('draft'), right: true);
    expect(find.text('浮动窗口'), findsNothing);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    await platform.close(t, 1);
    expect(t.widget<ChatPane>(chat).input, same(input));
    expect(t.state(chat), same(state));
    expect(t.getRect(chat), rect);
    expect(View.of(t.element(chat)).viewId, t.view.viewId);
    expect(
      platform.commands.where((m) => m.method == 'destroy').single.arguments,
      1,
    );
    await _action(t, _title('draft'), '浮动窗口');
    expect(View.of(t.element(draft)).viewId, 2);
    await _action(t, _title('chat'), '恢复默认布局');
    expect(View.of(t.element(draft)).viewId, t.view.viewId);
    expect(input.text, 'pending');
    expect(vm.comfy.jobs, isEmpty);
    expect(StudioLayoutStore(vm.config.dir).read().tabs, hasLength(2));
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('无接口、创建失败、迟到的视图都不移走原面板', (t) async {
    final platform = _Platform()..available = false;
    await _page(t, platform);
    final state = t.state(find.byType(ChatPane));
    await _tap(t, _title('chat'), right: true);
    expect(find.text('浮动窗口'), findsNothing);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    platform.available = true;
    platform.reject = true;
    await _action(t, _title('chat'), '浮动窗口');
    expect(_title('chat'), findsOneWidget);
    platform.reject = false;
    platform.pending = Completer<int>();
    await _action(t, _title('chat'), '浮动窗口');
    await _action(t, _title('draft'), '恢复默认布局');
    platform.pending!.complete(99);
    await t.pumpAndSettle();
    expect(platform.commands.last.method, 'destroy');
    expect(platform.commands.last.arguments, 99);
    expect(t.state(find.byType(ChatPane)), same(state));
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('退出时释放仍然打开的视图', (t) async {
    final platform = _Platform();
    await _page(t, platform);
    await _action(t, _title('chat'), '浮动窗口');
    expect(find.byType(MaterialApp), findsNWidgets(2));
    platform.commands.clear();
    await t.pumpWidget(const SizedBox());
    await t.pumpAndSettle();
    expect(platform.commands.single.method, 'reset');
  });
}
