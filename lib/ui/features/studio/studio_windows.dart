import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../l10n/l10n.dart';
import 'studio_layout.dart';

/// 附加视图挂在主 Navigator 之外，让原图、菜单和提示都在各自的窗口出现。
/// 这里只管理 FlutterView 的生命期，内容仍由同一个 StudioDock 提供。
class StudioWindows extends StatefulWidget {
  const StudioWindows({
    super.key,
    required this.child,
    required this.frame,
    this.resolveView,
  });

  final Widget child;
  final Widget Function(Widget home) frame;
  final ui.FlutterView? Function(int id)? resolveView;

  static StudioWindowsState? of(BuildContext context) =>
      context.findAncestorStateOfType<StudioWindowsState>();

  @override
  State<StudioWindows> createState() => StudioWindowsState();
}

class _PanelView {
  _PanelView(this.view, this.content, this.onClose, this.onMenu);

  final ui.FlutterView view;
  final WidgetBuilder content;
  final VoidCallback onClose;
  final void Function(BuildContext, Offset) onMenu;
  final surface = GlobalKey();
}

class StudioWindowsState extends State<StudioWindows> {
  static const _channel = MethodChannel('penna/panels');
  final _views = <StudioPanel, _PanelView>{};
  final _retiring = <ui.FlutterView>{};
  (StudioPanel, Object)? _opening;

  Future<bool> available() async {
    if (!Platform.isWindows) return false;
    try {
      return await _channel.invokeMethod<bool>('available') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Set<StudioPanel> get panels => _views.keys.toSet();
  bool has(StudioPanel panel) => _views.containsKey(panel);

  @override
  void initState() {
    super.initState();
    if (!Platform.isWindows) return;
    _channel.setMethodCallHandler(_event);
    // Dart 完整热重启后，原生运行器可能还在。旧视图不能留作空窗。
    unawaited(_command('reset'));
  }

  @override
  void dispose() {
    _opening = null;
    if (Platform.isWindows) {
      _channel.setMethodCallHandler(null);
      if (_views.isNotEmpty || _retiring.isNotEmpty) {
        unawaited(_command('reset'));
      }
    }
    super.dispose();
  }

  Future<void> _event(MethodCall call) async {
    final arguments = call.arguments;
    if (arguments is List && arguments.isEmpty) return;
    final id = arguments is List ? arguments.first : arguments;
    final panel = _views.values.where((s) => s.view.viewId == id).firstOrNull;
    if (panel == null) return;
    if (call.method == 'close') {
      panel.onClose();
    } else if (call.method == 'menu' &&
        arguments is List &&
        arguments.length == 2 &&
        arguments.last is num) {
      final ctx = panel.surface.currentContext;
      if (ctx == null || ModalRoute.of(ctx)?.isCurrent != true) return;
      final box = ctx.findRenderObject()! as RenderBox;
      final x = (arguments.last as num).clamp(0, 1) * box.size.width;
      panel.onMenu(ctx, box.localToGlobal(Offset(x.toDouble(), 0)));
    }
  }

  Future<bool> open(
    StudioPanel panel, {
    required Size size,
    required double scale,
    required WidgetBuilder content,
    required VoidCallback onClose,
    required void Function(BuildContext, Offset) onMenu,
  }) async {
    if (_opening != null || has(panel)) return false;
    final ticket = _opening = (panel, Object());
    final dispatcher = WidgetsBinding.instance.platformDispatcher;
    try {
      final id = await _channel.invokeMethod<int>('create', [
        dispatcher.engineId,
        '${tr(panel.title)} · Penna',
        (size.width * scale).round(),
        (size.height * scale).round(),
        (panel.minWidth * scale).ceil(),
        (panel.minHeight * scale).ceil(),
      ]);
      if (id == null) throw PlatformException(code: 'no-view');
      if (!mounted || _opening != ticket) {
        await _command('destroy', id);
        return false;
      }
      final view =
          widget.resolveView?.call(id) ??
          dispatcher.views.where((v) => v.viewId == id).firstOrNull;
      if (view == null) {
        await _command('destroy', id);
        throw PlatformException(code: 'no-view');
      }
      final entry = _PanelView(view, content, onClose, onMenu);
      setState(() => _views[panel] = entry);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _views[panel] == entry) bringForward(panel);
      });
      return true;
    } finally {
      if (_opening == ticket) _opening = null;
    }
  }

  /// 先从同一帧的 widget 树移除，再释放原生视图。不能先关 HWND 再等异步重建。
  void remove(StudioPanel panel) {
    if (_opening?.$1 == panel) _opening = null;
    final entry = _views.remove(panel);
    if (entry == null) return;
    // 将面板交还主窗的这一帧，旧视图还需要清空它的渲染和语义树。
    setState(() => _retiring.add(entry.view));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      setState(() => _retiring.remove(entry.view));
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited(_command('destroy', entry.view.viewId));
      });
    });
  }

  void reset() {
    _opening = null;
    for (final panel in panels) {
      remove(panel);
    }
  }

  void bringForward(StudioPanel panel) =>
      unawaited(_command('activate', _views[panel]?.view.viewId ?? 0));

  Future<void> _command(String method, [int? id]) async {
    try {
      await _channel.invokeMethod<void>(method, id);
    } on MissingPluginException {
      // 运行器还没重新编译时，不影响主窗口。创建时会明确报告。
    } on PlatformException catch (e) {
      debugPrint('Penna: $method view $id: ${e.code}');
    }
  }

  @override
  Widget build(BuildContext context) => ViewAnchor(
    view: _views.isEmpty && _retiring.isEmpty
        ? null
        : ViewCollection(
            views: [
              for (final view in _retiring)
                View(
                  key: ValueKey(view.viewId),
                  view: view,
                  child: const SizedBox.shrink(),
                ),
              for (final panel in _views.values)
                View(
                  key: ValueKey(panel.view.viewId),
                  view: panel.view,
                  child: widget.frame(
                    Scaffold(
                      body: Builder(key: panel.surface, builder: panel.content),
                    ),
                  ),
                ),
            ],
          ),
    child: widget.child,
  );
}
