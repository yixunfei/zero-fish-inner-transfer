import 'package:flutter/material.dart';

import 'app/appearance.dart';
import 'app/profile.dart' show ProfileRecoveryRequired;
import 'app/transfer_model.dart';
import 'core/models.dart';
import 'ui/chat_page.dart';

void main(List<String> args) {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(ZeroApp(launchPaths: List.unmodifiable(args)));
}

class ZeroApp extends StatefulWidget {
  const ZeroApp({super.key, this.launchPaths = const []});

  final List<String> launchPaths;

  @override
  State<ZeroApp> createState() => _ZeroAppState();
}

class _ZeroAppState extends State<ZeroApp> {
  late Future<TransferModel> _startup;
  TransferModel? _model;
  int _accent = defaultAccent;
  ThemeData _light = _theme(Brightness.light, defaultAccent);
  ThemeData _dark = _theme(Brightness.dark, defaultAccent);

  @override
  void initState() {
    super.initState();
    _startup = _initialize();
  }

  Future<TransferModel> _initialize({bool recoverIdentity = false}) async {
    final model = await TransferModel.initialize(
      launchPaths: widget.launchPaths,
      recoverIdentity: recoverIdentity,
    );
    if (mounted) {
      _model = model;
    } else {
      model.dispose();
    }
    return model;
  }

  Future<void> _confirmIdentityRecovery(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('重建设备身份？'),
        content: const Text('应用会保留原安全存储并创建新身份。之后需要与原设备重新配对。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('重建身份'),
          ),
        ],
      ),
    );
    if (mounted && confirmed == true) {
      setState(() {
        _startup = _initialize(recoverIdentity: true);
      });
    }
  }

  @override
  void dispose() {
    _model?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<TransferModel>(
    future: _startup,
    builder: (context, snapshot) {
      if (snapshot.data case final model?) {
        return ListenableBuilder(
          listenable: model,
          child: ChatWorkspace(model: model),
          builder: (context, child) => _app(
            child!,
            model.profile.themeMode,
            model.profile.appearance.accent,
          ),
        );
      }
      final error = snapshot.connectionState == ConnectionState.done
          ? snapshot.error
          : null;
      return _app(
        Scaffold(
          body: Center(
            child: error == null
                ? const CircularProgressIndicator()
                : Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SelectableText(
                          error is TransferException
                              ? error.message
                              : '无法初始化设备身份或接收服务，请检查数据目录和网络权限',
                        ),
                        const SizedBox(height: 16),
                        FilledButton(
                          onPressed: () => setState(() {
                            _startup = _initialize();
                          }),
                          child: const Text('重试'),
                        ),
                        if (error is ProfileRecoveryRequired)
                          Builder(
                            builder: (context) => TextButton(
                              onPressed: () =>
                                  _confirmIdentityRecovery(context),
                              child: const Text('重建设备身份'),
                            ),
                          ),
                      ],
                    ),
                  ),
          ),
        ),
        ThemeMode.system,
      );
    },
  );

  Widget _app(Widget home, ThemeMode mode, [int accent = defaultAccent]) {
    if (accent != _accent) {
      _accent = accent;
      _light = _theme(Brightness.light, accent);
      _dark = _theme(Brightness.dark, accent);
    }
    return MaterialApp(
      title: 'zero fish inner transfer',
      debugShowCheckedModeBanner: false,
      theme: _light,
      darkTheme: _dark,
      themeMode: mode,
      home: home,
    );
  }
}

ThemeData _theme(Brightness brightness, int accent) {
  final dark = brightness == Brightness.dark;
  final colors =
      ColorScheme.fromSeed(
        seedColor: Color(accent),
        brightness: brightness,
      ).copyWith(
        surface: dark ? const Color(0xff141b23) : const Color(0xfff5f7fa),
        surfaceContainerLowest: dark ? const Color(0xff10161d) : Colors.white,
        surfaceContainer: dark
            ? const Color(0xff202932)
            : const Color(0xfff0f3f6),
        surfaceTint: Colors.transparent,
        onSurface: dark ? const Color(0xffe4eaf0) : const Color(0xff18232c),
        onSurfaceVariant: dark
            ? const Color(0xffaebecb)
            : const Color(0xff4d5c68),
        outlineVariant: dark
            ? const Color(0xff354452)
            : const Color(0xffd9e1e8),
      );
  return ThemeData(
    colorScheme: colors,
    fontFamilyFallback: const ['Microsoft YaHei UI', 'Noto Sans CJK SC'],
    appBarTheme: AppBarTheme(
      backgroundColor: colors.surfaceContainerLowest,
      shape: Border(bottom: BorderSide(color: colors.outlineVariant)),
      scrolledUnderElevation: 0,
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: colors.surfaceContainer,
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
    ),
    dividerTheme: DividerThemeData(color: colors.outlineVariant),
  );
}
