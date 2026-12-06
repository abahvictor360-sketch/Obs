// Sound from phone cameras on Network Video: IP Webcam streams its
// microphone as /audio.wav next to its /video picture; OBSpad mixes it into
// the stream (and so into TVs and web browsers), like a phone over RTMP.

import 'dart:async';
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
import 'package:obs_tablet/network_video/mjpeg.dart';
import 'package:obs_tablet/network_video/network_video_service.dart';
import 'package:obs_tablet/network_video/transport_io.dart' as transport;
import 'package:obs_tablet/network_video/wav_stream.dart';
import 'package:obs_tablet/output/output_engine.dart';

import 'live_inputs_test.dart' show FakeDecoder, FakeNdi;
import 'widget_test.dart' show FakeEncoder;

final _jpeg = File('test/fixtures/frame_a.jpg').readAsBytesSync();

/// A WAV header for an endless stream (sizes 0xFFFFFFFF, like IP Webcam).
Uint8List _wavHeader(int rate, int channels) {
  final b = ByteData(44);
  void tag(int o, String s) {
    for (var i = 0; i < 4; i++) {
      b.setUint8(o + i, s.codeUnitAt(i));
    }
  }

  tag(0, 'RIFF');
  b.setUint32(4, 0xFFFFFFFF, Endian.little);
  tag(8, 'WAVE');
  tag(12, 'fmt ');
  b.setUint32(16, 16, Endian.little);
  b.setUint16(20, 1, Endian.little);
  b.setUint16(22, channels, Endian.little);
  b.setUint32(24, rate, Endian.little);
  b.setUint32(28, rate * channels * 2, Endian.little);
  b.setUint16(32, channels * 2, Endian.little);
  b.setUint16(34, 16, Endian.little);
  tag(36, 'data');
  b.setUint32(40, 0xFFFFFFFF, Endian.little);
  return b.buffer.asUint8List();
}

/// [n] samples of a 440 Hz tone, 16-bit little endian, mono.
Uint8List _tone(int n, int rate, int from) {
  final b = ByteData(n * 2);
  for (var i = 0; i < n; i++) {
    b.setInt16(i * 2, (sin(2 * pi * 440 * (from + i) / rate) * 16000).round(), Endian.little);
  }
  return b.buffer.asUint8List();
}

Future<void> _until(bool Function() ok, {Duration timeout = const Duration(seconds: 10)}) async {
  final end = DateTime.now().add(timeout);
  while (!ok()) {
    if (DateTime.now().isAfter(end)) throw TimeoutException('condition not met');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // These tests talk to a real local server (the fake phone).
  HttpOverrides.global = null;

  test('WAV stream: header and samples split anywhere, 16-bit to float', () {
    final got = <double>[];
    var info = (0, 0);
    final r = WavStreamReader((pcm, rate, ch) {
      got.addAll(pcm);
      info = (rate, ch);
    }, blockFrames: 1);
    final bytes = [..._wavHeader(16000, 2), 0x00, 0x40, 0x00, 0xC0, 0xFF, 0x7F, 0x00, 0x80, 1, 0, 2, 0];
    // One byte at a time: the header and every sample are split.
    for (final b in bytes) {
      r.add([b]);
    }
    expect(info, (16000, 2));
    expect(got.take(4), [0.5, -0.5, 32767 / 32768, -1.0]);
    expect(() => WavStreamReader((_, _, _) {}).add(List.filled(64, 1)), throwsFormatException);
  });

  test('IP Webcam: the phone\'s sound is mixed with its picture (fader, mute, off switch); DroidCam has none',
      () async {
    // A fake IP Webcam: /video (MJPEG) and /audio.wav (endless 44.1 kHz mono).
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var audioRequests = 0;
    server.listen((req) async {
      final res = req.response..bufferOutput = false;
      if (req.uri.path == '/video') {
        res.headers.contentType = ContentType('multipart', 'x-mixed-replace', parameters: {'boundary': 'b'});
        for (var i = 0; i < 200; i++) {
          res.add([...'--b\r\nContent-Type: image/jpeg\r\nContent-Length: ${_jpeg.length}\r\n\r\n'.codeUnits, ..._jpeg, 13, 10]);
          try {
            await res.flush();
          } catch (_) {
            return;
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      } else if (req.uri.path == '/audio.wav') {
        audioRequests++;
        res.headers.contentType = ContentType('audio', 'wav');
        res.add(_wavHeader(44100, 1));
        for (var i = 0; i < 200; i++) {
          res.add(_tone(2205, 44100, i * 2205)); // 50 ms
          try {
            await res.flush();
          } catch (_) {
            return;
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      } else {
        res.statusCode = 404;
      }
      await res.close();
    });

    final studio = StudioController(storage: MemoryStorage());
    final enc = FakeEncoder(supported: true);
    final output = OutputEngine(studio: studio, backend: enc);
    await output.init();
    final service = NetworkVideoService(opener: transport.openHttpStream);
    final videoTracker = NetworkVideoTracker(studio, service);
    final inputs = LiveInputs(
      ndi: NdiInputService(backend: FakeNdi()),
      rtmp: RtmpInputService(decoder: FakeDecoder(), port: 20000 + Random().nextInt(20000)),
    );
    final tracker = LiveInputsTracker(studio, inputs, output: output, networkVideo: service);
    try {
      final item = studio.addNewSource(SourceType.networkVideo,
          name: 'Phone camera', settings: {'kind': 'ipWebcam', 'host': '127.0.0.1', 'port': server.port});
      final src = studio.sourceById(item.sourceId)!;
      expect(networkVideoAudioUrl(src.settings), 'http://127.0.0.1:${server.port}/audio.wav');

      // In the Audio Mixer, and in the stream mix with its fader.
      expect(src.hasSound, isTrue);
      expect(studio.audioSources, contains(src));
      expect(enc.liveAudio.last.map((m) => m['id']), contains(src.id));

      final feed = service.feed(src.id)!;
      await _until(() => feed.frame.value != null && feed.hasAudio);
      await _until(() => enc.livePushes.length >= 5);
      final p = enc.livePushes.last;
      expect((p.$1, p.$3, p.$4), (src.id, 1, 44100));
      expect(p.$2, greaterThanOrEqualTo(1024));

      studio.setVolume(src.id, 0.4);
      studio.setSyncOffset(src.id, 120);
      final m = enc.liveAudio.last.firstWhere((m) => m['id'] == src.id);
      expect((m['gain'], m['delayMs']), (0.4, 120));
      studio.setMuted(src.id, true);
      expect(enc.liveAudio.last.firstWhere((m) => m['id'] == src.id)['gain'], 0.0);
      studio.setMuted(src.id, false);

      // "Phone's sound" off: the picture stays, the sound stops.
      studio.updateSourceSettings(src.id, {'sound': false});
      expect(src.hasSound, isFalse);
      expect(enc.liveAudio.last.map((m) => m['id']), isNot(contains(src.id)));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final pushes = enc.livePushes.length;
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(enc.livePushes.length, pushes);
      expect(service.feed(src.id)!.frame.value, isNotNull);
      expect(audioRequests, 1);

      // DroidCam sends no sound: no fader, nothing in the mix.
      final dc = studio.addNewSource(SourceType.networkVideo,
          name: 'DroidCam', settings: {'kind': 'droidcam', 'host': '127.0.0.1', 'port': server.port});
      final droid = studio.sourceById(dc.sourceId)!;
      expect(droid.hasSound, isFalse);
      expect(studio.audioSources, isNot(contains(droid)));
    } finally {
      tracker.dispose();
      videoTracker.dispose();
      service.dispose();
      inputs.dispose();
      await server.close(force: true);
    }
  });

  test('IP Webcam with its audio off: a plain message, and the picture still works', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final res = req.response;
      if (req.uri.path == '/video') {
        res.headers.contentType = ContentType('multipart', 'x-mixed-replace', parameters: {'boundary': 'b'});
        res.add([...'--b\r\nContent-Type: image/jpeg\r\nContent-Length: ${_jpeg.length}\r\n\r\n'.codeUnits, ..._jpeg, 13, 10]);
        await res.flush();
        await Future<void>.delayed(const Duration(seconds: 2));
      } else {
        res.statusCode = 404;
      }
      await res.close();
    });
    final service = NetworkVideoService(opener: transport.openHttpStream);
    final base = 'http://127.0.0.1:${server.port}';
    service.sync({'s': (NetworkVideoKind.ipWebcam, '$base/video')}, audio: {'s': '$base/audio.wav'});
    final feed = service.feed('s')!;
    await _until(() => feed.audioError != null && feed.frame.value != null);
    expect(feed.audioError, contains('turn on Audio mode'));
    expect(feed.hasAudio, isFalse);
    service.dispose();
    await server.close(force: true);
  });
}
