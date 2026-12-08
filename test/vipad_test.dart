// Sound to Vipad: VBAN (Vipad desktop's Link › VBAN › Receive, Voicemeeter).

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:obs_tablet/core/storage.dart';
import 'package:obs_tablet/core/studio_controller.dart';
import 'package:obs_tablet/output/encoder_backend.dart';
import 'package:obs_tablet/output/output_engine.dart';
import 'package:obs_tablet/vipad/vban.dart';

import 'widget_test.dart' show FakeEncoder;

const _vipad = String.fromEnvironment('VIPAD_REPO', defaultValue: '/home/user/abahvictor360-sketch/vipad');
bool get _hasVipad {
  try {
    return File('$_vipad/electron/vban.cjs').existsSync() && Process.runSync('node', ['--version']).exitCode == 0;
  } catch (_) {
    return false;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('VBAN packet: header, rate index, 16-bit little-endian samples, at most 256 frames', () {
    final p = vbanPacket(
        streamName: 'OBSpad', sampleRate: 48000, channels: 2, frame: 7, samples: Int16List.fromList([1, -2, 300, -32768]));
    expect(String.fromCharCodes(p.sublist(0, 4)), 'VBAN');
    expect((p[4], p[5], p[6], p[7]), (3, 1, 1, 1)); // 48 kHz, 2 frames, 2 channels, int16
    expect(String.fromCharCodes(p.sublist(8, 14)), 'OBSpad');
    final b = ByteData.sublistView(p);
    expect(b.getUint32(24, Endian.little), 7);
    expect([for (var i = 0; i < 4; i++) b.getInt16(28 + i * 2, Endian.little)], [1, -2, 300, -32768]);
    expect(() => vbanPacket(streamName: 'x', sampleRate: 47000, channels: 1, frame: 0, samples: Int16List(4)),
        throwsArgumentError);
    expect(() => vbanPacket(streamName: 'x', sampleRate: 48000, channels: 2, frame: 0, samples: Int16List(1024)),
        throwsArgumentError);
  });

  test('Program sound to Vipad: Vipad\'s own VBAN receiver gets OBSpad\'s mix, in order, sample for sample',
      () async {
    final dir = Directory.systemTemp.createTempSync('vban');
    final port = 30000 + Random().nextInt(20000);
    // The Vipad desktop app's receiver (electron/vban.cjs), as in Link › VBAN › Receive.
    final js = File('${dir.path}/rx.js')..writeAsStringSync('''
const { createReceiver } = require(${jsonEncode('$_vipad/electron/vban.cjs')});
const got = [];
const rx = createReceiver({ port: $port, streamName: '', onAudio: (p) => got.push(p) });
console.log('READY');
setTimeout(() => {
  rx.close();
  const frames = got.reduce((n, p) => n + p.frames, 0);
  const seq = got.every((p, i) => i === 0 || p.frame === got[i - 1].frame + 1);
  const first = got.length ? Array.from(got[0].samples.slice(0, 6)) : [];
  console.log(JSON.stringify({ packets: got.length, frames, seq, rate: got[0]?.sampleRate, channels: got[0]?.channels,
    stream: got[0]?.streamName, from: got[0]?.from, first }));
}, 2500);
''');
    final node = await Process.start('node', [js.path]);
    final out = StringBuffer();
    node.stdout.transform(utf8.decoder).listen(out.write);
    node.stderr.transform(utf8.decoder).listen(out.write);
    while (!out.toString().contains('READY')) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }

    final studio = StudioController(storage: MemoryStorage());
    final enc = FakeEncoder(supported: true);
    final output = OutputEngine(studio: studio, backend: enc);
    await output.init();
    await output.startVban(host: '127.0.0.1', port: port);
    expect(output.vbanActive, isTrue);
    expect(enc.pcmTaps.last, isTrue); // the mixer hands out its sound
    expect(output.encoderConfig, isNotNull); // the encoder (and so the mix) runs

    // 20 blocks of the Program's mix: a 440 Hz tone, 48 kHz stereo, like the encoder's.
    for (var k = 0; k < 20; k++) {
      final pcm = Float32List(1024 * 2);
      for (var i = 0; i < 1024; i++) {
        final v = 0.5 * sin(2 * pi * 440 * (k * 1024 + i) / 48000);
        pcm[i * 2] = v;
        pcm[i * 2 + 1] = -v;
      }
      enc.pcmCtl.add(PcmChunk(pcm, 48000, 2));
      await Future<void>.delayed(const Duration(milliseconds: 21));
    }
    await node.exitCode;
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final res = jsonDecode(out.toString().split('\n').lastWhere((l) => l.startsWith('{'))) as Map<String, dynamic>;
    expect(res['packets'], output.vban!.packets);
    expect(res['frames'], 20 * 1024); // nothing lost on the way
    expect(res['seq'], isTrue);
    expect((res['rate'], res['channels'], res['stream']), (48000, 2, 'OBSpad'));
    final first = (res['first'] as List).cast<int>();
    for (var i = 0; i < 3; i++) {
      final v = (0.5 * sin(2 * pi * 440 * i / 48000) * 32767).round();
      expect((first[i * 2], first[i * 2 + 1]), (v, -v));
    }

    await output.stopVban();
    expect(output.vbanActive, isFalse);
    expect(enc.pcmTaps.last, isFalse);
    dir.deleteSync(recursive: true);
  }, skip: _hasVipad ? false : 'the Vipad repo (electron/vban.cjs) or node not available');
}
