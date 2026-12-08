import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_scope.dart';
import '../core/models.dart';
import '../core/studio_controller.dart';
import '../devices/device_service.dart';
import '../render/multiview.dart';
import '../render/program_view.dart';
import 'theme.dart';
import 'vcast_ui.dart';
import 'video_call.dart';

/// Long-press on the Program: choose where to send it, like OBS's
/// "Fullscreen Projector (Program)" menu. Every connected screen is listed
/// (dock, USB-C, HDMI, wireless), plus fullscreen on the tablet itself.
Future<void> showProjectorMenu(BuildContext context, Offset globalPosition) async {
  final scope = AppScope.of(context);
  final studio = scope.studio;
  final devices = scope.devices;
  final screens = devices.dock.displays;
  final current = devices.dock.display;
  final mode = studio.settings.externalDisplay;
  bool isCurrent(ExternalDisplayInfo d) => current != null && current.id == d.id && current.presenting;

  final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
  final position = RelativeRect.fromRect(globalPosition & const Size(1, 1), Offset.zero & overlay.size);

  PopupMenuItem<VoidCallback> entry(String label, VoidCallback? action,
          {IconData? icon, bool checked = false, Key? key, String? subtitle}) =>
      PopupMenuItem<VoidCallback>(
        key: key,
        value: action,
        enabled: action != null,
        height: subtitle == null ? 44 : 52,
        child: Row(children: [
          Icon(checked ? Icons.check : (icon ?? Icons.circle_outlined), size: 20,
              color: checked ? ObsColors.ok : null),
          const SizedBox(width: 12),
          Flexible(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
              Text(label, overflow: TextOverflow.ellipsis),
              if (subtitle != null)
                Text(subtitle, style: const TextStyle(fontSize: 12, color: ObsColors.textDim)),
            ]),
          ),
        ]),
      );

  void sendTo(ExternalDisplayInfo d, String m) => sendToScreen(studio, d, m);

  final action = await showMenu<VoidCallback>(
    context: context,
    position: position,
    items: [
      const PopupMenuItem<VoidCallback>(
        enabled: false,
        height: 32,
        child: Text('Send Program to…', style: TextStyle(fontSize: 12, color: ObsColors.textDim)),
      ),
      entry('This tablet (fullscreen)', () => openProjector(context),
          icon: Icons.fullscreen, key: const ValueKey('projector-tablet')),
      entry('This tablet: Multiview', () => openMultiviewProjector(context),
          icon: Icons.grid_view, key: const ValueKey('projector-tablet-multiview')),
      if (screens.isEmpty)
        entry('No screen connected', null,
            icon: Icons.desktop_access_disabled_outlined,
            subtitle: 'Plug in a monitor or TV (dock, USB-C or HDMI)')
      else ...[
        const PopupMenuDivider(),
        for (final d in screens) ...[
          entry(
            d.name,
            () => sendTo(d, 'program'),
            key: ValueKey('projector-${d.id}-program'),
            icon: Icons.desktop_windows_outlined,
            checked: isCurrent(d) && mode == 'program',
            subtitle: 'Program · ${d.width}×${d.height}',
          ),
          entry(
            '${d.name}: Multiview',
            () => sendTo(d, 'multiview'),
            key: ValueKey('projector-${d.id}-multiview'),
            icon: Icons.grid_view,
            checked: isCurrent(d) && mode == 'multiview',
          ),
        ],
      ],
      const PopupMenuDivider(),
      entry('Cast to a TV (Vcast)…', () => showVcastCastSheet(context),
          icon: Icons.connected_tv, key: const ValueKey('projector-vcast'),
          subtitle: scope.output.vcast.active
              ? 'Casting · ${scope.output.vcast.viewers} watching'
              : 'Smart TVs (DLNA), Vcast TV, VLC'),
      entry('Show in a web browser…', () => showVcastCastSheet(context, web: true),
          icon: Icons.public, key: const ValueKey('projector-web-view'),
          subtitle: 'Any screen on this Wi-Fi: laptop, phone, TV browser'),
      entry('Send to OBS (Vcast)…', () => showVcastSendSheet(context),
          icon: Icons.send_to_mobile_outlined, key: const ValueKey('projector-vcast-send'),
          subtitle: scope.output.vcastSender.active
              ? 'Sending · ${scope.output.vcastSender.connected} OBS'
              : 'OBS Studio on a computer, Vcast Screen Receiver'),
      entry('Video call…', () => showVideoCallSheet(context),
          icon: Icons.video_call_outlined, key: const ValueKey('projector-video-call'),
          subtitle: 'Zoom, Google Meet, WhatsApp, Telegram'),
      entry('Cast to a wireless screen…', () => startScreenCast(context, 'program'),
          icon: Icons.cast, key: const ValueKey('projector-cast'),
          subtitle: 'Smart TV, Miracast, Smart View or AirPlay'),
      if (current?.presenting == true)
        entry('Stop sending (mirror the tablet)', () => studio.updateSettings((s) => s.externalDisplay = 'mirror'),
            icon: Icons.cancel_presentation_outlined, key: const ValueKey('projector-stop')),
    ],
  );
  action?.call();
}

/// Screen cast: opens the system's casting (Cast / Smart View / wireless
/// display on Android; on iPad, explains Screen Mirroring, which only
/// Control Center can start). A TV connected this way is a screen like any
/// other: it shows [mode] ('program' or 'multiview') as soon as it connects.
Future<void> startScreenCast(BuildContext context, String mode) async {
  final scope = AppScope.of(context);
  scope.studio.updateSettings((s) {
    s.externalDisplay = mode;
    s.externalDisplayId = null;
  });
  final what = mode == 'multiview' ? 'the Multiview' : 'the Program';
  final ios = defaultTargetPlatform == TargetPlatform.iOS;
  final opened = ios ? null : await scope.devices.openScreenCast();
  if (!context.mounted) return;
  if (opened != null) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
      duration: const Duration(seconds: 8),
      content: Text('Pick your TV. When it connects, OBSpad shows $what on it. '
          'Chromecast only mirrors the whole tablet; Miracast and Smart View TVs show $what.'),
    ));
    return;
  }
  await showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      key: const ValueKey('screen-cast-help'),
      title: const Text('Cast to a wireless screen'),
      content: Text(ios
          ? '1. Open Control Center (swipe down from the top-right corner).\n'
              '2. Tap Screen Mirroring and pick your Apple TV or AirPlay TV.\n\n'
              'OBSpad then shows $what on the TV while you keep working on the iPad.'
          : '1. Swipe down twice from the top of the screen for Quick Settings.\n'
              '2. Tap Screen Cast, Smart View or Cast and pick your TV.\n\n'
              'When it connects, OBSpad shows $what on the TV.'),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('OK'))],
    ),
  );
}

/// Shows [mode] ('program' or 'multiview') on connected screen [d].
void sendToScreen(StudioController studio, ExternalDisplayInfo d, String mode) => studio.updateSettings((s) {
      s.externalDisplay = mode;
      s.externalDisplayId = d.id.isEmpty ? null : d.id;
    });

/// Fullscreen Projector on the tablet: just the program, edge to edge.
/// Tap or press back to close.
void openProjector(BuildContext context) {
  Navigator.of(context).push(PageRouteBuilder<void>(
    opaque: true,
    pageBuilder: (_, _, _) => const ProjectorScreen(),
    transitionsBuilder: (_, a, _, child) => FadeTransition(opacity: a, child: child),
  ));
}

/// Fullscreen Multiview on the tablet: Preview, Program and the scenes.
/// Tap a scene to preview it (or switch to it outside Studio Mode); the
/// close button or back exits.
void openMultiviewProjector(BuildContext context) {
  Navigator.of(context).push(PageRouteBuilder<void>(
    opaque: true,
    pageBuilder: (_, _, _) => const MultiviewProjectorScreen(),
    transitionsBuilder: (_, a, _, child) => FadeTransition(opacity: a, child: child),
  ));
}

class MultiviewProjectorScreen extends StatefulWidget {
  const MultiviewProjectorScreen({super.key});

  @override
  State<MultiviewProjectorScreen> createState() => _MultiviewProjectorScreenState();
}

class _MultiviewProjectorScreenState extends State<MultiviewProjectorScreen> {
  @override
  void initState() {
    super.initState();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  }

  @override
  void dispose() {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  void _close() => Navigator.of(context).maybePop();

  @override
  Widget build(BuildContext context) {
    final studio = AppScope.of(context).studio;
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): _close},
      child: Focus(
        autofocus: true,
        child: _body(context, studio),
      ),
    );
  }

  Widget _body(BuildContext context, StudioController studio) {
    return Scaffold(
      key: const ValueKey('multiview-projector'),
      backgroundColor: Colors.black,
      body: Stack(children: [
        Center(
          child: FittedBox(
            child: SizedBox.fromSize(
              size: kMultiviewSize,
              child: Multiview(
                onSceneTap: (s) => studio.selectScene(s.id),
                onSceneTransition: (s) => studio.sendSceneToProgram(s.id),
              ),
            ),
          ),
        ),
        Positioned(
          top: 8,
          right: 8,
          child: SafeArea(
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              ListenableBuilder(
                listenable: studio,
                builder: (context, _) => PopupMenuButton<int>(
                  key: const ValueKey('multiview-layout'),
                  tooltip: 'Multiview layout',
                  initialValue: studio.settings.multiviewScenes,
                  onSelected: (n) => studio.updateSettings((s) => s.multiviewScenes = n),
                  itemBuilder: (_) => [
                    for (final n in OutputSettings.multiviewLayouts)
                      PopupMenuItem(value: n, key: ValueKey('multiview-layout-$n'), child: Text('$n scenes')),
                  ],
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    decoration: BoxDecoration(color: const Color(0x99000000), borderRadius: BorderRadius.circular(20)),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      const Icon(Icons.dashboard_outlined, color: Colors.white, size: 18),
                      const SizedBox(width: 6),
                      Text('${studio.settings.multiviewScenes} scenes', style: const TextStyle(color: Colors.white)),
                    ]),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              IconButton.filledTonal(
                key: const ValueKey('multiview-projector-x'),
                tooltip: 'Close Multiview',
                style: IconButton.styleFrom(backgroundColor: const Color(0x99000000), foregroundColor: Colors.white),
                icon: const Icon(Icons.close),
                onPressed: _close,
              ),
            ]),
          ),
        ),
        // Always visible way back to the studio.
        Positioned(
          top: 8,
          left: 8,
          child: SafeArea(
            child: FilledButton.icon(
              key: const ValueKey('multiview-projector-close'),
              style: FilledButton.styleFrom(
                backgroundColor: ObsColors.accent,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              ),
              icon: const Icon(Icons.arrow_back),
              label: const Text('Back to OBSpad'),
              onPressed: _close,
            ),
          ),
        ),
        Positioned(
          top: 8,
          left: 0,
          right: 0,
          child: SafeArea(
            child: IgnorePointer(
              child: Center(
                child: ListenableBuilder(
                  listenable: studio,
                  builder: (context, _) => Container(
                    margin: const EdgeInsets.only(top: 6),
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    decoration: BoxDecoration(color: const Color(0x99000000), borderRadius: BorderRadius.circular(16)),
                    child: Text(
                      studio.studioMode
                          ? 'Tap a scene: Preview  ·  Double-tap or hold 1s: Program'
                          : 'Tap a scene to switch to it',
                      key: const ValueKey('multiview-hint'),
                      style: const TextStyle(color: Colors.white, fontSize: 12),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ]),
    );
  }
}

class ProjectorScreen extends StatefulWidget {
  const ProjectorScreen({super.key});

  @override
  State<ProjectorScreen> createState() => _ProjectorScreenState();
}

class _ProjectorScreenState extends State<ProjectorScreen> {
  @override
  void initState() {
    super.initState();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  }

  @override
  void dispose() {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final studio = AppScope.of(context).studio;
    return Scaffold(
      backgroundColor: Colors.black,
      body: GestureDetector(
        key: const ValueKey('projector-screen'),
        behavior: HitTestBehavior.opaque,
        onTap: () => Navigator.of(context).maybePop(),
        child: Center(
          child: AspectRatio(
            aspectRatio: studio.settings.canvasWidth / studio.settings.canvasHeight,
            child: const ProgramView(capture: false),
          ),
        ),
      ),
    );
  }
}

