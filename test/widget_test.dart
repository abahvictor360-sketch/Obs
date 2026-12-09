import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:obs_tablet/live/rtmp_input_service.dart' show StreamInDecoder;
import 'package:obs_tablet/vcast/vcast_receiver.dart';
import 'package:obs_tablet/core/models.dart';
import 'package:obs_tablet/core/storage.dart';
import 'package:obs_tablet/core/studio_controller.dart';
import 'package:obs_tablet/devices/device_service.dart';
import 'package:obs_tablet/main.dart';
import 'package:obs_tablet/network_video/network_video_service.dart';
import 'package:obs_tablet/output/encoder_backend.dart';
import 'package:obs_tablet/output/output_engine.dart';
import 'package:obs_tablet/plugins/plugin_manager.dart';
import 'package:obs_tablet/render/media_services.dart';
import 'package:obs_tablet/core/update_service.dart';
import 'package:obs_tablet/ui/exit.dart';
import 'package:obs_tablet/ui/source_properties.dart';
import 'package:obs_tablet/ui/video_call.dart';

class FakeEncoder implements EncoderBackend {
  FakeEncoder({this.supported = false});

  final bool supported;
  final frames = <(int, int)>[];
  final overlays = <Map<String, Object?>>[];
  final screen = StreamController<ScreenCaptureState>.broadcast();
  int screenStarts = 0;

  final bitrates = <int>[];
  final jpegQualities = <int>[];
  final jpegCtl = StreamController<JpegFrame>.broadcast(sync: true);
  final multicast = <bool>[];

  @override
  Future<void> setJpegTap(int quality) async => jpegQualities.add(quality);
  @override
  Stream<JpegFrame> get jpeg => jpegCtl.stream;
  @override
  Future<void> setMulticast(bool enabled) async => multicast.add(enabled);

  @override
  Future<void> setVideoBitrate(int kbps) async => bitrates.add(kbps);
  @override
  Future<bool> isSupported() async => supported;
  @override
  Stream<EncodedPacket> get packets => const Stream.empty();
  @override
  Stream<AudioLevel> get levels => levelCtl.stream;
  final levelCtl = StreamController<AudioLevel>.broadcast(sync: true);
  final metering = <bool>[];
  @override
  Future<void> setMetering(bool enabled) async => metering.add(enabled);
  final micProcessing = <Map<String, Object>>[];
  @override
  Future<void> setMicProcessing(Map<String, Object> config) async => micProcessing.add(config);
  @override
  Future<void> setLiveOutput(String? text) async {}
  final mediaAudio = <List<Map<String, Object>>>[];
  @override
  Future<void> setMediaAudio(List<Map<String, Object>> sources) async => mediaAudio.add(sources);

  final liveAudio = <List<Map<String, Object>>>[];
  final livePushes = <(String, int, int, int)>[];
  @override
  Future<void> setLiveAudio(List<Map<String, Object>> sources) async => liveAudio.add(sources);
  @override
  Future<void> pushLiveAudio(String id, Float32List pcm, int channels, int rate) async =>
      livePushes.add((id, pcm.length, channels, rate));
  final mediaLevelCtl = StreamController<(String, AudioLevel)>.broadcast(sync: true);
  @override
  Stream<(String, AudioLevel)> get mediaLevels => mediaLevelCtl.stream;
  final micLevelCtl = StreamController<(String, AudioLevel)>.broadcast(sync: true);
  @override
  Stream<(String, AudioLevel)> get micLevels => micLevelCtl.stream;
  final outputCtl = StreamController<AudioLevel>.broadcast(sync: true);
  final outputMetering = <bool>[];
  @override
  Future<void> setOutputMetering(bool enabled) async => outputMetering.add(enabled);
  @override
  Stream<AudioLevel> get outputLevels => outputCtl.stream;
  @override
  Stream<String> get errors => const Stream.empty();
  final configs = <EncoderConfig>[];
  String? mp4Path;

  @override
  Future<void> start(EncoderConfig config) async => configs.add(config);
  @override
  Future<void> stop() async {}
  @override
  Future<void> pushFrame(Uint8List rgba, int width, int height) async => frames.add((width, height));
  @override
  Future<void> requestKeyframe() async {}
  @override
  Future<void> setMicGain(double gain) async {}
  @override
  Future<void> setScreenAudioGain(double gain) async {}
  @override
  Future<void> setPcmTap(bool enabled) async => pcmTaps.add(enabled);
  final pcmTaps = <bool>[];
  final pcmCtl = StreamController<PcmChunk>.broadcast(sync: true);
  @override
  Stream<PcmChunk> get pcm => pcmCtl.stream;
  @override
  Future<String?> startMp4Recording() async => mp4Path;
  @override
  Future<String?> stopMp4Recording() async => null;
  @override
  Future<bool> isScreenCaptureSupported() async => supported;
  @override
  Stream<ScreenCaptureState> get screenStates => screen.stream;
  @override
  Future<void> startScreenCapture() async {
    screenStarts++;
    screen.add(const ScreenCaptureState(active: true, width: 1280, height: 960));
  }

  @override
  Future<void> stopScreenCapture() async => screen.add(const ScreenCaptureState());
  @override
  Future<void> pushOverlays({
    Uint8List? under,
    Uint8List? over,
    bool clearOver = false,
    required int width,
    required int height,
    required ScreenPlacement placement,
  }) async =>
      overlays.add({
        'under': under?.length,
        'over': over?.length,
        'clearOver': clearOver,
        'width': width,
        'height': height,
        'placement': placement,
      });
}

Future<(StudioController, OutputEngine)> _pump(WidgetTester tester, Size size, {EncoderBackend? backend}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final studio = StudioController(storage: MemoryStorage());
  final output = OutputEngine(studio: studio, backend: backend ?? FakeEncoder());
  await output.init();
  await tester.pumpWidget(ObsTabletApp(
    studio: studio,
    output: output,
    cameras: CameraService(),
    media: MediaService(),
    plugins: PluginManager(createPlatformPluginBackend()),
    devices: DeviceService(),
    networkVideo: NetworkVideoService(),
  ));
  await tester.pump();
  return (studio, output);
}

void main() {
  testWidgets('landscape tablet shows all OBS docks', (tester) async {
    await _pump(tester, const Size(1366, 1024));
    for (final t in ['Scenes', 'Sources', 'Audio Mixer', 'Scene Transitions', 'Controls']) {
      expect(find.text(t), findsOneWidget, reason: t);
    }
    expect(find.text('Start Streaming'), findsOneWidget);
    expect(find.text('Be Right Back'), findsOneWidget);
    expect(find.text('Mic/Aux'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('portrait tablet uses tabs', (tester) async {
    await _pump(tester, const Size(834, 1194));
    expect(find.widgetWithText(Tab, 'Scenes'), findsOneWidget);
    expect(find.widgetWithText(Tab, 'Mixer'), findsOneWidget);
    expect(find.text('Start Recording'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('tapping a scene switches program; studio mode shows preview + program', (tester) async {
    final (studio, output) = await _pump(tester, const Size(1366, 1024));
    await tester.tap(find.text('Be Right Back'));
    await tester.pump();
    expect(studio.programScene.name, 'Be Right Back');
    await tester.pump(const Duration(seconds: 1)); // finish transition

    await tester.tap(find.text('Studio Mode'));
    await tester.pump();
    expect(find.text('Preview'), findsOneWidget);
    expect(find.text('Program'), findsOneWidget);
    expect(find.byKey(const ValueKey('transition-button')), findsOneWidget);
    expect(find.text('Quick Transitions'), findsOneWidget);
    for (final q in ['Cut', 'Fade (300ms)', 'Fade to Black (300ms)']) {
      expect(find.text(q), findsOneWidget, reason: q);
    }

    await tester.tap(find.text('Scene').first);
    await tester.pump();
    expect(studio.previewScene.name, 'Scene');
    expect(studio.programScene.name, 'Be Right Back');
    await tester.tap(find.byKey(const ValueKey('transition-button')));
    await tester.pump(const Duration(seconds: 1));
    expect(studio.programScene.name, 'Scene');

    // Quick transition: Cut swaps right away.
    await tester.tap(find.text('Cut'));
    await tester.pump();
    expect(studio.programScene.name, 'Be Right Back');
    expect(studio.activeTransition, TransitionType.cut);

    // T-bar: half way shows the mix and stays; all the way completes.
    final bar = find.byKey(const ValueKey('t-bar'));
    final box = tester.getRect(bar);
    final gesture = await tester.startGesture(box.centerLeft + const Offset(4, 0));
    await gesture.moveTo(box.center);
    await tester.pump();
    expect(studio.tBar, closeTo(0.5, 0.1));
    expect(studio.programScene.name, 'Be Right Back');
    await gesture.moveTo(box.centerRight + const Offset(20, 0));
    await gesture.up();
    await tester.pump();
    expect(studio.programScene.name, 'Scene');
    expect(studio.tBar, 0);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 3)); // autosave
  });

  testWidgets('docks close, reopen from the Docks menu, and resize', (tester) async {
    final (studio, output) = await _pump(tester, const Size(1366, 1024));
    expect(find.text('File'), findsOneWidget);
    expect(find.text('Docks'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('close-dock-sources')));
    await tester.pump();
    expect(studio.settings.hiddenDocks, ['sources']);
    expect(find.byKey(const ValueKey('dock-sources')), findsNothing);

    await tester.tap(find.text('Docks'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('menu-dock-sources')).first);
    await tester.pumpAndSettle();
    expect(studio.settings.hiddenDocks, isEmpty);
    expect(find.byKey(const ValueKey('dock-sources')), findsOneWidget);

    // Drag the gap after Scenes to the right: Scenes gets wider.
    final before = tester.getSize(find.byKey(const ValueKey('dock-scenes'))).width;
    await tester.drag(find.byKey(const ValueKey('dock-gap-scenes')), const Offset(80, 0));
    await tester.pump();
    final after = tester.getSize(find.byKey(const ValueKey('dock-scenes'))).width;
    expect(after, greaterThan(before + 40));

    // Drag the handle above the docks up: the dock row gets taller.
    final h0 = tester.getSize(find.byKey(const ValueKey('dock-scenes'))).height;
    await tester.drag(find.byKey(const ValueKey('dock-height-handle')), const Offset(0, -60));
    await tester.pump();
    expect(tester.getSize(find.byKey(const ValueKey('dock-scenes'))).height, greaterThan(h0 + 30));

    // Reset Docks restores the defaults.
    await tester.tap(find.text('Docks'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('menu-reset-docks')).first);
    await tester.pumpAndSettle();
    expect(studio.settings.dockWeights, isEmpty);
    expect(studio.settings.dockHeight, 0);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('new sources are previewed in their properties before they go into the scene', (tester) async {
    final (studio, output) = await _pump(tester, const Size(1366, 1024));
    final itemsBefore = studio.programScene.items.length;
    final sourcesBefore = studio.sources.length;
    for (final label in ['Image Slide Show', 'Browser', 'Audio Output Capture', 'Color Source', 'Audio Input Capture']) {
      await tester.tap(find.byTooltip('Add source'));
      await tester.pumpAndSettle();
      expect(find.text(label), findsOneWidget, reason: label);
      await tester.tapAt(const Offset(5, 5)); // close the sheet
      await tester.pumpAndSettle();
    }

    Future<void> addColor() async {
      await tester.tap(find.byTooltip('Add source'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Color Source'));
      await tester.pumpAndSettle();
      if (find.text('Create new').evaluate().isNotEmpty) {
        await tester.tap(find.text('Create new'));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
    }

    // Cancel: the source never reaches the scene.
    await addColor();
    expect(find.byKey(const ValueKey('source-preview')), findsOneWidget);
    expect(find.textContaining('nothing goes live'), findsOneWidget);
    final staged = studio.programScene.items.last;
    expect(staged.visible, isFalse);
    expect(studio.inspectedSourceId, staged.sourceId);
    await tester.tap(find.byKey(const ValueKey('properties-cancel')));
    await tester.pumpAndSettle();
    expect(studio.programScene.items, hasLength(itemsBefore));
    expect(studio.sources, hasLength(sourcesBefore));
    expect(studio.inspectedSourceId, isNull);

    // Add: it shows up.
    await addColor();
    await tester.tap(find.byKey(const ValueKey('properties-add')));
    await tester.pumpAndSettle();
    expect(studio.programScene.items, hasLength(itemsBefore + 1));
    expect(studio.programScene.items.last.visible, isTrue);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('the Mic/Aux meter is live while idle, not only when streaming', (tester) async {
    final enc = FakeEncoder(supported: true);
    final (studio, output) = await _pump(tester, const Size(1366, 1024), backend: enc);
    expect(studio.collection.sources.any((s) => s.type == SourceType.audioInput), isTrue);
    expect(enc.metering, [true]);
    expect(output.isStreaming || output.isRecording, isFalse);

    enc.levelCtl.add(const AudioLevel(0.3, 0.7));
    await tester.pump();
    expect(output.micLevel.rms, 0.3);
    expect(output.micLevel.peak, 0.7);

    // Off in the background, back on when the app returns.
    // The notification shade (inactive) keeps it on; leaving the app stops it.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(enc.metering.last, isTrue);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(enc.metering.last, isFalse);
    expect(output.micLevel.rms, 0);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(enc.metering.last, isTrue);

    // Desktop audio / video sources: the meter follows what the tablet plays.
    final had = studio.collection.sources.any((s) =>
        s.type == SourceType.media || s.type == SourceType.audioOutput || s.type == SourceType.screen);
    if (!had) expect(enc.outputMetering, isEmpty);
    studio.addNewSource(SourceType.audioOutput);
    await tester.pump();
    expect(enc.outputMetering.last, isTrue);
    enc.outputCtl.add(const AudioLevel(0.2, 0.5));
    await tester.pump();
    expect(output.outputLevel.peak, 0.5);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('Docks › Custom Browser Docks adds a web page as a dock', (tester) async {
    final (studio, _) = await _pump(tester, const Size(1366, 1024));
    await tester.tap(find.byKey(const ValueKey('menu-docks')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('menu-browser-docks')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('browser-docks-dialog')), findsOneWidget);

    await tester.enterText(find.byKey(const ValueKey('browser-dock-new-name')), 'Chat');
    await tester.enterText(find.byKey(const ValueKey('browser-dock-new-url')), 'youtube.com/live_chat?v=abc');
    await tester.tap(find.byKey(const ValueKey('browser-dock-add')));
    await tester.pumpAndSettle();
    final d = studio.settings.browserDocks.single;
    expect(d.title, 'Chat');
    expect(d.url, 'https://youtube.com/live_chat?v=abc');
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();

    // Shown with the other docks, closable, and saved with the settings.
    expect(find.byKey(ValueKey('dock-${d.dockId}')), findsOneWidget);
    expect(find.text('Chat'), findsWidgets);
    final saved = OutputSettings.fromJson(studio.settings.toJson()).browserDocks.single;
    expect((saved.title, saved.url), ('Chat', d.url));
    await tester.ensureVisible(find.byKey(ValueKey('close-dock-${d.dockId}')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('close-dock-${d.dockId}')));
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('dock-${d.dockId}')), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('audio sync offset from the mixer; Phone / Encoder (RTMP) properties show the address', (tester) async {
    final enc = FakeEncoder(supported: true);
    final (studio, _) = await _pump(tester, const Size(1366, 1024), backend: enc);
    final mic = studio.sources.firstWhere((s) => s.type == SourceType.audioInput);
    int delayOf() => (((enc.micProcessing.last['inputs'] as List).first as Map)['delayMs'] as num).toInt();

    await tester.tap(find.byKey(ValueKey('sync-offset-${mic.id}')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('sync-offset-dialog')), findsOneWidget);
    for (var i = 0; i < 3; i++) {
      await tester.tap(find.byIcon(Icons.add).last);
      await tester.pump();
    }
    expect(find.text('30 ms'), findsWidgets);
    expect(delayOf(), 30);
    await tester.tap(find.text('Reset'));
    await tester.pump();
    expect(delayOf(), 0);
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();

    // A phone streaming to the tablet: its properties show where to send it.
    final item = studio.addNewSource(SourceType.rtmpInput, name: 'Phone', settings: {'streamKey': 'cam1'});
    final ctx = tester.element(find.byType(Scaffold).first);
    unawaited(showSourceProperties(ctx, item.id));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('rtmp-in-server')), findsOneWidget);
    expect(find.textContaining(':1935/live/cam1'), findsWidgets);
    expect(find.byKey(const ValueKey('rtmp-in-qr')), findsOneWidget);

    // Switch the same source to SRT: the address changes.
    await tester.tap(find.text('SRT'));
    await tester.pumpAndSettle();
    expect(studio.sourceById(item.sourceId)!.settings['protocol'], 'srt');
    expect(find.byKey(const ValueKey('srt-in-url')), findsOneWidget);
    expect(find.textContaining(':9000?streamid=cam1'), findsWidgets);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('Mic adjustments: voice filters in one tap, sent to the audio engine', (tester) async {
    final enc = FakeEncoder(supported: true);
    final (studio, _) = await _pump(tester, const Size(1366, 1024), backend: enc);
    final mic = studio.sources.firstWhere((s) => s.type == SourceType.audioInput);
    List chainOf(Map<String, Object> cfg) => ((cfg['inputs'] as List).first as Map)['chain'] as List;
    expect(enc.micProcessing.last['noiseSuppression'], false);
    expect(chainOf(enc.micProcessing.last), isEmpty);

    Future<void> pick(String key) async {
      await tester.tap(find.byKey(ValueKey('mic-adjust-${mic.id}')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey(key)));
      await tester.pumpAndSettle();
    }

    await pick('mic-adjust-noiseSuppression');
    await pick('mic-adjust-noiseGate');
    await pick('mic-adjust-limiter');
    await pick('mic-boost-12');
    expect(mic.filters.map((f) => f.kind),
        [FilterKind.noiseSuppression, FilterKind.noiseGate, FilterKind.limiter, FilterKind.gain]);
    expect(mic.filterGain, closeTo(3.98, 0.01));
    final cfg = enc.micProcessing.last;
    expect(cfg['noiseSuppression'], isTrue);
    final chain = chainOf(cfg);
    expect(chain.map((s) => (s as Map)['type']), ['gate', 'limiter', 'gain']);
    expect((chain.first as Map)['closeDb'], -32.0);

    // Off again with the same switch.
    await pick('mic-adjust-noiseGate');
    expect(chainOf(enc.micProcessing.last).map((s) => (s as Map)['type']), ['limiter', 'gain']);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('Source toolbar under the canvas: name, Properties, Filters, quick setting', (tester) async {
    final (studio, _) = await _pump(tester, const Size(1366, 1024));
    expect(find.text('No source selected'), findsOneWidget);
    final title = studio.sources.firstWhere((s) => s.type == SourceType.text);
    final item = studio.editingScene.items.firstWhere((i) => i.sourceId == title.id);
    studio.selectItem(item.id);
    await tester.pump();
    expect(find.text(title.name.toUpperCase()), findsOneWidget);
    expect(find.byKey(const ValueKey('context-properties')), findsOneWidget);
    expect(find.byKey(const ValueKey('context-filters')), findsOneWidget);

    await tester.enterText(find.byKey(const ValueKey('context-field')), 'Welcome to church');
    await tester.pump();
    expect(title.settings['text'], 'Welcome to church');

    await tester.tap(find.byKey(const ValueKey('context-filters')));
    await tester.pumpAndSettle();
    expect(find.text('Effect Filters'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('View › Stats shows output health', (tester) async {
    await _pump(tester, const Size(1366, 1024));
    await tester.tap(find.text('View'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('menu-stats')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('stats-dialog')), findsOneWidget);
    expect(find.text('Dropped frames (network)'), findsOneWidget);
    expect(find.text('Inactive'), findsWidgets);
    await tester.pump(const Duration(seconds: 2));
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('A newer build shows an update banner until Later', (tester) async {
    final saved = UpdateService.instance;
    final updates = UpdateService(
      currentBuild: 21,
      fetch: () async => {
        'tag_name': 'build-22',
        'html_url': 'https://github.com/abahvictor360-sketch/Obs/releases/tag/build-22',
        'assets': [
          {'name': 'obspad.apk', 'browser_download_url': 'https://example.com/obspad.apk'},
        ],
      },
    );
    UpdateService.instance = updates;
    addTearDown(() => UpdateService.instance = saved);

    await _pump(tester, const Size(1366, 1024));
    expect(find.byKey(const ValueKey('update-banner')), findsNothing);
    await tester.runAsync(updates.check);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('update-banner')), findsOneWidget);
    expect(find.textContaining('build 22'), findsOneWidget);

    await tester.tap(find.text('Later'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('update-banner')), findsNothing);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('Exit asks first, then saves and closes; About names the developer', (tester) async {
    await _pump(tester, const Size(1366, 1024));
    var exited = 0;
    debugExitOverride = () async => exited++;
    addTearDown(() => debugExitOverride = null);

    await tester.ensureVisible(find.byKey(const ValueKey('exit-button')));
    await tester.tap(find.byKey(const ValueKey('exit-button')));
    await tester.pumpAndSettle();
    expect(find.text('Exit OBSpad?'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'No'));
    await tester.pumpAndSettle();
    expect(exited, 0);

    await tester.ensureVisible(find.byKey(const ValueKey('exit-button')));
    await tester.tap(find.byKey(const ValueKey('exit-button')));
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.widgetWithText(FilledButton, 'Exit')));
    await tester.runAsync(pumpEventQueue);
    await tester.pumpAndSettle();
    expect(exited, 1);

    // File › Exit opens the same confirmation.
    await tester.tap(find.text('File'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('menu-exit')).first);
    await tester.pumpAndSettle();
    expect(find.text('Exit OBSpad?'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'No'));
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('Help'));
    await tester.tap(find.text('Help'));
    await tester.pumpAndSettle();
    if (find.text('About OBSpad').evaluate().isEmpty) {
      // The first tap only closed the File menu.
      await tester.tap(find.text('Help'));
      await tester.pumpAndSettle();
    }
    await tester.tap(find.text('About OBSpad'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('about-dialog')), findsOneWidget);
    expect(find.text('Victor Abah'), findsOneWidget);
    expect(find.text('www.victorabah.com'), findsOneWidget);
    expect(find.byKey(const ValueKey('developer-photo')), findsOneWidget);
    expect(find.textContaining('Version 1.0.0'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('dragging on the canvas moves the selected item', (tester) async {
    final (studio, output) = await _pump(tester, const Size(1366, 1024));
    final title = studio.editingScene.items.firstWhere((i) => studio.sourceById(i.sourceId)!.type == SourceType.text);
    studio.selectItem(title.id);
    await tester.pump();
    final x0 = title.transform.x;

    // The program view's RepaintBoundary covers exactly the displayed canvas.
    final ro = output.programKey.currentContext!.findRenderObject()! as RenderBox;
    final canvasBox = ro.localToGlobal(Offset.zero) & ro.size;
    final scale = canvasBox.width / 1920;
    final start = canvasBox.topLeft + Offset(title.transform.centerX * scale, title.transform.centerY * scale);
    await tester.dragFrom(start, const Offset(80, 0));
    await tester.pump();
    expect(title.transform.x, greaterThan(x0 + 40 / scale));
    await tester.pump(const Duration(seconds: 1)); // flush autosave timer
  });

  testWidgets('starting a stream without a server explains what to do', (tester) async {
    await _pump(tester, const Size(1366, 1024));
    await tester.tap(find.text('Start Streaming'));
    await tester.pump();
    expect(find.text('Add your stream server and key first.'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('settings screen opens and edits the server', (tester) async {
    final (studio, output) = await _pump(tester, const Size(1366, 1024));
    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();
    expect(find.text('Stream Key'), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, 'Server'), 'rtmp://example.com/live');
    await tester.enterText(find.widgetWithText(TextField, 'Stream Key'), 'secret');
    expect(studio.settings.publishUrl, 'rtmp://example.com/live/secret');
    unawaited(studio.save());
  });

  testWidgets('picking Facebook Live in Settings leaves only the stream key', (tester) async {
    final (studio, output) = await _pump(tester, const Size(1366, 1024));
    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextField, 'Server'), findsOneWidget);
    await tester.tap(find.text('Custom'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Facebook Live').last);
    await tester.pumpAndSettle();
    expect(studio.settings.service, 'Facebook Live');
    expect(find.widgetWithText(TextField, 'Server'), findsNothing);
    expect(find.byKey(const ValueKey('preset-server-note')), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, 'Stream Key'), 'rtmps://live-api-s.facebook.com:443/rtmp/FB-42-x');
    await tester.pump();
    expect(studio.settings.streamKey, 'FB-42-x');
    expect(studio.settings.publishUrl, 'rtmps://live-api-s.facebook.com:443/rtmp/FB-42-x');

    // Telegram gives each account its own server: the Server field returns,
    // emptied of Facebook's, with instructions.
    await tester.tap(find.text('Facebook Live').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Telegram').last);
    await tester.pumpAndSettle();
    expect(studio.settings.server, '');
    expect(find.widgetWithText(TextField, 'Server'), findsOneWidget);
    expect(find.byKey(const ValueKey('service-help')), findsOneWidget);
    unawaited(studio.save());
  });

  testWidgets('screen capture source switches the output to native compositing', (tester) async {
    final enc = FakeEncoder(supported: true);
    final (studio, output) = await _pump(tester, const Size(1366, 1024), backend: enc);
    studio.updateSettings((s) => s.setOutputSize(1280, 720)); // a 720p output

    // Put a Screen Capture source under the title (index 2 of 4).
    final screen = studio.addNewSource(SourceType.screen);
    studio.moveItem(screen.id, OrderMove.down);
    await tester.pump(const Duration(seconds: 1));
    expect(studio.screenItemIndex(studio.programScene), 2);
    expect(find.textContaining('Screen capture is off'), findsOneWidget);

    await tester.runAsync(() async {
      await output.debugStartEncoder();
      await output.debugCaptureFrame();
    });
    expect(enc.frames, isEmpty);
    expect(enc.overlays, hasLength(1));
    final first = enc.overlays.single;
    expect(first['under'], 1280 * 720 * 4);
    expect(first['over'], 1280 * 720 * 4);
    expect(first['clearOver'], false);
    expect(first['placement'], const ScreenPlacement(x: 0, y: 0, width: 1280, height: 720));

    // The under layer holds the live camera, so it refreshes at ~15 fps; the
    // static title layer above is not read back again.
    await tester.runAsync(output.debugCaptureFrame);
    expect(enc.overlays, hasLength(2));
    expect(enc.overlays.last['under'], isNotNull);
    expect(enc.overlays.last['over'], isNull);
    expect(enc.overlays.last['clearOver'], false);

    // With the camera hidden, an unchanged scene needs no readback at all.
    final camera = studio.programScene.items.firstWhere((i) => studio.sourceById(i.sourceId)!.type == SourceType.camera);
    studio.setItemVisible(camera.id, false);
    await tester.pump(const Duration(seconds: 1));
    await tester.runAsync(output.debugCaptureFrame); // picks up the change
    final n = enc.overlays.length;
    for (var i = 0; i < 3; i++) {
      await tester.runAsync(output.debugCaptureFrame);
    }
    expect(enc.overlays, hasLength(n));

    // Moving the screen item sends the new placement.
    studio.updateTransform(screen.id, (t) => t.x = 960, persist: true);
    await tester.pump();
    await tester.runAsync(output.debugCaptureFrame);
    expect(enc.overlays, hasLength(n + 1));
    expect((enc.overlays.last['placement']! as ScreenPlacement).x, 640);

    // Starting capture updates the on-canvas status card.
    await tester.tap(find.byTooltip('Start screen capture'));
    await tester.pump();
    expect(enc.screenStarts, 1);
    expect(find.textContaining('Capturing your screen'), findsOneWidget);

    // Hiding the screen source goes back to plain frames.
    studio.setItemVisible(screen.id, false);
    await tester.pump(const Duration(seconds: 1));
    await tester.runAsync(output.debugCaptureFrame);
    expect(enc.frames, hasLength(1));
  });

  testWidgets('Send to a Video Call: steps per app, Telegram streaming, and a clean Call Feed', (tester) async {
    final (studio, _) = await _pump(tester, const Size(1366, 1024));
    await tester.tap(find.text('Tools'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('menu-video-call')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('video-call-sheet')), findsOneWidget);
    expect(find.textContaining('Share › Screen'), findsOneWidget); // Zoom
    expect(find.byKey(const ValueKey('video-call-telegram-stream')), findsNothing);

    await tester.tap(find.text('WhatsApp'));
    await tester.pumpAndSettle();
    expect(find.textContaining('WhatsApp video call'), findsOneWidget);
    await tester.tap(find.text('Telegram'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('video-call-telegram-stream')), findsOneWidget);

    // The Call Feed: only the Program, with scenes on tap.
    await tester.ensureVisible(find.byKey(const ValueKey('open-call-feed')));
    await tester.tap(find.byKey(const ValueKey('open-call-feed')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('call-feed')), findsOneWidget);
    expect(find.byKey(const ValueKey('call-feed-controls')), findsOneWidget);
    final brb = studio.scenes.firstWhere((s) => s.name == 'Be Right Back');
    await tester.tap(find.byKey(ValueKey('call-feed-scene-${brb.id}')));
    await tester.pump(const Duration(seconds: 1));
    expect(studio.programScene.name, 'Be Right Back');
    // Controls slide away so callers see only the Program.
    await tester.pump(CallFeedScreen.controlsTimeout + const Duration(seconds: 1));
    await tester.pumpAndSettle();
    final bar = tester.getRect(find.byKey(const ValueKey('call-feed-controls')));
    expect(bar.top, greaterThanOrEqualTo(1024));
    await tester.tapAt(const Offset(683, 400));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('call-feed-close')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('call-feed')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('recording alone uses the high recording bitrate, not the stream bitrate', (tester) async {
    final enc = FakeEncoder(supported: true)..mp4Path = '/sdcard/Movies/test.mp4';
    final (studio, output) = await _pump(tester, const Size(1366, 1024), backend: enc);
    studio.updateSettings((s) => s.setOutputSize(1280, 720)); // a 720p output
    expect(studio.settings.videoBitrateKbps, 2500);
    await tester.runAsync(output.startRecording);
    expect(output.isRecording, isTrue);
    expect(enc.configs.single.videoBitrateKbps, 8000); // 720p30, automatic
    await tester.runAsync(output.stopRecording);

    studio.updateSettings((s) => s.recordingBitrateKbps = -1);
    await tester.runAsync(output.startRecording);
    expect(enc.configs.last.videoBitrateKbps, 2500);
    await tester.runAsync(output.stopRecording);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('Network outputs: Full HD 16:9 with 1 s keyframes, also while recording; 2K is kept', (tester) async {
    final enc = FakeEncoder(supported: true)..mp4Path = '/sdcard/Movies/test.mp4';
    final (studio, output) = await _pump(tester, const Size(1366, 1024), backend: enc);
    studio.updateSettings((s) => s.setOutputSize(1280, 720)); // a 720p output
    expect((studio.settings.outputWidth, studio.settings.outputHeight), (1280, 720));
    await tester.runAsync(() => output.vcast.setLink(true));
    expect(output.vcast.active, isTrue);
    expect((enc.configs.last.width, enc.configs.last.height), (1920, 1080));
    expect(enc.configs.last.keyframeIntervalSec, 1);
    // Recording while casting keeps Full HD: the TV keeps its picture.
    final starts = enc.configs.length;
    await tester.runAsync(output.startRecording);
    expect(enc.configs.length, starts);
    expect(output.vcast.active, isTrue);
    await tester.runAsync(output.stopRecording);
    // A 2K output is kept as it is.
    await tester.runAsync(() => output.vcast.setLink(false));
    studio.updateSettings((s) {
      s.outputWidth = 2560;
      s.outputHeight = 1440;
    });
    await tester.runAsync(() => output.vcast.setLink(true));
    expect((enc.configs.last.width, enc.configs.last.height), (2560, 1440));
    await tester.runAsync(output.vcast.stopAll);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('Network outputs: an encoder already running at 720p moves to Full HD and back',
      (tester) async {
    final enc = FakeEncoder(supported: true);
    final (studio, output) = await _pump(tester, const Size(1366, 1024), backend: enc);
    studio.updateSettings((s) => s.setOutputSize(1280, 720)); // a 720p output
    Future<void> wait() async {
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    // Send Sound to Vipad (VBAN) runs the encoder at the output size.
    await tester.runAsync(() => output.startVban(host: '127.0.0.1', port: 39999));
    expect((enc.configs.last.width, enc.configs.last.height), (1280, 720));
    await tester.runAsync(() => output.vcast.setLink(true));
    await wait();
    expect((enc.configs.last.width, enc.configs.last.height), (1920, 1080));
    await tester.runAsync(output.vcast.stopAll);
    await wait();
    expect((enc.configs.last.width, enc.configs.last.height), (1280, 720)); // back to the output size
    await tester.runAsync(output.stopVban);

    // Sizes: 16:9 to Full HD, other shapes to 1080 lines, big ones as they are.
    expect(OutputEngine.castSize(1280, 720), (1920, 1080));
    expect(OutputEngine.castSize(960, 720), (1440, 1080));
    expect(OutputEngine.castSize(1080, 1920), (1080, 1920));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('Capture pipeline: the next frame is captured while the encoder is busy; only the newest waits',
      (tester) async {
    final enc = _SlowEncoder();
    final (_, output) = await _pump(tester, const Size(1366, 1024), backend: enc);
    await tester.runAsync(() => output.vcast.setLink(true));
    await tester.runAsync(() async {
      enc.gate = Completer<void>();
      final before = enc.frames.length;
      final lagged = output.laggedFrames;
      await output.debugCaptureFrame(); // goes to the encoder, which is busy
      await output.debugCaptureFrame(); // captured anyway, waits
      await output.debugCaptureFrame(); // replaces the waiting one
      expect(enc.frames.length, before + 1);
      expect(output.laggedFrames, greaterThan(lagged)); // (the frame timer captures too)
      enc.gate!.complete();
      enc.gate = null;
      enc.gate = Completer<void>(); // busy again: only the newest waiting frame got through
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(enc.frames.length, before + 2);
      enc.gate!.complete();
      enc.gate = null;
    });
    await tester.runAsync(output.vcast.stopAll);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('Tools › Show Program in a Web Browser: turns the web link on, with a QR code and the address', (tester) async {
    final enc = FakeEncoder(supported: true);
    final (studio, output) = await _pump(tester, const Size(1366, 1024), backend: enc);
    await tester.tap(find.text('Tools'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('menu-web-view')));
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(output.vcast.linkOn, isTrue);
    expect(output.vcast.active, isTrue);
    expect(find.byKey(const ValueKey('vcast-web-qr')), findsOneWidget);
    expect(find.textContaining(':${output.vcast.server.port}/'), findsWidgets);
    expect(find.text('Watch in a web browser, VLC or Kodi'), findsOneWidget);
    // The microphone goes with the picture; the sheet says so, or warns.
    final sound = tester.widget<Text>(find.byKey(const ValueKey('vcast-sound'))).data!;
    final mic = studio.collection.sources.where((s) => s.type == SourceType.audioInput).firstOrNull;
    if (mic == null) {
      expect(sound, startsWith('No microphone'));
    } else {
      expect(sound, 'Sound: ${mic.name} and video sound, as set in the Audio Mixer.');
      studio.setMuted(mic.id, true);
      await tester.pump();
      expect(tester.widget<Text>(find.byKey(const ValueKey('vcast-sound'))).data, startsWith('Microphone muted'));
    }
    expect(tester.takeException(), isNull);
    await tester.runAsync(output.vcast.stopAll);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('Tools › Send Program to OBS: finds the receiver, sends, shows it, stops', (tester) async {
    final enc = FakeEncoder(supported: true);
    final (_, output) = await _pump(tester, const Size(1366, 1024), backend: enc);
    // "OBS": a Vcast Screen Receiver on this machine (OBSpad's own, same protocol).
    late VcastReceiverService rx;
    final decoder = _RxDecoder();
    await tester.runAsync(() async {
      rx = VcastReceiverService(decoder: decoder, basePort: 25000 + DateTime.now().millisecond * 7);
      rx.sync({'obs': 'Hall OBS'});
      while (rx.feed('obs')?.port == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    Future<void> settle(int n) async {
      for (var i = 0; i < n; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150)));
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    await tester.tap(find.text('Tools'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('menu-vcast-send')));
    await settle(40); // the search: two rounds of discovery
    final row = find.text('Hall OBS');
    expect(row, findsOneWidget);
    await tester.tap(find.descendant(of: find.ancestor(of: row, matching: find.byType(ListTile)), matching: find.text('Send')));
    await settle(12);
    expect(output.vcastSender.connected, 1);
    expect(output.vcastBusy, isTrue);
    expect(tester.widget<Text>(find.byKey(const ValueKey('vcast-send-status'))).data, startsWith('Sending to Hall OBS'));
    expect(rx.feed('obs')!.state, VcastReceiverState.live);
    expect(find.byKey(const ValueKey('vcast-sound')), findsOneWidget);
    await tester.tap(find.text('Stop'));
    await settle(6);
    expect(output.vcastSender.active, isFalse);
    expect(tester.takeException(), isNull);
    await tester.runAsync(() async {
      rx.sync({});
      rx.dispose();
    });
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('Tools › Send Sound to Vipad: VBAN starts and stops; a bad Vipad Link code is explained', (tester) async {
    final enc = FakeEncoder(supported: true);
    final (_, output) = await _pump(tester, const Size(1366, 1024), backend: enc);
    Future<void> settle([int n = 6]) async {
      for (var i = 0; i < n; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    await tester.tap(find.text('Tools'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('menu-vipad')));
    await settle();
    expect(find.text('Send Sound to Vipad'), findsOneWidget);

    // VBAN to a computer.
    await tester.enterText(find.byKey(const ValueKey('vban-host')), '127.0.0.1');
    await tester.ensureVisible(find.byKey(const ValueKey('vban-start')));
    await tester.tap(find.byKey(const ValueKey('vban-start')));
    await settle();
    expect(output.vbanActive, isTrue);
    expect(enc.pcmTaps.last, isTrue);
    expect(tester.widget<Text>(find.byKey(const ValueKey('vban-status'))).data, 'Sending to 127.0.0.1:6980 as "OBSpad"');
    await tester.tap(find.byKey(const ValueKey('vban-stop')));
    await settle();
    expect(output.vbanActive, isFalse);

    // Vipad Link: a code that isn't one.
    await tester.enterText(find.byKey(const ValueKey('vipad-code')), 'hello');
    await tester.tap(find.byKey(const ValueKey('vipad-join')));
    await settle();
    expect(tester.widget<Text>(find.byKey(const ValueKey('vipad-link-status'))).data, contains('6-letter code'));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('Teleport: source properties list senders; the plugin shows its settings', (tester) async {
    final (studio, _) = await _pump(tester, const Size(1366, 1024));
    final item = studio.addNewSource(SourceType.teleportInput, name: 'OBS PC');
    final ctx = tester.element(find.byType(Scaffold).first);
    unawaited(showSourceProperties(ctx, item.id));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byKey(const ValueKey('teleport-in-address')), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('teleport-in-address')), '192.168.1.30:43210');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(studio.sourceById(item.sourceId)!.settings['teleport'], '192.168.1.30:43210');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('Network Microphone: code and QR for Vipad, VBAN address and stream filter', (tester) async {
    final (studio, _) = await _pump(tester, const Size(1366, 1024));
    final item = studio.addNewSource(SourceType.networkMic, name: 'Pastor mic');
    final src = studio.sourceById(item.sourceId)!;
    final code = src.settings['code'] as String;
    expect(code, hasLength(6));
    final ctx = tester.element(find.byType(Scaffold).first);
    unawaited(showSourceProperties(ctx, item.id));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byKey(const ValueKey('netmic-qr')), findsOneWidget);
    expect(tester.widget<SelectableText>(find.byKey(const ValueKey('netmic-code'))).data,
        '${code.substring(0, 3)}-${code.substring(3)}');
    expect(find.byKey(const ValueKey('netmic-status')), findsOneWidget);
    await tester.tap(find.text('New code'));
    await tester.pump();
    expect(studio.sourceById(item.sourceId)!.settings['code'], isNot(code));

    await tester.tap(find.text('VBAN'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(studio.sourceById(item.sourceId)!.settings['mode'], 'vban');
    expect(find.byKey(const ValueKey('netmic-vban-address')), findsOneWidget);
    expect(find.byKey(const ValueKey('netmic-vban-status')), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('netmic-vban-stream')), 'Pastor mic');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(studio.sourceById(item.sourceId)!.settings['stream'], 'Pastor mic');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });
}

/// Records nothing: the "OBS" receiver in the Send to OBS test.
class _RxDecoder implements StreamInDecoder {
  @override
  void Function(String id, int width, int height)? onSize;
  @override
  void Function(String id, String message)? onError;
  @override
  Future<int?> open(String id) async => 1;
  @override
  void videoConfig(String id, Uint8List avcc) {}
  @override
  void video(String id, Uint8List data, {required bool keyframe}) {}
  @override
  void audioConfig(String id, Uint8List asc) {}
  @override
  void audio(String id, Uint8List data) {}
  @override
  void close(String id) {}
}

/// An encoder that takes its time with each frame.
class _SlowEncoder extends FakeEncoder {
  _SlowEncoder() : super(supported: true);
  Completer<void>? gate;

  @override
  Future<void> pushFrame(Uint8List rgba, int width, int height) async {
    await super.pushFrame(rgba, width, height);
    await gate?.future;
  }
}
