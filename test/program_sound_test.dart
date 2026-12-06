// Sound that goes out with the Program (stream, recordings, TVs, web
// browsers): videos and live cameras, also inside nested scenes.

import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:obs_tablet/core/models.dart';
import 'package:obs_tablet/core/storage.dart';
import 'package:obs_tablet/core/studio_controller.dart';
import 'package:obs_tablet/live/live_inputs.dart';
import 'package:obs_tablet/live/rtmp_input_service.dart';
import 'package:obs_tablet/ndi/ndi_input_service.dart';
import 'package:obs_tablet/output/media_audio_bridge.dart';
import 'package:obs_tablet/output/output_engine.dart';
import 'package:obs_tablet/render/media_services.dart';
import 'package:video_player/video_player.dart';

import 'live_inputs_test.dart' show FakeDecoder, FakeNdi;
import 'widget_test.dart' show FakeEncoder;

/// Every media source has a (not started) player.
class _Media extends MediaService {
  final _c = <String, VideoPlayerController>{};
  @override
  VideoPlayerController? controllerFor(String sourceId) =>
      _c.putIfAbsent(sourceId, () => VideoPlayerController.file(File('/videos/$sourceId.mp4')));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a video and a phone camera inside a nested scene on Program are heard over the network', () async {
    SceneItem item(Source s) => SceneItem(id: newId('item'), sourceId: s.id, transform: ItemTransform());
    final video = Source(id: 'video', name: 'Sermon video', type: SourceType.media)..settings['path'] = '/v.mp4';
    final phone = Source(id: 'phone', name: 'Phone', type: SourceType.rtmpInput)..settings['streamKey'] = 'cam1';
    final other = Source(id: 'other', name: 'Next video', type: SourceType.media)..settings['path'] = '/n.mp4';
    final inner = Scene(id: 'inner', name: 'Video + camera', items: [item(video), item(phone)]);
    final nested = Source(id: 'nested', name: 'Video + camera', type: SourceType.scene)..settings['sceneId'] = 'inner';
    final main = Scene(id: 'main', name: 'Service', items: [item(nested)]);
    final next = Scene(id: 'next', name: 'Next', items: [item(other)]);
    final studio = StudioController(
        storage: MemoryStorage(),
        collection: SceneCollection(
            name: 'Sunday',
            sources: [video, phone, other, nested],
            scenes: [main, inner, next],
            programSceneId: 'main',
            previewSceneId: 'next'));

    // On Program: through the nested scene. The video in Preview is not.
    expect(studio.programSources.map((s) => s.id), containsAll(['nested', 'video', 'phone']));
    expect(studio.programSources.map((s) => s.id), isNot(contains('other')));

    final enc = FakeEncoder(supported: true);
    final output = OutputEngine(studio: studio, backend: enc);
    await output.init();
    final bridge = MediaAudioBridge(studio, _Media(), output);
    final inputs = LiveInputs(
      ndi: NdiInputService(backend: FakeNdi()),
      rtmp: RtmpInputService(decoder: FakeDecoder(), port: 20000 + Random().nextInt(20000)),
    );
    final tracker = LiveInputsTracker(studio, inputs, output: output);
    try {
      // The video's sound goes to the native mixer (the encoder: stream, TVs, browsers).
      final media = bridge.describe();
      expect(media.map((m) => m['id']), ['video']);
      expect((media.single['path'], media.single['gain']), ('/v.mp4', 1.0));
      // The phone camera's sound too.
      expect(enc.liveAudio.last.map((m) => m['id']), ['phone']);

      // Hiding the nested scene takes both off.
      studio.setItemVisible(main.items.single.id, false);
      expect(bridge.describe(), isEmpty);
      expect(enc.liveAudio.last, isEmpty);
    } finally {
      tracker.dispose();
      inputs.dispose();
      bridge.dispose();
    }
  });
}
