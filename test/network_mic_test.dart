// The Network Microphone source: a microphone on another device (Vipad's
// desktop app over VBAN) is a source in OBSpad, with a fader, in the mix.

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:obs_tablet/core/models.dart';
import 'package:obs_tablet/core/storage.dart';
import 'package:obs_tablet/core/studio_controller.dart';
import 'package:obs_tablet/live/live_inputs.dart';
import 'package:obs_tablet/live/rtmp_input_service.dart';
import 'package:obs_tablet/ndi/ndi_input_service.dart';
import 'package:obs_tablet/output/output_engine.dart';
import 'package:obs_tablet/vipad/network_mic.dart';

import 'live_inputs_test.dart' show FakeDecoder, FakeNdi;
import 'widget_test.dart' show FakeEncoder;

const _vipad = String.fromEnvironment('VIPAD_REPO', defaultValue: '/home/user/abahvictor360-sketch/vipad');
bool get _vban {
  try {
    return File('$_vipad/electron/vban.cjs').existsSync() && Process.runSync('node', ['-e', '1']).exitCode == 0;
  } catch (_) {
    return false;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Vipad Link page PCM decodes to floats; codes are easy to read', () {
    expect(NetworkMicService.decodePcm(base64Encode(Uint8List.fromList([0, 0x40, 0, 0x80, 0xFF, 0x7F]))),
        [0.5, -1.0, 32767 / 32768]);
    expect(newVipadCode(), matches(RegExp(r'^[A-HJKMNP-Z2-9]{6}$')));
    final s = SourceType.networkMic;
    expect((s.isVisual, s.hasAudio, s.isLiveInput), (false, true, true));
  });

  test('Network Microphone (VBAN): the Vipad desktop app\'s mic is in OBSpad\'s mix, with fader and stream filter',
      () async {
    final port = 30000 + Random().nextInt(20000);
    final studio = StudioController(storage: MemoryStorage());
    final enc = FakeEncoder(supported: true);
    final output = OutputEngine(studio: studio, backend: enc);
    await output.init();
    final inputs = LiveInputs(
      ndi: NdiInputService(backend: FakeNdi()),
      rtmp: RtmpInputService(decoder: FakeDecoder(), port: 20000 + Random().nextInt(9000)),
      networkMic: NetworkMicService(vbanPort: port),
    );
    final tracker = LiveInputsTracker(studio, inputs, output: output);
    final dir = Directory.systemTemp.createTempSync('netmic');
    Future<void> send(String stream) async {
      final js = File('${dir.path}/tx.js')
        ..writeAsStringSync('''
const { createSender } = require(${jsonEncode('$_vipad/electron/vban.cjs')});
const tx = createSender({ host: '127.0.0.1', port: $port, streamName: ${jsonEncode(stream)} });
const s = new Int16Array(512 * 2).fill(8000);
let n = 0;
const t = setInterval(() => { tx.send(48000, 2, s); if (++n === 10) { clearInterval(t); setTimeout(() => tx.close(), 50); } }, 10);
''');
      final r = await Process.run('node', [js.path]);
      expect(r.exitCode, 0, reason: '${r.stderr}');
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }

    try {
      final item = studio.addNewSource(SourceType.networkMic, name: 'Pastor mic', settings: {'mode': 'vban'});
      final src = studio.sourceById(item.sourceId)!;
      expect(studio.audioSources, contains(src)); // a fader in the Audio Mixer
      expect(enc.liveAudio.last.map((m) => m['id']), contains(src.id)); // in the stream mix
      await Future<void>.delayed(const Duration(milliseconds: 200)); // listening
      expect(inputs.networkMic.feed(src.id)!.status, 'listening');

      await send('Vipad');
      final pushes = enc.livePushes.where((p) => p.$1 == src.id).toList();
      expect(pushes.length, 20); // 10 x 512 frames in 256-frame packets
      expect((pushes.first.$2, pushes.first.$3, pushes.first.$4), (512, 2, 48000));
      final feed = inputs.networkMic.feed(src.id)!;
      expect(feed.hearing, isTrue);
      expect(feed.from, '127.0.0.1 · Vipad');
      expect(feed.format, '48 kHz · 2 ch');

      studio.setVolume(src.id, 0.3);
      expect(enc.liveAudio.last.firstWhere((m) => m['id'] == src.id)['gain'], 0.3);

      // Listening to the "Pastor mic" stream only: another stream is ignored.
      studio.updateSourceSettings(src.id, {'stream': 'Pastor mic'});
      final before = enc.livePushes.length;
      await send('Choir');
      expect(enc.livePushes.length, before);
      await send('pastor MIC');
      expect(enc.livePushes.length, before + 20);
    } finally {
      tracker.dispose();
      inputs.dispose();
      studio.dispose();
      dir.deleteSync(recursive: true);
    }
  }, skip: _vban ? false : 'the Vipad repo (electron/vban.cjs) or node not available');
}
