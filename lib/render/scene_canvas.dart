import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

import '../vcast/vcast_receiver.dart';
import '../teleport/teleport_input.dart';
import '../app_scope.dart';
import '../browser/browser_source.dart';
import '../core/models.dart';
import '../live/rtmp_input_service.dart';
import '../ndi/ndi_input.dart';
import '../ui/theme.dart';
import 'filter_view.dart';
import 'platform_media.dart';
import 'slideshow.dart';

/// Renders a scene at full canvas resolution (e.g. 1920x1080 logical px).
/// Wrap in a FittedBox to display it at any size.
class SceneCanvas extends StatelessWidget {
  const SceneCanvas({
    super.key,
    required this.scene,
    this.showPlaceholders = true,
    this.start = 0,
    this.end,
    this.transparent = false,
  });

  final Scene scene;

  /// Only draw items in [start, end) (bottom-most first). Used to split a
  /// scene into layers below and above a Screen Capture item.
  final int start;
  final int? end;

  /// No black canvas background (for the layer above the screen).
  final bool transparent;

  /// Draw hints for sources that have no content yet (no image picked,
  /// camera missing). Turned off for the program output.
  final bool showPlaceholders;

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    final studio = scope.studio;
    final cw = studio.settings.canvasWidth.toDouble();
    final ch = studio.settings.canvasHeight.toDouble();
    return SizedBox(
      width: cw,
      height: ch,
      child: ClipRect(
        child: ColoredBox(
          color: transparent ? Colors.transparent : Colors.black,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              for (final item in scene.items.sublist(start, end ?? scene.items.length))
                if (item.visible)
                  if (studio.sourceById(item.sourceId) case final source? when source.type.isVisual)
                    SceneItemView(
                      key: ValueKey(item.id),
                      item: item,
                      source: source,
                      showPlaceholder: showPlaceholders,
                    ),
            ],
          ),
        ),
      ),
    );
  }
}

class SceneItemView extends StatelessWidget {
  const SceneItemView({super.key, required this.item, required this.source, required this.showPlaceholder});

  final SceneItem item;
  final Source source;
  final bool showPlaceholder;

  @override
  Widget build(BuildContext context) {
    final t = item.transform;
    Widget child = applySourceFilters(source, SourceRenderer(source: source, fit: t.fit, showPlaceholder: showPlaceholder));

    // Crop: show only the inner part of the source, scaled to the box.
    if (t.cropLeft > 0 || t.cropTop > 0 || t.cropRight > 0 || t.cropBottom > 0) {
      // Never crop away more than 90% of a side pair.
      final fx = math.max(0.1, 1 - t.cropLeft - t.cropRight);
      final fy = math.max(0.1, 1 - t.cropTop - t.cropBottom);
      final fullW = t.width / fx, fullH = t.height / fy;
      child = ClipRect(
        child: OverflowBox(
          alignment: Alignment.topLeft,
          minWidth: fullW,
          maxWidth: fullW,
          minHeight: fullH,
          maxHeight: fullH,
          child: Transform.translate(
            offset: Offset(-t.cropLeft * fullW, -t.cropTop * fullH),
            child: SizedBox(width: fullW, height: fullH, child: child),
          ),
        ),
      );
    }

    if (t.flipH || t.flipV) {
      child = Transform(
        alignment: Alignment.center,
        transform: Matrix4.diagonal3Values(t.flipH ? -1 : 1, t.flipV ? -1 : 1, 1),
        child: child,
      );
    }

    if (!item.color.isNeutral) {
      child = ColorFiltered(colorFilter: ColorFilter.matrix(item.color.toMatrix()), child: child);
    }

    if (t.rotation != 0) {
      child = Transform.rotate(angle: t.rotation * math.pi / 180, child: child);
    }

    return Positioned(
      left: t.x,
      top: t.y,
      width: math.max(1, t.width),
      height: math.max(1, t.height),
      child: child,
    );
  }
}

BoxFit _boxFit(FitMode f) => switch (f) {
      FitMode.stretch => BoxFit.fill,
      FitMode.contain => BoxFit.contain,
      FitMode.cover => BoxFit.cover,
    };

/// Draws the pixels of a single source.
class SourceRenderer extends StatelessWidget {
  const SourceRenderer({super.key, required this.source, required this.fit, this.showPlaceholder = true});

  final Source source;
  final FitMode fit;
  final bool showPlaceholder;

  @override
  Widget build(BuildContext context) {
    final s = source.settings;
    switch (source.type) {
      case SourceType.color:
        return ColoredBox(color: Color(s['color'] as int));
      case SourceType.text:
        return _TextSource(settings: s);
      case SourceType.image:
        final path = s['path'] as String? ?? '';
        if (path.isEmpty) return _placeholder(Icons.image_outlined, 'Tap ⚙ to choose an image');
        return imageFromPath(path, fit: _boxFit(fit));
      case SourceType.imageSlideShow:
        return SlideShowView(
          source: source,
          fit: _boxFit(fit),
          placeholder: _placeholder(Icons.collections_outlined, 'Tap ⚙ to add images'),
        );
      case SourceType.browser:
        return _BrowserSource(source: source, fit: _boxFit(fit), showPlaceholder: showPlaceholder);
      case SourceType.camera:
        return _CameraSource(source: source, fit: _boxFit(fit), showPlaceholder: showPlaceholder);
      case SourceType.media:
        return _MediaSource(source: source, fit: _boxFit(fit), showPlaceholder: showPlaceholder);
      case SourceType.networkVideo:
        return _NetworkVideoSource(source: source, fit: _boxFit(fit), showPlaceholder: showPlaceholder);
      case SourceType.usbVideo:
        return _UsbVideoSource(source: source, fit: _boxFit(fit), showPlaceholder: showPlaceholder);
      case SourceType.ndiInput:
        return _NdiInputSource(source: source, fit: _boxFit(fit), showPlaceholder: showPlaceholder);
      case SourceType.rtmpInput:
        return _RtmpInputSource(source: source, fit: _boxFit(fit), showPlaceholder: showPlaceholder);
      case SourceType.vcastReceiver:
        return _VcastReceiverSource(source: source, fit: _boxFit(fit), showPlaceholder: showPlaceholder);
      case SourceType.teleportInput:
        return _TeleportInputSource(source: source, fit: _boxFit(fit), showPlaceholder: showPlaceholder);
      case SourceType.screen:
        return showPlaceholder ? ScreenSourceCard(source: source) : const ColoredBox(color: Colors.black);
      case SourceType.audioInput:
      case SourceType.audioOutput:
      case SourceType.networkMic:
        return const SizedBox.shrink();
      case SourceType.scene:
        return _NestedSceneSource(source: source, showPlaceholder: showPlaceholder);
      case SourceType.plugin:
        return _PluginSource(source: source, fit: _boxFit(fit), showPlaceholder: showPlaceholder);
    }
  }

  Widget _placeholder(IconData icon, String text) =>
      showPlaceholder ? SourcePlaceholder(icon: icon, label: source.name, hint: text) : const SizedBox.expand();
}

/// Latest snapshot of a Browser source's page.
class _BrowserSource extends StatelessWidget {
  const _BrowserSource({required this.source, required this.fit, required this.showPlaceholder});

  final Source source;
  final BoxFit fit;
  final bool showPlaceholder;

  @override
  Widget build(BuildContext context) {
    final service = BrowserSourceService.instance;
    final feed = service.feed(source.id);
    Widget placeholder(String hint) => showPlaceholder
        ? SourcePlaceholder(icon: Icons.language, label: source.name, hint: hint)
        : const SizedBox.expand();
    if (feed == null) {
      if (!service.supported) return placeholder('Browser sources run in the Android and iPad apps');
      final url = source.settings['url'] as String? ?? '';
      return placeholder(url.isEmpty ? 'Tap ⚙ to enter a URL' : 'Loading…');
    }
    return ListenableBuilder(
      listenable: feed,
      builder: (context, _) {
        final img = feed.image;
        if (img == null) return placeholder(feed.error ?? 'Loading ${source.settings['url']}…');
        return RawImage(image: img, fit: fit, filterQuality: FilterQuality.medium);
      },
    );
  }
}

class SourcePlaceholder extends StatelessWidget {
  const SourcePlaceholder({super.key, required this.icon, required this.label, this.hint});

  final IconData icon;
  final String label;
  final String? hint;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFF15171C),
        border: Border.all(color: ObsColors.border, width: 4),
      ),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Padding(
          padding: const EdgeInsets.all(40),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 160, color: ObsColors.textDim),
              const SizedBox(height: 16),
              Text(label, style: const TextStyle(fontSize: 56, color: ObsColors.text)),
              if (hint != null)
                Text(hint!, style: const TextStyle(fontSize: 36, color: ObsColors.textDim)),
            ],
          ),
        ),
      ),
    );
  }
}

class _TextSource extends StatelessWidget {
  const _TextSource({required this.settings});

  final Map<String, dynamic> settings;

  @override
  Widget build(BuildContext context) {
    final text = settings['text'] as String? ?? '';
    final size = (settings['fontSize'] as num?)?.toDouble() ?? 96;
    final color = Color(settings['color'] as int? ?? 0xFFFFFFFF);
    final align = switch (settings['align']) {
      'left' => TextAlign.left,
      'right' => TextAlign.right,
      _ => TextAlign.center,
    };
    final base = TextStyle(
      fontSize: size,
      height: 1.15,
      fontWeight: (settings['bold'] as bool? ?? false) ? FontWeight.bold : FontWeight.normal,
      fontStyle: (settings['italic'] as bool? ?? false) ? FontStyle.italic : FontStyle.normal,
    );
    final bg = Color(settings['background'] as int? ?? 0);
    Widget t = Text(text, textAlign: align, style: base.copyWith(color: color));
    if (settings['outline'] as bool? ?? false) {
      t = Stack(
        children: [
          Text(
            text,
            textAlign: align,
            style: base.copyWith(
              foreground: Paint()
                ..style = PaintingStyle.stroke
                ..strokeWidth = math.max(2, size / 14)
                ..strokeJoin = StrokeJoin.round
                ..color = Color(settings['outlineColor'] as int? ?? 0xFF000000),
            ),
          ),
          t,
        ],
      );
    }
    return ColoredBox(
      color: bg,
      child: FittedBox(fit: BoxFit.contain, child: t),
    );
  }
}

class _CameraSource extends StatelessWidget {
  const _CameraSource({required this.source, required this.fit, required this.showPlaceholder});

  final Source source;
  final BoxFit fit;
  final bool showPlaceholder;

  @override
  Widget build(BuildContext context) {
    final cams = AppScope.of(context).cameras;
    return ListenableBuilder(
      listenable: cams,
      builder: (context, _) {
        final lens = source.settings['lens'] as String? ?? 'front';
        final c = cams.controllerFor(lens);
        if (c == null) {
          if (!showPlaceholder) return const ColoredBox(color: Colors.black);
          final err = cams.errorFor(lens);
          return SourcePlaceholder(
            icon: Icons.videocam_outlined,
            label: source.name,
            hint: err ?? 'Starting camera…',
          );
        }
        // previewSize is reported in sensor (landscape) orientation.
        final ps = c.value.previewSize ?? const Size(1280, 720);
        var w = math.max(ps.width, ps.height), h = math.min(ps.width, ps.height);
        // CameraPreview rotates the texture to match the device orientation.
        if (!kIsWeb && MediaQuery.orientationOf(context) == Orientation.portrait) (w, h) = (h, w);
        Widget preview = SizedBox(width: w, height: h, child: CameraPreview(c));
        final mirror = (source.settings['mirror'] as bool? ?? false) &&
            c.description.lensDirection == CameraLensDirection.front;
        if (mirror) {
          preview = Transform(
            alignment: Alignment.center,
            transform: Matrix4.diagonal3Values(-1, 1, 1),
            child: preview,
          );
        }
        return ClipRect(child: FittedBox(fit: fit, child: preview));
      },
    );
  }
}

class _MediaSource extends StatelessWidget {
  const _MediaSource({required this.source, required this.fit, required this.showPlaceholder});

  final Source source;
  final BoxFit fit;
  final bool showPlaceholder;

  @override
  Widget build(BuildContext context) {
    final media = AppScope.of(context).media;
    return ListenableBuilder(
      listenable: media,
      builder: (context, _) {
        final c = media.controllerFor(source.id);
        if (c == null) {
          if (!showPlaceholder) return const SizedBox.expand();
          final path = source.settings['path'] as String? ?? '';
          return SourcePlaceholder(
            icon: Icons.movie_outlined,
            label: source.name,
            hint: media.errors[source.id] ?? (path.isEmpty ? 'Tap ⚙ to choose a video' : 'Loading…'),
          );
        }
        final size = c.value.size;
        return ClipRect(
          child: FittedBox(
            fit: fit,
            child: SizedBox(width: size.width, height: size.height, child: VideoPlayer(c)),
          ),
        );
      },
    );
  }
}

/// On-screen stand-in for a Screen Capture source. The real screen pixels are
/// composited natively into the output (they keep flowing while you use other
/// apps), so the editor shows status and a start button instead of a
/// recursive mirror of this app.
class ScreenSourceCard extends StatelessWidget {
  const ScreenSourceCard({super.key, required this.source});

  final Source source;

  @override
  Widget build(BuildContext context) {
    final out = AppScope.of(context).output;
    return ListenableBuilder(
      listenable: out,
      builder: (context, _) {
        final st = out.screenState;
        return Container(
          decoration: BoxDecoration(
            color: const Color(0xFF15171C),
            border: Border.all(color: st.active ? ObsColors.ok : ObsColors.border, width: 6),
          ),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Padding(
              padding: const EdgeInsets.all(48),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(st.active ? Icons.screen_share : Icons.screen_share_outlined,
                      size: 160, color: st.active ? ObsColors.ok : ObsColors.textDim),
                  const SizedBox(height: 16),
                  Text(source.name, style: const TextStyle(fontSize: 56, color: ObsColors.text)),
                  const SizedBox(height: 8),
                  Text(
                    st.active
                        ? 'Capturing your screen. Switch to any app: it streams live.'
                        : (st.error ?? 'Screen capture is off'),
                    style: const TextStyle(fontSize: 36, color: ObsColors.textDim),
                  ),
                  if (!st.active && out.screenCaptureSupported)
                    const Text(
                      'Tap ▶ next to it in Sources to start',
                      style: TextStyle(fontSize: 36, color: ObsColors.textDim),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Pixels produced by a script plugin (drawn by the plugin on its canvas in
/// the sandbox, delivered as images).
class _PluginSource extends StatelessWidget {
  const _PluginSource({required this.source, required this.fit, required this.showPlaceholder});

  final Source source;
  final BoxFit fit;
  final bool showPlaceholder;

  @override
  Widget build(BuildContext context) {
    final plugins = AppScope.of(context).plugins;
    return ValueListenableBuilder<ui.Image?>(
      valueListenable: plugins.frameFor(source.id),
      builder: (context, image, _) {
        if (image != null) return RawImage(image: image, fit: fit, filterQuality: FilterQuality.medium);
        if (!showPlaceholder) return const SizedBox.expand();
        final pluginId = source.settings['plugin'] as String? ?? '';
        final plugin = plugins.plugin(pluginId);
        final String hint;
        if (!plugins.supported) {
          hint = 'Plugins run in the Android and iPad apps';
        } else if (plugin == null) {
          hint = 'Plugin "$pluginId" is not installed';
        } else if (!plugins.isEnabled(pluginId)) {
          hint = 'Plugin "${plugin.manifest.name}" is disabled';
        } else {
          hint = plugins.instanceErrors[source.id] ?? 'Starting…';
        }
        return SourcePlaceholder(icon: Icons.extension_outlined, label: source.name, hint: hint);
      },
    );
  }
}

/// HDMI capture card / webcam on USB OTG, drawn from a native GPU texture.
class _UsbVideoSource extends StatelessWidget {
  const _UsbVideoSource({required this.source, required this.fit, required this.showPlaceholder});

  final Source source;
  final BoxFit fit;
  final bool showPlaceholder;

  @override
  Widget build(BuildContext context) {
    final devices = AppScope.of(context).devices;
    return ListenableBuilder(
      listenable: devices,
      builder: (context, _) {
        final v = devices.usbVideo;
        if (v != null) {
          return ClipRect(
            child: FittedBox(
              fit: fit,
              child: SizedBox(
                width: v.width.toDouble(),
                height: v.height.toDouble(),
                child: Texture(textureId: v.textureId),
              ),
            ),
          );
        }
        if (!showPlaceholder) return const ColoredBox(color: Colors.black);
        final String hint;
        if (!devices.supported) {
          hint = 'USB video works in the Android and iPad apps';
        } else if (devices.usbError != null) {
          hint = devices.usbError!;
        } else if (devices.usbOpening) {
          hint = 'Opening… (allow USB access if asked)';
        } else if (devices.usbCameras.isEmpty) {
          hint = 'Plug in a capture card or webcam (USB OTG / USB-C)';
        } else {
          hint = 'Starting…';
        }
        return SourcePlaceholder(icon: Icons.usb, label: source.name, hint: hint);
      },
    );
  }
}

/// A phone camera (DroidCam / IP Webcam), IP camera or stream over Wi-Fi.
class _NetworkVideoSource extends StatelessWidget {
  const _NetworkVideoSource({required this.source, required this.fit, required this.showPlaceholder});

  final Source source;
  final BoxFit fit;
  final bool showPlaceholder;

  @override
  Widget build(BuildContext context) {
    final service = AppScope.of(context).networkVideo;
    return ListenableBuilder(
      listenable: service,
      builder: (context, _) {
        final feed = service.feed(source.id);
        final player = feed?.player;
        if (player != null && player.value.isInitialized) {
          final size = player.value.size;
          return ClipRect(
            child: FittedBox(
              fit: fit,
              child: SizedBox(width: size.width, height: size.height, child: VideoPlayer(player)),
            ),
          );
        }
        Widget placeholder() {
          if (!showPlaceholder) return const ColoredBox(color: Colors.black);
          final String hint;
          if (!service.supported) {
            hint = 'Network video works in the Android and iPad apps';
          } else if (feed == null) {
            hint = 'Tap ⚙ and enter the phone or camera address';
          } else if (feed.error != null) {
            hint = feed.error!;
          } else {
            hint = 'Connecting to ${feed.url}…';
          }
          return SourcePlaceholder(icon: Icons.wifi_tethering, label: source.name, hint: hint);
        }

        if (feed == null) return placeholder();
        return ValueListenableBuilder<ui.Image?>(
          valueListenable: feed.frame,
          builder: (context, image, _) => image == null
              ? placeholder()
              : RawImage(image: image, fit: fit, filterQuality: FilterQuality.medium),
        );
      },
    );
  }
}

/// An NDI® Source: the latest frame from the sender.
class _NdiInputSource extends StatelessWidget {
  const _NdiInputSource({required this.source, required this.fit, required this.showPlaceholder});

  final Source source;
  final BoxFit fit;
  final bool showPlaceholder;

  @override
  Widget build(BuildContext context) {
    final service = AppScope.of(context).liveInputs.ndi;
    return ListenableBuilder(
      listenable: service,
      builder: (context, _) {
        final feed = service.feed(source.id);
        Widget placeholder() {
          if (!showPlaceholder) return const ColoredBox(color: Colors.black);
          final name = source.settings['ndiName'] as String? ?? '';
          final String hint;
          if (!service.available) {
            hint = service.unavailableReason ?? 'NDI isn\'t available in this build';
          } else if (name.isEmpty) {
            hint = 'Tap ⚙ and pick an NDI source';
          } else if (feed == null) {
            hint = name;
          } else {
            hint = switch (feed.state) {
              NdiReceiverState.searching => 'Looking for $name…',
              NdiReceiverState.connected => 'Connecting to $name…',
              NdiReceiverState.lost => feed.message ?? '$name stopped sending',
              NdiReceiverState.error => feed.message ?? 'Could not connect to $name',
            };
          }
          return SourcePlaceholder(icon: Icons.settings_input_antenna, label: source.name, hint: hint);
        }

        if (feed == null) return placeholder();
        return ListenableBuilder(
          listenable: feed,
          builder: (context, _) {
            final img = feed.image;
            if (img == null) return placeholder();
            return RawImage(image: img, fit: fit, filterQuality: FilterQuality.medium);
          },
        );
      },
    );
  }
}

/// A Teleport sender on the network (OBS with obs-teleport, or OBSpad).
class _TeleportInputSource extends StatelessWidget {
  const _TeleportInputSource({required this.source, required this.fit, required this.showPlaceholder});

  final Source source;
  final BoxFit fit;
  final bool showPlaceholder;

  @override
  Widget build(BuildContext context) {
    final service = AppScope.of(context).liveInputs.teleport;
    return ListenableBuilder(
      listenable: service,
      builder: (context, _) {
        final feed = service.feed(source.id);
        Widget placeholder() {
          if (!showPlaceholder) return const ColoredBox(color: Colors.black);
          final target = source.settings['teleport'] as String? ?? '';
          final name = teleportDisplayName(target);
          final String hint;
          if (!service.supported) {
            hint = 'Teleport works in the Android and iPad apps';
          } else if (target.isEmpty) {
            hint = 'Tap ⚙ and pick a Teleport sender';
          } else if (feed == null) {
            hint = name;
          } else {
            hint = switch (feed.state) {
              TeleportInputState.searching => 'Looking for $name…',
              TeleportInputState.connecting => 'Connecting to $name…',
              TeleportInputState.connected => 'Receiving from $name…',
              TeleportInputState.lost => feed.message ?? '$name stopped sending',
            };
          }
          return SourcePlaceholder(icon: Icons.wifi_tethering, label: source.name, hint: hint);
        }

        if (feed == null) return placeholder();
        return ListenableBuilder(
          listenable: feed,
          builder: (context, _) {
            final img = feed.image;
            if (img == null) return placeholder();
            return RawImage(image: img, fit: fit, filterQuality: FilterQuality.medium);
          },
        );
      },
    );
  }
}

/// A phone casting with the Vcast app: the hardware decoder's texture.
class _VcastReceiverSource extends StatelessWidget {
  const _VcastReceiverSource({required this.source, required this.fit, required this.showPlaceholder});

  final Source source;
  final BoxFit fit;
  final bool showPlaceholder;

  @override
  Widget build(BuildContext context) {
    final service = AppScope.of(context).liveInputs.vcast;
    return ListenableBuilder(
      listenable: service,
      builder: (context, _) {
        final feed = service.feed(source.id);
        Widget placeholder() {
          if (!showPlaceholder) return const ColoredBox(color: Colors.black);
          final String hint;
          if (!service.supported) {
            hint = 'Vcast works in the Android and iPad apps';
          } else if (feed == null) {
            hint = 'Shown on Program or Preview to receive';
          } else if (feed.state == VcastReceiverState.live) {
            hint = feed.message ?? 'Receiving from ${feed.device ?? feed.from ?? 'the phone'}…';
          } else {
            hint = feed.message ?? 'Cast to "${feed.name}" from the Vcast app';
          }
          return SourcePlaceholder(icon: Icons.cast_connected, label: source.name, hint: hint);
        }

        if (feed == null) return placeholder();
        return ListenableBuilder(
          listenable: feed,
          builder: (context, _) {
            final tid = feed.textureId;
            if (tid == null || feed.state != VcastReceiverState.live || feed.width == 0) return placeholder();
            return ClipRect(
              child: FittedBox(
                fit: fit,
                child: SizedBox(
                  width: feed.width.toDouble(),
                  height: feed.height.toDouble(),
                  child: Texture(textureId: tid),
                ),
              ),
            );
          },
        );
      },
    );
  }
}

/// A phone or encoder streaming RTMP to the tablet: the hardware decoder's
/// texture.
class _RtmpInputSource extends StatelessWidget {
  const _RtmpInputSource({required this.source, required this.fit, required this.showPlaceholder});

  final Source source;
  final BoxFit fit;
  final bool showPlaceholder;

  @override
  Widget build(BuildContext context) {
    final service = AppScope.of(context).liveInputs.rtmp;
    return ListenableBuilder(
      listenable: service,
      builder: (context, _) {
        final feed = service.feed(source.id);
        Widget placeholder() {
          if (!showPlaceholder) return const ColoredBox(color: Colors.black);
          final key = source.settings['streamKey'] as String? ?? '';
          final String hint;
          if (!service.supported) {
            hint = 'Phone / encoder input works in the Android and iPad apps';
          } else if (service.serverError != null) {
            hint = service.serverError!;
          } else if (feed == null || feed.state != RtmpInputState.live) {
            hint = '${feed?.message != null ? '${feed!.message}\n' : ''}Waiting for a stream to ${service.serverUrl}/$key';
          } else {
            hint = feed.message ?? 'Receiving from ${feed.from ?? 'the phone'}…';
          }
          return SourcePlaceholder(icon: Icons.phone_android, label: source.name, hint: hint);
        }

        if (feed == null) return placeholder();
        return ListenableBuilder(
          listenable: feed,
          builder: (context, _) {
            final tid = feed.textureId;
            if (tid == null || feed.state != RtmpInputState.live || !feed.hasVideo || feed.width == 0) {
              return placeholder();
            }
            return ClipRect(
              child: FittedBox(
                fit: fit,
                child: SizedBox(
                  width: feed.width.toDouble(),
                  height: feed.height.toDouble(),
                  child: Texture(textureId: tid),
                ),
              ),
            );
          },
        );
      },
    );
  }
}

/// A Scene source: the other scene drawn at canvas size and scaled into the
/// item's box. Nesting stops after a few levels (loops are also prevented
/// when the scene is picked).
class _NestedSceneSource extends StatelessWidget {
  const _NestedSceneSource({required this.source, required this.showPlaceholder});

  final Source source;
  final bool showPlaceholder;

  @override
  Widget build(BuildContext context) {
    final studio = AppScope.of(context).studio;
    final scene = studio.sceneById(source.settings['sceneId'] as String? ?? '');
    final depth = _NestDepth.of(context);
    if (scene == null || depth >= 4) {
      return showPlaceholder
          ? SourcePlaceholder(icon: Icons.collections_outlined, label: source.name, hint: 'Choose a scene in Properties')
          : const SizedBox.expand();
    }
    final cw = studio.settings.canvasWidth.toDouble(), ch = studio.settings.canvasHeight.toDouble();
    return FittedBox(
      fit: BoxFit.fill,
      child: SizedBox(
        width: cw,
        height: ch,
        child: _NestDepth(
          depth: depth + 1,
          child: SceneCanvas(scene: scene, showPlaceholders: false, transparent: true),
        ),
      ),
    );
  }
}

class _NestDepth extends InheritedWidget {
  const _NestDepth({required this.depth, required super.child});

  final int depth;

  static int of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<_NestDepth>()?.depth ?? 0;

  @override
  bool updateShouldNotify(_NestDepth old) => depth != old.depth;
}
