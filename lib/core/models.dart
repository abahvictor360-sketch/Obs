// Core data model, mirroring the concepts of libobs:
//
//  * A [Source] is a global object (camera, image, text, ...). The same
//    source can appear in several scenes, exactly like in OBS Studio.
//  * A [Scene] is an ordered list of [SceneItem]s. Each item references a
//    source and carries its own transform (position, size, rotation, crop,
//    visibility, lock) and per-item color correction.
//  * A [SceneCollection] holds all sources and scenes plus which scene is
//    on program / preview.
//
// Everything here is plain Dart so it can be unit tested and serialized to
// JSON without Flutter.

import 'dart:math' as math;

import 'filters.dart';

export 'filters.dart';

int _idCounter = 0;

/// Generates a reasonably unique id without extra dependencies.
String newId(String prefix) {
  _idCounter = (_idCounter + 1) & 0xFFFFFF;
  final t = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
  final r = math.Random().nextInt(1 << 30).toRadixString(36);
  return '$prefix-$t-${_idCounter.toRadixString(36)}$r';
}

enum SourceType {
  camera('Video Capture Device'),
  screen('Screen Capture'),

  /// HDMI capture card or webcam on USB OTG / USB-C (UVC).
  usbVideo('USB Video Capture'),

  /// Phone camera / IP camera over Wi-Fi (DroidCam, IP Webcam, MJPEG, HLS).
  networkVideo('Network Video (phone / IP camera)'),

  /// Video and sound from an NDI® sender on the network (vMix, OBS with
  /// DistroAV, PTZ cameras, NDI HX Camera on a phone, another OBSpad).
  ndiInput('NDI® Source'),

  /// A phone app or encoder streaming RTMP to this tablet (Larix, Prism,
  /// OBS, GoPro, another OBSpad), with its sound.
  rtmpInput('Phone / Encoder (RTMP / SRT)'),
  teleportInput('Teleport (OBS / OBSpad)'),
  vcastReceiver('Vcast Screen Receiver'),
  image('Image'),

  /// Several images shown one after another with a transition.
  imageSlideShow('Image Slide Show'),
  media('Media Source'),

  /// A web page (overlays, alerts, chat, widgets) rendered off screen.
  browser('Browser'),
  text('Text'),
  color('Color Source'),
  audioInput('Audio Input Capture'),

  /// Sound played by other apps (desktop audio). Uses the system's screen
  /// recording permission, like Screen Capture.
  audioOutput('Audio Output Capture'),

  /// A microphone on another device (Vipad's "Send" over Vipad Link, or a
  /// VBAN sender such as the Vipad desktop app or Voicemeeter), as a sound.
  networkMic('Network Microphone (Vipad / VBAN)'),

  /// Another scene shown inside this one (OBS's nested scenes; also how to
  /// group items that move together).
  scene('Scene'),

  /// A source type provided by an installed script plugin.
  plugin('Plugin Source');

  const SourceType(this.label);
  final String label;

  /// Whether the source produces pixels on the canvas.
  bool get isVisual =>
      this != SourceType.audioInput && this != SourceType.audioOutput && this != SourceType.networkMic;

  /// Whether the source shows up in the audio mixer.
  /// Screen Capture carries the audio of other apps (games, videos).
  bool get hasAudio =>
      this == SourceType.audioInput ||
      this == SourceType.audioOutput ||
      this == SourceType.media ||
      this == SourceType.screen ||
      this == SourceType.ndiInput ||
      this == SourceType.rtmpInput ||
      this == SourceType.teleportInput ||
      this == SourceType.vcastReceiver ||
      this == SourceType.networkMic;

  /// Sound that can be delayed with an audio sync offset.
  bool get hasSyncOffset =>
      this == SourceType.audioInput ||
      this == SourceType.media ||
      this == SourceType.ndiInput ||
      this == SourceType.rtmpInput ||
      this == SourceType.teleportInput ||
      this == SourceType.vcastReceiver ||
      this == SourceType.networkMic;

  /// Sources that arrive over the network with their own sound.
  bool get isLiveInput =>
      this == SourceType.ndiInput ||
      this == SourceType.rtmpInput ||
      this == SourceType.teleportInput ||
      this == SourceType.vcastReceiver ||
      this == SourceType.networkMic;

  static SourceType fromName(String name) =>
      SourceType.values.firstWhere((t) => t.name == name, orElse: () => SourceType.color);
}

/// A Vipad Link code: 6 letters/digits that are easy to read aloud (no 0/O, 1/I/L).
String newVipadCode([math.Random? rnd]) {
  const alphabet = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
  final r = rnd ?? math.Random.secure();
  return List.generate(6, (_) => alphabet[r.nextInt(alphabet.length)]).join();
}

/// A Network Video source whose phone app sends its microphone too (IP
/// Webcam's audio stream), unless its "sound" setting is off.
bool networkVideoSound(Map<String, dynamic> settings) =>
    (settings['kind'] as String?) == 'ipWebcam' && settings['sound'] != false;

/// A global source. [settings] is a free-form JSON map whose keys depend on
/// [type] (see [SourceDefaults]).
class Source {
  Source({
    required this.id,
    required this.name,
    required this.type,
    Map<String, dynamic>? settings,
    this.volume = 1.0,
    this.muted = false,
    List<SourceFilter>? filters,
  })  : settings = settings ?? SourceDefaults.forType(type),
        filters = filters ?? [];

  final String id;
  String name;
  final SourceType type;
  Map<String, dynamic> settings;

  /// Linear gain 0..1 used by the audio mixer.
  double volume;
  bool muted;

  /// Filter chain (first applied first), like OBS's Filters window.
  final List<SourceFilter> filters;

  /// Audio sync offset (OBS's Advanced Audio Properties): how much later
  /// this source's sound plays, 0–2000 ms, to line it up with the picture.
  int get syncOffsetMs => ((settings['syncOffsetMs'] as num?)?.toInt() ?? 0).clamp(0, 2000);

  /// Product of the enabled Gain filters.
  double get filterGain =>
      filters.where((f) => f.enabled && f.kind == FilterKind.gain).fold(1.0, (g, f) => g * f.linearGain);

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'type': type.name,
        'settings': settings,
        'volume': volume,
        'muted': muted,
        if (filters.isNotEmpty) 'filters': filters.map((f) => f.toJson()).toList(),
      };

  factory Source.fromJson(Map<String, dynamic> j) {
    final type = SourceType.fromName(j['type'] as String);
    return Source(
      id: j['id'] as String,
      name: j['name'] as String,
      type: type,
      settings: {
        ...SourceDefaults.forType(type),
        ...(j['settings'] as Map? ?? const {}).cast<String, dynamic>(),
      },
      volume: (j['volume'] as num?)?.toDouble() ?? 1.0,
      muted: j['muted'] as bool? ?? false,
      filters: [
        for (final f in (j['filters'] as List? ?? const [])) ?SourceFilter.fromJson((f as Map).cast<String, dynamic>()),
      ],
    );
  }

  Source copyWith({String? id, String? name}) => Source(
        id: id ?? this.id,
        name: name ?? this.name,
        type: type,
        settings: Map<String, dynamic>.from(settings),
        volume: volume,
        muted: muted,
        filters: [for (final f in filters) f.copy()],
      );

  /// Has its own sound in the mix (and a fader in the Audio Mixer).
  bool get hasSound => type.hasAudio || (type == SourceType.networkVideo && networkVideoSound(settings));

  /// Its sound can be delayed with an audio sync offset.
  bool get hasSoundSyncOffset => type.hasSyncOffset || (type == SourceType.networkVideo && networkVideoSound(settings));

  /// Its sound arrives live over the network (mixed natively as it comes).
  bool get isLiveSound => type.isLiveInput || (type == SourceType.networkVideo && networkVideoSound(settings));
}

/// Default settings for every source type. Keys documented inline.
class SourceDefaults {
  static Map<String, dynamic> forType(SourceType type) {
    switch (type) {
      case SourceType.camera:
        return {
          'resolution': 'high', // medium 480p | high 720p | veryHigh 1080p | ultraHigh 4K | max
          'zoom': 1.0,
          'torch': false,
          'exposure': 0.0, // EV offset
          'focusLocked': false,
          'lens': 'front', // front | back | external
          // Off by default like OBS: a mirrored feed shows text backwards to viewers.
          'mirror': false,
        };
      case SourceType.screen:
        // Captures the whole device screen (other apps, games...). Pixels
        // come from the native side, see ScreenCaptureState.
        return {};
      case SourceType.usbVideo:
        return {
          'device': '', // native device id; empty = first connected
        };
      case SourceType.networkVideo:
        return {
          'kind': 'droidcam', // droidcam | ipWebcam | mjpeg | stream
          'host': '', // phone IP shown in the DroidCam / IP Webcam app
          'url': '', // for the URL kinds
          'resolution': 'auto', // DroidCam only, e.g. 1280x720
        };
      case SourceType.ndiInput:
        return {
          'ndiName': '', // "MACHINE (Source)" as NDI lists it
          'lowBandwidth': false, // NDI's preview stream: less Wi-Fi and CPU
        };
      case SourceType.networkMic:
        return {
          'mode': 'vipad', // vipad (Vipad Link) | vban
          // The code a Vipad sender types (Vipad › Vipad Link › Send).
          'code': newVipadCode(),
          'autoAccept': false, // accept every sender without asking
          'stream': '', // VBAN: only this stream name (empty = any)
        };
      case SourceType.vcastReceiver:
        return {
          // The name phones see in the Vcast app.
          'receiverName': 'OBSpad',
        };
      case SourceType.teleportInput:
        return {
          // "Name:Address" of a sender found on the network, or "host:port".
          'teleport': '',
        };
      case SourceType.rtmpInput:
        return {
          // rtmp://<tablet>:1935/live/<streamKey> or srt://<tablet>:9000?streamid=<streamKey>
          'protocol': 'rtmp', // rtmp | srt
          'streamKey': 'phone${1 + DateTime.now().microsecondsSinceEpoch % 900}',
        };
      case SourceType.image:
        return {
          'path': '', // local file path
        };
      case SourceType.imageSlideShow:
        return {
          'paths': <String>[], // local file paths, in order
          'slideMs': 5000, // time each image is shown
          'transition': 'fade', // cut | fade | slide | swipe
          'transitionMs': 700,
          'loop': true,
          'random': false,
        };
      case SourceType.browser:
        return {
          'url': 'https://obsproject.com/browser-source',
          'width': 1280.0,
          'height': 720.0,
          'fps': 15,
          'css': 'body { background-color: rgba(0, 0, 0, 0); margin: 0px auto; overflow: hidden; }',
          'shutdown': true, // close the page when it's not in program/preview
        };
      case SourceType.audioOutput:
        return {};
      case SourceType.media:
        return {
          'path': '',
          'loop': true,
          'muted': false,
        };
      case SourceType.text:
        return {
          'text': 'Your text here',
          'fontSize': 96.0,
          'color': 0xFFFFFFFF,
          'bold': true,
          'italic': false,
          'outline': true,
          'outlineColor': 0xFF000000,
          'background': 0x00000000,
          'align': 'center', // left | center | right
        };
      case SourceType.color:
        return {
          'color': 0xFF476BD7,
          'width': 1920.0,
          'height': 1080.0,
        };
      case SourceType.audioInput:
        return {
          'device': 'default',
        };
      case SourceType.scene:
        return {'sceneId': ''};
      case SourceType.plugin:
        return {
          'plugin': '', // plugin id
          'type': '', // source type within the plugin
          'config': <String, dynamic>{}, // values for the plugin's settings
        };
    }
  }
}

enum FitMode { stretch, contain, cover }

/// Per-item transform in canvas pixel coordinates. [x]/[y] are the top-left
/// corner of the *unrotated* box; rotation happens around the box center.
class ItemTransform {
  ItemTransform({
    this.x = 0,
    this.y = 0,
    this.width = 640,
    this.height = 360,
    this.rotation = 0,
    this.cropLeft = 0,
    this.cropTop = 0,
    this.cropRight = 0,
    this.cropBottom = 0,
    this.flipH = false,
    this.flipV = false,
    this.fit = FitMode.stretch,
  });

  double x, y, width, height;

  /// Degrees, clockwise.
  double rotation;

  /// Crop as a fraction (0..1) of the source on each side.
  double cropLeft, cropTop, cropRight, cropBottom;
  bool flipH, flipV;
  FitMode fit;

  double get centerX => x + width / 2;
  double get centerY => y + height / 2;

  ItemTransform copy() => ItemTransform.fromJson(toJson());

  Map<String, dynamic> toJson() => {
        'x': x,
        'y': y,
        'width': width,
        'height': height,
        'rotation': rotation,
        'cropLeft': cropLeft,
        'cropTop': cropTop,
        'cropRight': cropRight,
        'cropBottom': cropBottom,
        'flipH': flipH,
        'flipV': flipV,
        'fit': fit.name,
      };

  factory ItemTransform.fromJson(Map<String, dynamic> j) {
    double d(String k, double def) => (j[k] as num?)?.toDouble() ?? def;
    return ItemTransform(
      x: d('x', 0),
      y: d('y', 0),
      width: d('width', 640),
      height: d('height', 360),
      rotation: d('rotation', 0),
      cropLeft: d('cropLeft', 0),
      cropTop: d('cropTop', 0),
      cropRight: d('cropRight', 0),
      cropBottom: d('cropBottom', 0),
      flipH: j['flipH'] as bool? ?? false,
      flipV: j['flipV'] as bool? ?? false,
      fit: FitMode.values.firstWhere((f) => f.name == j['fit'], orElse: () => FitMode.stretch),
    );
  }
}

/// Simple per-item color correction, similar to OBS's "Color Correction"
/// filter. All values neutral by default.
class ColorCorrection {
  ColorCorrection({
    this.opacity = 1,
    this.brightness = 0,
    this.contrast = 0,
    this.saturation = 0,
  });

  /// 0..1
  double opacity;

  /// -1..1
  double brightness;

  /// -1..1
  double contrast;

  /// -1..1 (-1 is grayscale)
  double saturation;

  bool get isNeutral => opacity == 1 && brightness == 0 && contrast == 0 && saturation == 0;

  /// 5x4 color matrix suitable for `ColorFilter.matrix`.
  List<double> toMatrix() {
    final c = contrast + 1; // 0..2
    final s = saturation + 1; // 0..2
    final b = brightness * 255;
    const lr = 0.2126, lg = 0.7152, lb = 0.0722;
    final sr = (1 - s) * lr, sg = (1 - s) * lg, sb = (1 - s) * lb;
    final t = (1 - c) * 128 + b;
    return [
      c * (sr + s), c * sg, c * sb, 0, t, //
      c * sr, c * (sg + s), c * sb, 0, t, //
      c * sr, c * sg, c * (sb + s), 0, t, //
      0, 0, 0, opacity, 0, //
    ];
  }

  Map<String, dynamic> toJson() => {
        'opacity': opacity,
        'brightness': brightness,
        'contrast': contrast,
        'saturation': saturation,
      };

  factory ColorCorrection.fromJson(Map<String, dynamic>? j) {
    if (j == null) return ColorCorrection();
    double d(String k, double def) => (j[k] as num?)?.toDouble() ?? def;
    return ColorCorrection(
      opacity: d('opacity', 1),
      brightness: d('brightness', 0),
      contrast: d('contrast', 0),
      saturation: d('saturation', 0),
    );
  }
}

class SceneItem {
  SceneItem({
    required this.id,
    required this.sourceId,
    ItemTransform? transform,
    ColorCorrection? color,
    this.visible = true,
    this.locked = false,
  })  : transform = transform ?? ItemTransform(),
        color = color ?? ColorCorrection();

  final String id;
  final String sourceId;
  ItemTransform transform;
  ColorCorrection color;
  bool visible;
  bool locked;

  Map<String, dynamic> toJson() => {
        'id': id,
        'sourceId': sourceId,
        'transform': transform.toJson(),
        'color': color.toJson(),
        'visible': visible,
        'locked': locked,
      };

  factory SceneItem.fromJson(Map<String, dynamic> j) => SceneItem(
        id: j['id'] as String,
        sourceId: j['sourceId'] as String,
        transform: ItemTransform.fromJson((j['transform'] as Map).cast<String, dynamic>()),
        color: ColorCorrection.fromJson((j['color'] as Map?)?.cast<String, dynamic>()),
        visible: j['visible'] as bool? ?? true,
        locked: j['locked'] as bool? ?? false,
      );

  SceneItem duplicate() => SceneItem(
        id: newId('item'),
        sourceId: sourceId,
        transform: transform.copy(),
        color: ColorCorrection.fromJson(color.toJson()),
        visible: visible,
        locked: locked,
      );
}

class Scene {
  Scene({required this.id, required this.name, List<SceneItem>? items}) : items = items ?? [];

  final String id;
  String name;

  /// Bottom-most first; the last item is drawn on top (OBS shows the list
  /// reversed, top-most first).
  final List<SceneItem> items;

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'items': items.map((i) => i.toJson()).toList(),
      };

  factory Scene.fromJson(Map<String, dynamic> j) => Scene(
        id: j['id'] as String,
        name: j['name'] as String,
        items: (j['items'] as List? ?? const [])
            .map((e) => SceneItem.fromJson((e as Map).cast<String, dynamic>()))
            .toList(),
      );
}

enum TransitionType {
  cut('Cut'),
  fade('Fade'),
  slide('Slide'),
  swipe('Swipe'),
  fadeToBlack('Fade to Black');

  const TransitionType(this.label);
  final String label;
}

/// A one-click transition in studio mode (OBS's "Quick Transitions").
class QuickTransition {
  const QuickTransition(this.type, this.ms);

  final TransitionType type;
  final int ms;

  String get label => type == TransitionType.cut ? type.label : '${type.label} (${ms}ms)';

  Map<String, dynamic> toJson() => {'type': type.name, 'ms': ms};

  factory QuickTransition.fromJson(Map<String, dynamic> j) => QuickTransition(
        TransitionType.values.firstWhere((t) => t.name == j['type'], orElse: () => TransitionType.fade),
        (j['ms'] as num?)?.toInt() ?? 300,
      );

  static const defaults = [
    QuickTransition(TransitionType.cut, 0),
    QuickTransition(TransitionType.fade, 300),
    QuickTransition(TransitionType.fadeToBlack, 300),
  ];

  @override
  bool operator ==(Object other) => other is QuickTransition && other.type == type && other.ms == ms;

  @override
  int get hashCode => Object.hash(type, ms);
}

class SceneCollection {
  SceneCollection({
    required this.name,
    required this.sources,
    required this.scenes,
    required this.programSceneId,
    String? previewSceneId,
    this.transition = TransitionType.fade,
    this.transitionMs = 300,
    List<QuickTransition>? quickTransitions,
  })  : previewSceneId = previewSceneId ?? programSceneId,
        quickTransitions = quickTransitions ?? List.of(QuickTransition.defaults);

  String name;
  final List<Source> sources;
  final List<Scene> scenes;
  String programSceneId;
  String previewSceneId;
  TransitionType transition;
  int transitionMs;
  final List<QuickTransition> quickTransitions;

  /// A fresh collection similar to what OBS Studio creates on first launch,
  /// with a bit of starter content so the canvas isn't empty.
  factory SceneCollection.starter() {
    final bg = Source(id: newId('src'), name: 'Background', type: SourceType.color)
      ..settings['color'] = 0xFF1E2230;
    final cam = Source(id: newId('src'), name: 'Camera', type: SourceType.camera);
    final title = Source(id: newId('src'), name: 'Title', type: SourceType.text)
      ..settings['text'] = 'Live from my tablet'
      ..settings['fontSize'] = 72.0;
    final mic = Source(id: newId('src'), name: 'Mic/Aux', type: SourceType.audioInput);
    final brb = Source(id: newId('src'), name: 'BRB Text', type: SourceType.text)
      ..settings['text'] = 'Be right back'
      ..settings['fontSize'] = 140.0;

    final main = Scene(id: newId('scene'), name: 'Scene', items: [
      SceneItem(
        id: newId('item'),
        sourceId: bg.id,
        transform: ItemTransform(width: 1920, height: 1080),
        locked: true,
      ),
      SceneItem(
        id: newId('item'),
        sourceId: cam.id,
        transform: ItemTransform(x: 240, y: 120, width: 1440, height: 810, fit: FitMode.cover),
      ),
      SceneItem(
        id: newId('item'),
        sourceId: title.id,
        transform: ItemTransform(x: 360, y: 940, width: 1200, height: 110),
      ),
    ]);
    final brbScene = Scene(id: newId('scene'), name: 'Be Right Back', items: [
      SceneItem(
        id: newId('item'),
        sourceId: bg.id,
        transform: ItemTransform(width: 1920, height: 1080),
        locked: true,
      ),
      SceneItem(
        id: newId('item'),
        sourceId: brb.id,
        transform: ItemTransform(x: 260, y: 440, width: 1400, height: 200),
      ),
    ]);
    return SceneCollection(
      name: 'Untitled',
      sources: [bg, cam, title, mic, brb],
      scenes: [main, brbScene],
      programSceneId: main.id,
    );
  }

  Map<String, dynamic> toJson() => {
        'version': 1,
        'name': name,
        'sources': sources.map((s) => s.toJson()).toList(),
        'scenes': scenes.map((s) => s.toJson()).toList(),
        'programSceneId': programSceneId,
        'previewSceneId': previewSceneId,
        'transition': transition.name,
        'transitionMs': transitionMs,
        'quickTransitions': quickTransitions.map((q) => q.toJson()).toList(),
      };

  factory SceneCollection.fromJson(Map<String, dynamic> j) {
    final scenes = (j['scenes'] as List)
        .map((e) => Scene.fromJson((e as Map).cast<String, dynamic>()))
        .toList();
    final sources = (j['sources'] as List)
        .map((e) => Source.fromJson((e as Map).cast<String, dynamic>()))
        .toList();
    // Drop items that point at missing sources so a damaged file still loads.
    final ids = sources.map((s) => s.id).toSet();
    for (final s in scenes) {
      s.items.removeWhere((i) => !ids.contains(i.sourceId));
    }
    if (scenes.isEmpty) {
      scenes.add(Scene(id: newId('scene'), name: 'Scene'));
    }
    String validScene(String? id) =>
        scenes.any((s) => s.id == id) ? id! : scenes.first.id;
    return SceneCollection(
      name: j['name'] as String? ?? 'Untitled',
      sources: sources,
      scenes: scenes,
      programSceneId: validScene(j['programSceneId'] as String?),
      previewSceneId: validScene(j['previewSceneId'] as String?),
      transition: TransitionType.values.firstWhere(
        (t) => t.name == j['transition'],
        orElse: () => TransitionType.fade,
      ),
      transitionMs: (j['transitionMs'] as num?)?.toInt() ?? 300,
      quickTransitions: (j['quickTransitions'] as List?)
          ?.map((e) => QuickTransition.fromJson((e as Map).cast<String, dynamic>()))
          .toList(),
    );
  }
}

/// Settings > Stream / Output / Video, like OBS's settings dialog.
class OutputSettings {
  OutputSettings({
    this.service = 'Custom',
    this.server = '',
    this.streamKey = '',
    this.canvasWidth = 1920,
    this.canvasHeight = 1080,
    this.outputWidth = 1920,
    this.outputHeight = 1080,
    this.fps = 30,
    this.videoBitrateKbps = 4500,
    this.audioBitrateKbps = 160,
    this.keyframeIntervalSec = 2,
    this.recordingFormat = 'mp4',
    this.keepScreenOn = true,
    this.autoRecordWithStream = false,
    this.streamDelaySec = 0,
    this.audioChannels = 2,
    this.replaySeconds = 30,
    this.recordingBitrateKbps = 0,
    this.multiviewScenes = 8,
    this.confirmStartStop = true,
    this.preferWired = true,
    this.externalDisplay = 'program',
    List<String>? hiddenDocks,
    Map<String, double>? dockWeights,
    this.dockHeight = 0,
    this.studioMode = true,
    this.externalDisplayId,
    List<BrowserDockConfig>? browserDocks,
    this.dismissedUpdateBuild,
  })  : hiddenDocks = hiddenDocks ?? [],
        dockWeights = dockWeights ?? {},
        browserDocks = browserDocks ?? [];

  String service;
  String server;
  String streamKey;
  int canvasWidth, canvasHeight;
  int outputWidth, outputHeight;
  int fps;
  int videoBitrateKbps;
  int audioBitrateKbps;
  int keyframeIntervalSec;
  String recordingFormat;
  bool keepScreenOn;

  /// Start recording when streaming starts, stop it with the stream (OBS:
  /// "Automatically record when streaming").
  bool autoRecordWithStream;

  /// Stream delay (OBS: Advanced › Stream Delay): viewers see everything this
  /// many seconds late. 0 = off.
  int streamDelaySec;

  /// 1 = mono, 2 = stereo (OBS's default). Microphones are centred; video
  /// sources and other apps' audio keep their left/right.
  int audioChannels;

  /// Replay Buffer length in seconds.
  int replaySeconds;

  /// A good stream bitrate for an output height at 30 FPS (1.5x at 60).
  static int recommendedKbps(int height, int fps) {
    final base = switch (height) {
      <= 480 => 1500,
      <= 720 => 2500,
      <= 900 => 3500,
      <= 1080 => 4500,
      _ => 9000,
    };
    return fps > 30 ? base * 3 ~/ 2 : base;
  }

  /// Output size and fps change; the bitrate follows when it was the
  /// recommended one for the old size (a bitrate set by hand stays).
  void setOutputSize(int width, int height) {
    if (videoBitrateKbps == recommendedKbps(outputHeight, fps)) videoBitrateKbps = recommendedKbps(height, fps);
    outputWidth = width;
    outputHeight = height;
  }

  void setFps(int value) {
    if (videoBitrateKbps == recommendedKbps(outputHeight, fps)) videoBitrateKbps = recommendedKbps(outputHeight, value);
    fps = value;
  }

  /// Video bitrate for recordings made without streaming: 0 = automatic
  /// (high quality for the output size), -1 = same as the stream.
  int recordingBitrateKbps;
  static const recordingBitrates = [0, -1, 6000, 10000, 15000, 25000, 40000];

  /// The bitrate a recording without a stream is made at.
  int get effectiveRecordingKbps {
    if (recordingBitrateKbps == -1) return videoBitrateKbps;
    if (recordingBitrateKbps > 0) return recordingBitrateKbps;
    final base = switch (outputHeight) {
      <= 480 => 4000,
      <= 720 => 8000,
      <= 1080 => 15000,
      _ => 25000,
    };
    final auto = fps > 30 ? base * 3 ~/ 2 : base;
    // Never below what the stream uses.
    return auto < videoBitrateKbps ? videoBitrateKbps : auto;
  }

  /// Scenes shown in the Multiview below Preview and Program: 4, 6, 8 or 16.
  int multiviewScenes;
  static const multiviewLayouts = [4, 6, 8, 16];
  bool confirmStartStop;

  /// Send traffic over a USB Ethernet adapter when one is connected (Android;
  /// iPadOS does this by itself).
  bool preferWired;

  /// What a screen connected through a docking station / USB-C / HDMI shows:
  /// 'program' (full-screen program output, like OBS's fullscreen projector),
  /// 'multiview' (preview, program and scene thumbnails, like OBS's
  /// Multiview) or 'mirror' (the tablet's own screen).
  String externalDisplay;

  /// Which connected screen gets it (native display id); null = the first.
  String? externalDisplayId;

  /// Docks the user closed (ids from `kDocks`); reopen them from the Docks
  /// menu.
  final List<String> hiddenDocks;

  /// Relative widths of the docks in the landscape layout.
  final Map<String, double> dockWeights;

  /// Height of the dock row in logical pixels; 0 = automatic.
  double dockHeight;

  /// Docks › Custom Browser Docks: web pages (live chat, dashboards) shown
  /// as docks.
  final List<BrowserDockConfig> browserDocks;

  /// The update the user said "Later" to (no banner for that build again).
  int? dismissedUpdateBuild;

  /// Start in Studio Mode (edit the preview, then transition to program).
  /// Remembers the last choice.
  bool studioMode;

  /// A known service (Facebook Live, Twitch, YouTube, Kick): the server is
  /// built in, so only the stream key is needed. Telegram and Instagram give
  /// each account its own server, so those still ask for it.
  bool get usesPresetServer => kStreamingServices[service]?.isNotEmpty ?? false;

  String get effectiveServer => usesPresetServer ? kStreamingServices[service]! : server.trim();

  /// Full publish URL: server + '/' + key (key may be empty for custom
  /// servers that embed it in the URL). Empty when something is missing.
  String get publishUrl {
    final s = effectiveServer;
    final k = streamKey.trim();
    if (k.isEmpty) return usesPresetServer ? '' : s;
    return s.endsWith('/') ? '$s$k' : '$s/$k';
  }

  /// People often paste the whole URL (server + key) where the key goes.
  /// If [text] starts with the preset's server, returns just the key.
  String keyFromPasted(String text) {
    final t = text.trim();
    if (!t.contains('://')) return t;
    for (final server in kStreamingServices.values.where((v) => v.isNotEmpty)) {
      final base = server.endsWith('/') ? server : '$server/';
      if (t.startsWith(base)) return t.substring(base.length);
      // Facebook also shows the URL without the port.
      final noPort = base.replaceFirst(RegExp(r':\d+/'), '/');
      if (t.startsWith(noPort)) return t.substring(noPort.length);
    }
    return t;
  }

  Map<String, dynamic> toJson() => {
        'service': service,
        'server': server,
        'streamKey': streamKey,
        'canvasWidth': canvasWidth,
        'canvasHeight': canvasHeight,
        'videoDefaults': 2,
        'outputWidth': outputWidth,
        'outputHeight': outputHeight,
        'fps': fps,
        'videoBitrateKbps': videoBitrateKbps,
        'audioBitrateKbps': audioBitrateKbps,
        'keyframeIntervalSec': keyframeIntervalSec,
        'recordingFormat': recordingFormat,
        'keepScreenOn': keepScreenOn,
        'autoRecordWithStream': autoRecordWithStream,
        'streamDelaySec': streamDelaySec,
        'audioChannels': audioChannels,
        'replaySeconds': replaySeconds,
        'recordingBitrateKbps': recordingBitrateKbps,
        'multiviewScenes': multiviewScenes,
        'confirmStartStop': confirmStartStop,
        'preferWired': preferWired,
        'externalDisplay': externalDisplay,
        'hiddenDocks': hiddenDocks,
        'dockWeights': dockWeights,
        'dockHeight': dockHeight,
        'studioMode': studioMode,
        if (externalDisplayId != null) 'externalDisplayId': externalDisplayId,
        'browserDocks': [for (final b in browserDocks) b.toJson()],
        if (dismissedUpdateBuild != null) 'dismissedUpdateBuild': dismissedUpdateBuild,
      };

  factory OutputSettings.fromJson(Map<String, dynamic> j) {
    final d = OutputSettings();
    int i(String k, int def) => (j[k] as num?)?.toInt() ?? def;
    // Saved before Full HD became the default: the old untouched defaults
    // (1280x720 at 2500 kbps) move to 1920x1080 at 4500 kbps.
    final oldDefaults = j['videoDefaults'] == null &&
        i('outputWidth', 1280) == 1280 &&
        i('outputHeight', 720) == 720 &&
        i('videoBitrateKbps', 2500) == 2500;
    if (oldDefaults) {
      j = {...j, 'outputWidth': 1920, 'outputHeight': 1080, 'videoBitrateKbps': i('fps', 30) > 30 ? 6750 : 4500};
    }
    return OutputSettings(
      service: j['service'] as String? ?? d.service,
      server: j['server'] as String? ?? d.server,
      streamKey: j['streamKey'] as String? ?? d.streamKey,
      canvasWidth: i('canvasWidth', d.canvasWidth),
      canvasHeight: i('canvasHeight', d.canvasHeight),
      outputWidth: i('outputWidth', d.outputWidth),
      outputHeight: i('outputHeight', d.outputHeight),
      fps: i('fps', d.fps),
      videoBitrateKbps: i('videoBitrateKbps', d.videoBitrateKbps),
      audioBitrateKbps: i('audioBitrateKbps', d.audioBitrateKbps),
      keyframeIntervalSec: i('keyframeIntervalSec', d.keyframeIntervalSec),
      recordingFormat: j['recordingFormat'] as String? ?? d.recordingFormat,
      keepScreenOn: j['keepScreenOn'] as bool? ?? d.keepScreenOn,
      autoRecordWithStream: j['autoRecordWithStream'] as bool? ?? d.autoRecordWithStream,
      streamDelaySec: i('streamDelaySec', d.streamDelaySec).clamp(0, 600),
      audioChannels: i('audioChannels', d.audioChannels) == 1 ? 1 : 2,
      replaySeconds: i('replaySeconds', d.replaySeconds).clamp(5, 300),
      recordingBitrateKbps: i('recordingBitrateKbps', d.recordingBitrateKbps).clamp(-1, 100000),
      multiviewScenes: OutputSettings.multiviewLayouts.contains(j['multiviewScenes'])
          ? j['multiviewScenes'] as int
          : d.multiviewScenes,
      confirmStartStop: j['confirmStartStop'] as bool? ?? d.confirmStartStop,
      preferWired: j['preferWired'] as bool? ?? d.preferWired,
      externalDisplay: const ['program', 'multiview', 'mirror'].contains(j['externalDisplay'])
          ? j['externalDisplay'] as String
          : d.externalDisplay,
      hiddenDocks: (j['hiddenDocks'] as List?)?.map((e) => '$e').toList(),
      dockWeights: (j['dockWeights'] as Map?)
          ?.map((k, v) => MapEntry('$k', (v as num).toDouble())),
      dockHeight: (j['dockHeight'] as num?)?.toDouble() ?? 0,
      studioMode: j['studioMode'] as bool? ?? d.studioMode,
      externalDisplayId: j['externalDisplayId'] as String?,
      browserDocks: (j['browserDocks'] as List?)
          ?.whereType<Map>()
          .map((e) => BrowserDockConfig.fromJson(e.cast<String, dynamic>()))
          .toList(),
      dismissedUpdateBuild: (j['dismissedUpdateBuild'] as num?)?.toInt(),
    );
  }
}

/// A web page shown as a dock (OBS's Custom Browser Docks).
class BrowserDockConfig {
  BrowserDockConfig({required this.id, required this.title, required this.url});

  final String id;
  String title;
  String url;

  /// Id used for the dock layout (hidden docks, widths).
  String get dockId => 'browser-$id';

  /// Adds https:// when the scheme is missing ("youtube.com/live_chat?…").
  static String normalizeUrl(String url) {
    final u = url.trim();
    if (u.isEmpty || u.contains('://') || u.startsWith('about:')) return u;
    return 'https://$u';
  }

  Map<String, dynamic> toJson() => {'id': id, 'title': title, 'url': url};

  factory BrowserDockConfig.fromJson(Map<String, dynamic> j) => BrowserDockConfig(
        id: '${j['id'] ?? DateTime.now().microsecondsSinceEpoch}',
        title: j['title'] as String? ?? 'Browser',
        url: j['url'] as String? ?? '',
      );
}

/// Well known ingest servers (like OBS's service list). Users can always pick
/// "Custom" and paste any rtmp:// or rtmps:// URL.
const Map<String, String> kStreamingServices = {
  'Custom': '',
  'Twitch': 'rtmp://live.twitch.tv/app',
  'YouTube (RTMPS)': 'rtmps://a.rtmps.youtube.com:443/live2',
  'YouTube (RTMP)': 'rtmp://a.rtmp.youtube.com/live2',
  'Facebook Live': 'rtmps://live-api-s.facebook.com:443/rtmp',
  'Kick': 'rtmps://fa723fc1b171.global-contribute.live-video.net:443/app',
  // The server differs per account and per live: both are pasted in.
  'Telegram': '',
  'Instagram Live': '',
};
