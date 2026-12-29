import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'core/core_api.dart';
import 'core/native_bridge.dart';
import 'core/privacy_controller.dart';
import 'core/reading_activity.dart';
import 'core/theme.dart';
import 'ui/privacy_page.dart';
import 'ui/shell_page.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
  runApp(const JoveComicApp());
}

/// JoveComic 正式端应用入口：
/// - 生产环境进程内启动 Go 核心引擎（`libjovecomic_core.so`）并通过随机令牌回环连接；
/// - 自动化测试可直接传入 `injectedApi` 进行零原生库依赖的完整端到端交互验证。
class JoveComicApp extends StatefulWidget {
  const JoveComicApp({
    super.key,
    this.injectedApi,
    this.initialThemeMode = ThemeMode.system,
  });

  final CoreApi? injectedApi;
  final ThemeMode initialThemeMode;

  @override
  State<JoveComicApp> createState() => _JoveComicAppState();
}

class _JoveComicAppState extends State<JoveComicApp> {
  CoreApi? _api;
  PrivacyController? _privacy;
  bool _ownsApi = false;
  String? _bootError;
  late ThemeMode _themeMode = widget.initialThemeMode;
  bool _amoled = false;

  @override
  void initState() {
    super.initState();
    if (widget.injectedApi != null) {
      _api = widget.injectedApi;
    } else {
      unawaited(_bootNativeCore());
    }
  }

  @override
  void dispose() {
    if (_ownsApi) {
      ReadingPolicy.bind(_api!, null);
      _privacy?.dispose();
      _api?.dispose();
    }
    super.dispose();
  }

  Future<void> _bootNativeCore() async {
    setState(() => _bootError = null);
    try {
      final endpoint = await NativeCoreBridge.ensureStarted();
      if (!mounted) return;
      final api = LoopbackCoreApi(endpoint: endpoint);
      final privacy = PrivacyController(api);
      try {
        // 隐私配置就绪前不挂载书架，冷启动不能闪出锁屏下的内容。
        await privacy.initialize();
      } catch (_) {
        privacy.dispose();
        api.dispose();
        rethrow;
      }
      if (!mounted) {
        privacy.dispose();
        api.dispose();
        return;
      }
      ReadingPolicy.bind(
        api,
        ReadingPolicy(
          isPrivate: () => privacy.incognito || privacy.obscured,
          record: privacy.recordReading,
        ),
      );
      setState(() {
        _privacy = privacy;
        _api = api;
        _ownsApi = true;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _bootError = e.toString());
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'JoveComic',
      debugShowCheckedModeBanner: false,
      theme: buildJoveTheme(brightness: Brightness.light),
      darkTheme: buildJoveTheme(brightness: Brightness.dark, amoled: _amoled),
      themeMode: _themeMode,
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      supportedLocales: const <Locale>[Locale('zh', 'CN'), Locale('en', 'US')],
      builder: (context, child) {
        final brightness = Theme.of(context).brightness;
        return AnnotatedRegion<SystemUiOverlayStyle>(
          value: joveSystemUiStyle(brightness),
          child: _privacy == null
              ? child ?? const SizedBox.shrink()
              : PrivacyGate(
                  controller: _privacy!,
                  child: child ?? const SizedBox.shrink(),
                ),
        );
      },
      home: _api != null
          ? ShellPage(
              api: _api!,
              privacy: _privacy,
              themeMode: _themeMode,
              onThemeModeChanged: (mode) => setState(() => _themeMode = mode),
              onAmoledChanged: (bool value) => setState(() => _amoled = value),
            )
          : _BootScaffold(
              error: _bootError,
              onRetry: () => unawaited(_bootNativeCore()),
            ),
    );
  }
}

class _BootScaffold extends StatelessWidget {
  const _BootScaffold({required this.error, required this.onRetry});

  final String? error;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    return Scaffold(
      backgroundColor: colors.background,
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'JoveComic',
                style: TextStyle(
                  fontSize: 24,
                  fontWeight: FontWeight.w800,
                  letterSpacing: -0.6,
                  color: colors.ink,
                ),
              ),
              const SizedBox(height: 14),
              if (error == null) ...[
                const SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(height: 10),
                Text(
                  '正在启动本机核心引擎…',
                  style: TextStyle(fontSize: 13, color: colors.muted),
                ),
              ] else ...[
                Text(
                  error!,
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 13, color: colors.danger),
                ),
                const SizedBox(height: 14),
                FilledButton(onPressed: onRetry, child: const Text('重试启动')),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
