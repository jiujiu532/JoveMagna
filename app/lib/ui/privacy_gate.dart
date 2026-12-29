import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../core/privacy_controller.dart';
import '../core/theme.dart';

/// 放在 MaterialApp.builder 中，连同弹层、对话框一起遮挡，保留原导航栈。
class PrivacyGate extends StatefulWidget {
  const PrivacyGate({super.key, required this.controller, required this.child});

  final PrivacyController controller;
  final Widget child;

  @override
  State<PrivacyGate> createState() => _PrivacyGateState();
}

class _PrivacyGateState extends State<PrivacyGate> with WidgetsBindingObserver {
  bool _promptOnEntry = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _attach();
  }

  void _attach() {
    _promptOnEntry = true;
    didChangeAppLifecycleState(
      WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed,
    );
  }

  @override
  void didUpdateWidget(PrivacyGate oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.controller != oldWidget.controller) _attach();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final controller = widget.controller;
    final active = state == AppLifecycleState.resumed;
    // 系统认证界面也会触发暂停与恢复，取消认证不能立刻再弹一次。
    if (!active && controller.foreground && !controller.authenticating) {
      _promptOnEntry = true;
    }
    controller.setForeground(active);
  }

  @override
  Future<bool> didPopRoute() async => widget.controller.obscured;

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    return ListenableBuilder(
      listenable: controller,
      child: widget.child,
      builder: (context, child) {
        final hidden = controller.obscured;
        if (_promptOnEntry &&
            controller.ready &&
            controller.locked &&
            controller.foreground &&
            !controller.authenticating) {
          _promptOnEntry = false;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && controller == widget.controller) {
              unawaited(controller.unlock());
            }
          });
        }
        return Stack(
          fit: StackFit.expand,
          children: [
            Offstage(
              offstage: hidden,
              child: ExcludeFocus(
                excluding: hidden,
                child: TickerMode(enabled: !hidden, child: child!),
              ),
            ),
            if (hidden) _PrivacyCover(controller: controller),
          ],
        );
      },
    );
  }
}

class _PrivacyCover extends StatelessWidget {
  const _PrivacyCover({required this.controller});

  final PrivacyController controller;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final failed = controller.loadFailed;
    final pending = !failed && (!controller.ready || controller.authenticating);
    final isShieldOnly = !failed && !controller.locked && controller.ready;

    final IconData badgeIcon = failed
        ? Icons.gpp_maybe_outlined
        : isShieldOnly
        ? Icons.visibility_off_outlined
        : Icons.lock_outline_rounded;

    final String title = failed
        ? '无法读取保护设置'
        : controller.locked
        ? '应用已锁定'
        : 'JoveComic';

    final String subtitle = failed
        ? '为保护本机书库隐私，保护配置恢复前暂停展示页面内容。'
        : pending
        ? (controller.authenticating ? '正在核验设备锁屏凭据…' : '正在准备隐私保护环境…')
        : controller.locked
        ? '请验证系统锁屏凭据，继续浏览书架与阅读内容。'
        : '后台防窥生效中 · 返回前台后自动恢复画面';

    return Material(
      key: const Key('privacy-cover'),
      color: colors.background,
      child: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 340),
              child: JoveSurfaceCard(
                radius: 18,
                padding: const EdgeInsets.fromLTRB(24, 28, 24, 24),
                borderColor: failed
                    ? colors.danger.withValues(alpha: 0.36)
                    : colors.accent.withValues(
                        alpha: colors.isDark ? 0.28 : 0.22,
                      ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 60,
                      height: 60,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: failed
                            ? colors.danger.withValues(
                                alpha: colors.isDark ? 0.14 : 0.10,
                              )
                            : colors.accentContainer,
                        border: Border.all(
                          color: failed
                              ? colors.danger.withValues(alpha: 0.36)
                              : colors.accent.withValues(
                                  alpha: colors.isDark ? 0.44 : 0.28,
                                ),
                          width: 1,
                        ),
                      ),
                      child: Icon(
                        badgeIcon,
                        color: failed
                            ? colors.danger
                            : (colors.isDark
                                  ? colors.accent
                                  : colors.onAccentContainer),
                        size: 27,
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      title,
                      style: TextStyle(
                        fontSize: 19,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.3,
                        color: colors.ink,
                        height: 1.25,
                      ),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      subtitle,
                      style: TextStyle(
                        fontSize: 13,
                        color: colors.muted,
                        height: 1.45,
                      ),
                      textAlign: TextAlign.center,
                    ),
                    if (pending) ...[
                      const SizedBox(height: 20),
                      SizedBox.square(
                        dimension: 24,
                        child: CircularProgressIndicator(
                          strokeWidth: 2.2,
                          color: colors.accent,
                        ),
                      ),
                    ] else if (failed) ...[
                      const SizedBox(height: 20),
                      FilledButton.icon(
                        onPressed: controller.initialize,
                        style: FilledButton.styleFrom(
                          backgroundColor: colors.accent,
                          foregroundColor: colors.onAccent,
                          elevation: 0,
                          minimumSize: const Size(156, 44),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 20,
                            vertical: 11,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                        icon: const Icon(Icons.refresh_rounded, size: 18),
                        label: const Text(
                          '重新加载',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ] else if (controller.locked && controller.foreground) ...[
                      const SizedBox(height: 20),
                      if (controller.error != null)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 16),
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: colors.warning.withValues(
                                alpha: colors.isDark ? 0.12 : 0.09,
                              ),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                color: colors.warning.withValues(alpha: 0.32),
                                width: 0.85,
                              ),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 8,
                              ),
                              child: Text(
                                controller.error!,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: colors.ink,
                                  height: 1.38,
                                ),
                                textAlign: TextAlign.center,
                              ),
                            ),
                          ),
                        ),
                      FilledButton.icon(
                        key: const Key('privacy-unlock'),
                        onPressed: controller.unlock,
                        style: FilledButton.styleFrom(
                          backgroundColor: colors.accent,
                          foregroundColor: colors.onAccent,
                          elevation: 0,
                          minimumSize: const Size(168, 44),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 22,
                            vertical: 11,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                        icon: const Icon(Icons.lock_open_rounded, size: 18),
                        label: const Text(
                          '验证并解锁',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
