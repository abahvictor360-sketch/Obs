@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:obs_tablet/live/mpegts.dart' show H264Packer;
import 'package:obs_tablet/output/encoder_backend.dart';
import 'package:obs_tablet/vcast/fmp4.dart';
import 'package:obs_tablet/vcast/ts_muxer.dart';
import 'package:obs_tablet/vcast/vcast_cast.dart';
import 'package:obs_tablet/vcast/vcast_caster.dart';
import 'package:obs_tablet/vcast/vcast_protocol.dart';
import 'package:obs_tablet/vcast/vcast_receiver.dart';
import 'package:obs_tablet/vcast/vcast_sender.dart';

import 'live_inputs_test.dart' show FakeDecoder;

/// Vcast's own test tools (fake Android sender, fake DLNA TV), if cloned.
const _vcast = String.fromEnvironment('VCAST_REPO', defaultValue: '/home/user/abahvictor360-sketch/vcast');
bool get _hasTools => File('$_vcast/tests/fake_renderer.py').existsSync();

bool get _hasFfmpeg {
  try {
    return Process.runSync('ffmpeg', ['-hide_banner', '-encoders']).stdout.toString().contains('libx264');
  } catch (_) {
    return false;
  }
}

Future<void> until(bool Function() ok, {Duration timeout = const Duration(seconds: 20)}) async {
  final end = DateTime.now().add(timeout);
  while (!ok()) {
    if (DateTime.now().isAfter(end)) throw TimeoutException('condition not met');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

/// Encoder-like packets made with ffmpeg: Annex-B H.264 access units (with
/// SPS/PPS on keyframes) and raw AAC frames, 30 fps / 48 kHz.
/// [still] makes a picture that never changes (like an image on Program).
Future<(List<EncodedPacket>, Uint8List)> _encoderPackets(Directory dir, int seconds, {bool still = false}) async {
  await Process.run('ffmpeg', [
    '-v', 'error', '-y', '-f', 'lavfi', '-i', still ? 'smptehdbars=size=640x360:rate=30' : 'testsrc2=size=640x360:rate=30',
    '-t', '$seconds', //
    '-c:v', 'libx264', '-preset', 'ultrafast', '-bf', '0', '-g', '30',
    '-x264-params', 'aud=1:repeat-headers=1', '-pix_fmt', 'yuv420p', '-f', 'h264', '${dir.path}/v.h264',
  ]);
  await Process.run('ffmpeg', [
    '-v', 'error', '-y', '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=48000', '-ac', '2', '-t', '$seconds',
    '-c:a', 'aac', '-b:a', '128k', '-f', 'adts', '${dir.path}/a.aac',
  ]);
  final v = File('${dir.path}/v.h264').readAsBytesSync();
  final starts = <int>[];
  for (var i = 0; i + 4 < v.length; i++) {
    if (v[i] == 0 && v[i + 1] == 0 && v[i + 2] == 0 && v[i + 3] == 1 && v[i + 4] == 9) starts.add(i);
  }
  final aus = [for (var k = 0; k < starts.length; k++) v.sublist(starts[k], k + 1 < starts.length ? starts[k + 1] : v.length)];
  bool idr(Uint8List au) {
    for (var i = 0; i + 3 < au.length; i++) {
      if (au[i] == 0 && au[i + 1] == 0 && au[i + 2] == 1 && (au[i + 3] & 0x1F) == 5) return true;
    }
    return false;
  }

  final a = File('${dir.path}/a.aac').readAsBytesSync();
  final frames = <Uint8List>[];
  Uint8List? asc;
  for (var k = 0; k + 7 <= a.length;) {
    final len = ((a[k + 3] & 3) << 11) | (a[k + 4] << 3) | (a[k + 5] >> 5);
    final obj = (a[k + 2] >> 6) + 1, freq = (a[k + 2] >> 2) & 0xF, ch = ((a[k + 2] & 1) << 2) | (a[k + 3] >> 6);
    asc ??= Uint8List.fromList([(obj << 3) | (freq >> 1), ((freq & 1) << 7) | (ch << 3)]);
    frames.add(a.sublist(k + 7, k + len));
    k += len;
  }
  final packets = <EncodedPacket>[];
  var ai = 0;
  for (var n = 0; n < aus.length; n++) {
    final pts = n * 1000000 ~/ 30;
    packets.add(EncodedPacket(isVideo: true, isConfig: false, isKeyframe: idr(aus[n]), ptsUs: pts, data: aus[n]));
    while (ai < frames.length && ai * 1024 * 1000000 ~/ 48000 <= pts) {
      packets.add(EncodedPacket(
          isVideo: false, isConfig: false, isKeyframe: false, ptsUs: ai * 1024 * 1000000 ~/ 48000, data: frames[ai]));
      ai++;
    }
  }
  return (packets, asc!);
}


/// The encoder's video config packet: SPS + PPS (Annex B) from a keyframe.
EncodedPacket _videoConfig(List<EncodedPacket> packets) {
  final key = packets.firstWhere((p) => p.isVideo && p.isKeyframe).data;
  final b = BytesBuilder();
  for (final n in H264Packer.nalUnits(key)) {
    final t = n[0] & 0x1F;
    if (t == 7 || t == 8) b.add([0, 0, 0, 1, ...n]);
  }
  return EncodedPacket(isVideo: true, isConfig: true, isKeyframe: false, ptsUs: 0, data: b.takeBytes());
}

/// Headless Chromium (Playwright) for the web viewer tests.
bool get _hasBrowser {
  try {
    return Process.runSync('node', ['-e', "require('playwright')"]).exitCode == 0;
  } catch (_) {
    return false;
  }
}

Map<String, dynamic> _probe(String file) {
  final r = Process.runSync('ffprobe', ['-v', 'error', '-show_streams', '-count_frames', '-of', 'json', file]);
  return jsonDecode('${r.stdout}') as Map<String, dynamic>;
}

void main() {
  test('Vcast protocol: discovery reply, handshake and frames split across reads', () {
    expect(utf8.decode(vcastDiscoveryReply('OBSpad', 48690)), 'VCAST!\n{"name":"OBSpad","port":48690,"version":1}');
    final all = [
      ...kVcastMagic,
      ...vcastFrame(VcastFrameType.hello, utf8.encode('{"device":"Pixel 8","os":"Android 15"}')),
      ...vcastFrame(VcastFrameType.videoFrame, [1, 2, 3], ptsUs: 33333),
      ...vcastFrame(VcastFrameType.bye, const []),
    ];
    final r = VcastReader();
    final got = <VcastFrame>[];
    for (var i = 0; i < all.length; i += 5) {
      got.addAll(r.add(all.sublist(i, i + 5 > all.length ? all.length : i + 5)));
    }
    expect(got.map((f) => f.type), [VcastFrameType.hello, VcastFrameType.videoFrame, VcastFrameType.bye]);
    expect(vcastHelloDevice(got[0].payload), 'Pixel 8');
    expect(got[1].ptsUs, 33333);
    expect(got[1].payload, [1, 2, 3]);
    expect(() => VcastReader().add(ascii.encode('GET / HTTP/1.1\r\n')), throwsFormatException);
  });

  test('MPEG-TS: CRC-32/MPEG-2 and 188-byte packets', () {
    expect(crc32Mpeg(Uint8List.fromList(ascii.encode('123456789'))), 0x0376E6E7);
    final m = TsMuxer()..videoHeaders = Uint8List.fromList([0, 0, 0, 1, 0x67, 1, 2, 3, 0, 0, 0, 1, 0x68, 4]);
    for (final size in [1, 150, 171, 172, 183, 184, 1000]) {
      final ts = m.video(Uint8List.fromList([0, 0, 0, 1, 0x65, ...List.filled(size, 7)]), 90000, 27000, keyframe: true);
      expect(ts.length % 188, 0, reason: 'size $size');
      for (var p = 0; p < ts.length; p += 188) {
        expect(ts[p], 0x47);
      }
      expect(m.audio(Uint8List(size), 90000).length % 188, 0);
    }
  });

  test('the TV stream plays in ffmpeg: H.264 + AAC, every frame decodes', () async {
    final dir = Directory.systemTemp.createTempSync('vcast');
    final (packets, asc) = await _encoderPackets(dir, 3);
    final m = TsMuxer()..setAudioConfig(asc);
    final out = BytesBuilder();
    for (final p in packets) {
      final t = p.ptsUs * 9 ~/ 100;
      out.add(p.isVideo ? m.video(p.data, t + 63000, t, keyframe: p.isKeyframe) : m.audio(p.data, t + 63000));
    }
    File('${dir.path}/out.ts').writeAsBytesSync(out.takeBytes());
    final streams = (_probe('${dir.path}/out.ts')['streams'] as List).cast<Map>();
    final v = streams.firstWhere((s) => s['codec_type'] == 'video');
    final a = streams.firstWhere((s) => s['codec_type'] == 'audio');
    expect((v['codec_name'], v['width'], v['height']), ('h264', 640, 360));
    expect(int.parse('${v['nb_read_frames']}'), 90);
    expect((a['codec_name'], a['sample_rate'], a['channels']), ('aac', '48000', 2));
    expect(int.parse('${a['nb_read_frames']}'), greaterThan(130));
    final err = Process.runSync('ffmpeg', ['-v', 'error', '-i', '${dir.path}/out.ts', '-f', 'null', '-']).stderr;
    expect('$err'.trim(), isEmpty);
    dir.deleteSync(recursive: true);
  }, skip: _hasFfmpeg ? false : 'ffmpeg with libx264 not installed');

  test('Cast latency: frames reach the TV within milliseconds; a TV that stops reading never builds up delay', () async {
    final server = VcastStreamServer();
    final port = await server.start(port: 18090);
    try {
      // A fast TV: time from send() to the bytes arriving.
      final tv = await Socket.connect(InternetAddress.loopbackIPv4, port);
      tv.setOption(SocketOption.tcpNoDelay, true);
      tv.write('GET /stream.ts HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n');
      final sentAt = <int, DateTime>{};
      final delays = <Duration>[];
      var buf = <int>[];
      var header = true;
      tv.listen((d) {
        final now = DateTime.now();
        buf.addAll(d);
        if (header) {
          final i = String.fromCharCodes(buf).indexOf('\r\n\r\n');
          if (i < 0) return;
          buf = buf.sublist(i + 4);
          header = false;
        }
        // Each "frame" is 20 kB of its own number.
        while (buf.length >= 20000) {
          delays.add(now.difference(sentAt[buf[0]]!));
          buf = buf.sublist(20000);
        }
      });
      await until(() => server.viewers == 1);
      for (var i = 0; i < 60; i++) {
        sentAt[i] = DateTime.now();
        server.send(Uint8List(20000)..fillRange(0, 20000, i), keyframe: i == 0, video: true);
        await Future<void>.delayed(const Duration(milliseconds: 33));
      }
      await until(() => delays.length == 60);
      delays.sort();
      final median = delays[30], worst = delays.last;
      stdout.writeln('send -> TV: median ${median.inMicroseconds / 1000} ms, worst ${worst.inMicroseconds / 1000} ms');
      expect(median, lessThan(const Duration(milliseconds: 20)));
      await tv.close();
      await until(() => server.viewers == 0);

      // A stalled TV (stops reading): what waits for it stays under ~0.4 s.
      final stalled = await Socket.connect(InternetAddress.loopbackIPv4, port);
      stalled.write('GET /stream.ts HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n');
      final sub = stalled.listen((_) {});
      sub.pause();
      await until(() => server.viewers == 1);
      var maxQueued = 0;
      for (var i = 0; i < 90; i++) {
        // 1.2 MB/s, a keyframe a second, like Full HD.
        server.send(Uint8List(40000), keyframe: i % 30 == 0, video: true);
        if (server.queuedBytes > maxQueued) maxQueued = server.queuedBytes;
        await Future<void>.delayed(const Duration(milliseconds: 33));
      }
      stdout.writeln('stalled TV: at most ${maxQueued ~/ 1024} kB waiting');
      expect(maxQueued, lessThan(700 * 1000)); // under ~0.6 s at 1.2 MB/s
      stalled.destroy();
    } finally {
      await server.stop();
    }
  });

  test('fragmented MP4 for web browsers: ffmpeg reads every frame, sound included', () async {
    final dir = Directory.systemTemp.createTempSync('vcastmp4');
    final (packets, asc) = await _encoderPackets(dir, 3);
    final m = Fmp4Muxer()
      ..setVideoConfig(_videoConfig(packets).data)
      ..setAudioConfig(asc);
    expect((m.width, m.height), (640, 360));
    expect(m.codecs, matches(RegExp(r'^avc1\.[0-9a-f]{6},mp4a\.40\.2$')));
    final out = BytesBuilder()..add(m.initSegment());
    for (final p in packets) {
      out.add(p.isVideo ? m.video(p.data, p.ptsUs * 9 ~/ 100, keyframe: p.isKeyframe) : m.audio(p.data, p.ptsUs));
    }
    File('${dir.path}/out.mp4').writeAsBytesSync(out.takeBytes());
    final streams = (_probe('${dir.path}/out.mp4')['streams'] as List).cast<Map>();
    final v = streams.firstWhere((s) => s['codec_type'] == 'video');
    final a = streams.firstWhere((s) => s['codec_type'] == 'audio');
    expect((v['codec_name'], v['width'], v['height']), ('h264', 640, 360));
    expect(int.parse('${v['nb_read_frames']}'), 90);
    expect((a['codec_name'], a['sample_rate'], a['channels']), ('aac', '48000', 2));
    final err = Process.runSync('ffmpeg', ['-v', 'error', '-i', '${dir.path}/out.mp4', '-f', 'null', '-']).stderr;
    expect('$err'.trim(), isEmpty);
    dir.deleteSync(recursive: true);
  }, skip: _hasFfmpeg ? false : 'ffmpeg with libx264 not installed');

  test('web browser viewer: Chromium plays the Program live (H.264 + sound), and motion JPEG as a fallback', () async {
    final dir = Directory.systemTemp.createTempSync('vcastweb');
    final (packets, asc) = await _encoderPackets(dir, 10);
    await Process.run('ffmpeg', [
      '-v', 'error', '-y', '-f', 'lavfi', '-i', 'testsrc2=size=640x360:rate=1', '-frames:v', '1', '${dir.path}/p.jpg' //
    ]);
    final jpeg = File('${dir.path}/p.jpg').readAsBytesSync();
    final caster = VcastCaster();
    var keyframes = 0;
    caster.onWantKeyframe = () => keyframes++;
    final script = File('${dir.path}/view.js')..writeAsStringSync(r"""
const {chromium} = require('playwright');
(async () => {
  const [url, mode] = process.argv.slice(2);
  const b = await chromium.launch({args: ['--autoplay-policy=no-user-gesture-required']});
  const p = await b.newPage({viewport: {width: 960, height: 540}});
  const errors = [];
  p.on('pageerror', e => errors.push(String(e)));
  await p.goto(url);
  const snap = () => p.evaluate(() => {
    const v = document.getElementById('v'), m = document.getElementById('m'), b = v.buffered;
    return {t: v.currentTime, w: v.videoWidth, h: v.videoHeight, paused: v.paused, ready: v.readyState,
      lag: b.length ? b.end(b.length - 1) - v.currentTime : -1, img: m.naturalWidth,
      audio: v.mozHasAudio || v.webkitAudioDecodedByteCount > 0 || (v.audioTracks && v.audioTracks.length > 0) || false,
      msg: document.getElementById('msg').style.display};
  });
  await p.waitForTimeout(4000);
  const a = await snap();
  await p.waitForTimeout(2000);
  const z = await snap();
  await p.screenshot({path: process.argv[4]});
  console.log(JSON.stringify({a, z, errors}));
  await b.close();
})();
""");
    try {
      await caster.setLink(true);
      caster.push(_videoConfig(packets));
      caster.push(EncodedPacket(isVideo: false, isConfig: true, isKeyframe: false, ptsUs: 0, data: asc));
      final base = 'http://127.0.0.1:${caster.server.port}/';

      // Feed like the encoder (real time, looping) while Chromium watches.
      var feeding = true;
      Future<void> feed() async {
        var loop = 0;
        while (feeding) {
          final start = DateTime.now();
          for (final p in packets) {
            if (!feeding) break;
            final due = start.add(Duration(microseconds: p.ptsUs));
            final wait = due.difference(DateTime.now());
            if (wait > Duration.zero) await Future<void>.delayed(wait);
            caster.push(EncodedPacket(
                isVideo: p.isVideo, isConfig: false, isKeyframe: p.isKeyframe,
                ptsUs: p.ptsUs + loop * 10000000, data: p.data));
            if (p.isVideo && caster.server.viewersOf(VcastViewerKind.mjpeg) > 0) caster.pushJpeg(jpeg);
          }
          loop++;
        }
      }

      final feeder = feed();
      final r = await Process.run('node', [script.path, base, 'mse', '${dir.path}/mse.png']);
      stdout.writeln('mse: ${r.stdout}${r.stderr}');
      final mse = jsonDecode('${r.stdout}'.trim().split('\n').last) as Map<String, dynamic>;
      final a = mse['a'] as Map, z = mse['z'] as Map;
      expect(mse['errors'], isEmpty);
      expect((z['w'], z['h']), (640, 360));
      expect(z['paused'], isFalse);
      expect((z['t'] as num) - (a['t'] as num), greaterThan(1.5)); // playing, ~2 s later
      expect(z['lag'] as num, lessThan(1.0)); // close to live
      expect(z['msg'], 'none');
      expect(keyframes, greaterThan(0));

      final j = await Process.run('node', [script.path, '$base?mjpeg', 'mjpeg', '${dir.path}/mjpeg.png']);
      stdout.writeln('mjpeg: ${j.stdout}${j.stderr}');
      final mj = jsonDecode('${j.stdout}'.trim().split('\n').last) as Map<String, dynamic>;
      expect((mj['z'] as Map)['img'], 640);
      feeding = false;
      await feeder;
      if (Platform.environment['VCAST_KEEP'] != null) stdout.writeln('screens in ${dir.path}');
    } finally {
      await caster.stopAll();
      if (Platform.environment['VCAST_KEEP'] == null) dir.deleteSync(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)), skip: _hasFfmpeg && _hasBrowser ? false : 'ffmpeg or Playwright not available');

  /// Feeds [packets] to [caster] in real time, looping, until [stop] is set.
  Future<void> feedLoop(VcastCaster caster, List<EncodedPacket> packets, int loopUs, bool Function() stop) async {
    var loop = 0;
    while (!stop()) {
      final start = DateTime.now();
      for (final p in packets) {
        if (stop()) break;
        final wait = start.add(Duration(microseconds: p.ptsUs)).difference(DateTime.now());
        if (wait > Duration.zero) await Future<void>.delayed(wait);
        caster.push(EncodedPacket(
            isVideo: p.isVideo, isConfig: false, isKeyframe: p.isKeyframe, ptsUs: p.ptsUs + loop * loopUs, data: p.data));
      }
      loop++;
    }
  }

  test('hours-long cast to a TV: across the MPEG-TS 26.5-hour clock wrap, the TV decodes without a break', () async {
    final dir = Directory.systemTemp.createTempSync('vcastlong');
    final (packets, asc) = await _encoderPackets(dir, 10);
    final caster = VcastCaster();
    // 4 seconds before the 33-bit 90 kHz clock wraps (after 26 h 30 min).
    const wrapUs = (1 << 33) * 100 ~/ 9;
    caster.debugStartUs = wrapUs - 4000000;
    var stop = false;
    try {
      await caster.setLink(true);
      caster.push(_videoConfig(packets));
      caster.push(EncodedPacket(isVideo: false, isConfig: true, isKeyframe: false, ptsUs: 0, data: asc));
      final feeder = feedLoop(caster, packets, 10000000, () => stop);
      // The TV: record exactly the bytes a TV receives, for 9 seconds.
      final sock = await Socket.connect(InternetAddress.loopbackIPv4, caster.server.port);
      sock.write('GET /stream.ts HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n');
      final got = BytesBuilder(copy: false);
      final sub = sock.listen(got.add);
      await Future<void>.delayed(const Duration(seconds: 9));
      await sub.cancel();
      sock.destroy();
      stop = true;
      await feeder;
      final bytes = got.takeBytes();
      final body = bytes.sublist(String.fromCharCodes(bytes.take(400)).indexOf('\r\n\r\n') + 4);
      File('${dir.path}/tv.ts').writeAsBytesSync(body);
      // It really crossed the wrap: the raw video timestamps go from near the
      // top of the 33-bit clock to near zero.
      final pts = <int>[];
      for (var k = 0; k + 188 <= body.length; k += 188) {
        final pid = ((body[k + 1] & 0x1F) << 8) | body[k + 2];
        if (pid != 0x100 || (body[k + 1] & 0x40) == 0) continue;
        var o = 4;
        if ((body[k + 3] & 0x20) != 0) o += 1 + body[k + 4];
        if (body[k + o] != 0 || body[k + o + 1] != 0 || body[k + o + 2] != 1) continue;
        final b = body.sublist(k + o + 9, k + o + 14);
        pts.add(((b[0] >> 1) & 7) << 30 | b[1] << 22 | (b[2] >> 1) << 15 | b[3] << 7 | b[4] >> 1);
      }
      expect(pts.length, greaterThan(200));
      expect(pts.where((t) => t > (1 << 33) - 90000 * 10), isNotEmpty);
      expect(pts.where((t) => t < 90000 * 10), isNotEmpty);
      // Decodes cleanly, frame after frame (ffmpeg unwraps the clock like a TV).
      final dec = Process.runSync('ffmpeg', ['-v', 'error', '-i', '${dir.path}/tv.ts', '-f', 'null', '-']);
      expect('${dec.stderr}'.trim(), isEmpty);
      final streams = (_probe('${dir.path}/tv.ts')['streams'] as List).cast<Map>();
      expect(streams.map((s) => s['codec_name']).toSet(), {'h264', 'aac'});
      expect(int.parse('${streams.firstWhere((s) => s['codec_type'] == 'video')['nb_read_frames']}'), greaterThan(200));
    } finally {
      stop = true;
      await caster.stopAll();
      dir.deleteSync(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)), skip: _hasFfmpeg ? false : 'ffmpeg with libx264 not installed');

  test('hours-long web browser viewing: a still picture with sound, 3 h in, stays live and keeps a small buffer', () async {
    final dir = Directory.systemTemp.createTempSync('vcastweblong');
    final (packets, asc) = await _encoderPackets(dir, 10, still: true);
    final caster = VcastCaster()..debugStartUs = 3 * 3600 * 1000000;
    var stop = false;
    final script = File('${dir.path}/long.js')..writeAsStringSync(r"""
const {chromium} = require('playwright');
(async () => {
  const b = await chromium.launch({args: ['--autoplay-policy=no-user-gesture-required']});
  const p = await b.newPage({viewport: {width: 640, height: 360}});
  const errors = [];
  p.on('pageerror', e => errors.push(String(e)));
  await p.goto(process.argv[2]);
  const out = [];
  for (let i = 0; i < 8; i++) {
    await p.waitForTimeout(5000);
    out.push(await p.evaluate(() => {
      const v = document.getElementById('v'), b = v.buffered;
      return {wall: Date.now() / 1000, t: v.currentTime, paused: v.paused, ready: v.readyState, w: v.videoWidth,
        lag: b.length ? b.end(b.length - 1) - v.currentTime : -1,
        window: b.length ? b.end(b.length - 1) - b.start(0) : -1, ranges: b.length,
        audio: v.webkitAudioDecodedByteCount || 0, fit: v.style.objectFit};
    }));
  }
  // A phone held upright: the 16:9 picture fits inside, nothing stretched.
  await p.setViewportSize({width: 360, height: 640});
  await p.waitForTimeout(400);
  const portraitFit = await p.evaluate(() => document.getElementById('v').style.objectFit);
  console.log(JSON.stringify({out, errors, portraitFit}));
  await b.close();
})();
""");
    try {
      await caster.setLink(true);
      caster.push(_videoConfig(packets));
      caster.push(EncodedPacket(isVideo: false, isConfig: true, isKeyframe: false, ptsUs: 0, data: asc));
      final feeder = feedLoop(caster, packets, 10000000, () => stop);
      final r = await Process.run('node', [script.path, 'http://127.0.0.1:${caster.server.port}/']);
      stop = true;
      await feeder;
      stdout.writeln('${r.stdout}${r.stderr}');
      final res = jsonDecode('${r.stdout}'.trim().split('\n').last) as Map<String, dynamic>;
      expect(res['errors'], isEmpty);
      final out = (res['out'] as List).cast<Map>();
      final first = out[1], last = out.last;
      for (final o in out.skip(1)) {
        expect(o['paused'], isFalse);
        expect(o['ready'] as int, greaterThanOrEqualTo(2));
        expect(o['lag'] as num, lessThan(0.5)); // stays within half a second of live
        expect(o['fit'], 'fill'); // 16:9 on a 16:9 screen: fills it
        expect(o['window'] as num, lessThan(15)); // old video is let go of
      }
      expect(last['t'] as num, greaterThan(3 * 3600)); // the 3-hour clock
      expect(res['portraitFit'], 'contain');
      // Plays at real speed: no stalls over the ~30 s measured.
      final played = (last['t'] as num) - (first['t'] as num), wall = (last['wall'] as num) - (first['wall'] as num);
      expect(played, closeTo(wall, wall * 0.1));
      expect(last['audio'] as int, greaterThan(first['audio'] as int)); // sound keeps playing
    } finally {
      stop = true;
      await caster.stopAll();
      dir.deleteSync(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)), skip: _hasFfmpeg && _hasBrowser ? false : 'ffmpeg or Playwright not available');

  test('long casts: a smart TV whose connection drops is told to play again', () async {
    final dir = Directory.systemTemp.createTempSync('vcastdrop');
    final tv = await Process.start('python3', ['$_vcast/tests/fake_renderer.py', '${dir.path}/tv.ts', '${dir.path}/tv.log'],
        environment: {'http_proxy': '', 'HTTP_PROXY': '', 'no_proxy': '*', 'NO_PROXY': '*'});
    final (packets, asc) = await _encoderPackets(dir, 10);
    final caster = VcastCaster();
    var stop = false;
    try {
      await until(() => File('${dir.path}/tv.log').existsSync());
      await caster.search();
      final d = caster.devices.firstWhere((d) => d.name == 'Vcast Fake TV');
      caster.push(_videoConfig(packets));
      caster.push(EncodedPacket(isVideo: false, isConfig: true, isKeyframe: false, ptsUs: 0, data: asc));
      await caster.castTo(d);
      final feeder = feedLoop(caster, packets, 10000000, () => stop);
      await until(() => caster.viewers == 1);
      // The TV's player drops (like a Wi-Fi blip): nothing asks for the stream any more.
      await Future<void>.delayed(const Duration(seconds: 2));
      // (Only the player: the fake TV itself has the same path on its command line.)
      Process.runSync('pkill', ['-f', 'ffmpeg.*${dir.path}/tv.ts']);
      await until(() => caster.viewers == 0);
      // OBSpad notices and tells the TV to play again; the TV pulls the stream again.
      await until(() => caster.restarts == 1 && caster.viewers == 1, timeout: const Duration(seconds: 20));
      expect(caster.playing.containsKey(d.udn), isTrue);
      expect(caster.error, isNull);
      final log = File('${dir.path}/tv.log').readAsStringSync();
      expect('PLAY'.allMatches(log).length, 2);
      stop = true;
      await feeder;
    } finally {
      stop = true;
      await caster.stopAll();
      tv.kill();
      Process.runSync('pkill', ['-f', 'ffmpeg.*${dir.path}/tv.ts']);
      dir.deleteSync(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)), skip: _hasTools && _hasFfmpeg ? false : 'Vcast test tools or ffmpeg not available');

  test('Cast Program to a TV: finds Vcast\'s fake DLNA TV, it plays the stream, Stop stops it', () async {
    final dir = Directory.systemTemp.createTempSync('vcasttv');
    // The fake TV pulls the stream with ffmpeg directly, like a TV (no proxy).
    final tv = await Process.start('python3', ['$_vcast/tests/fake_renderer.py', '${dir.path}/tv.ts', '${dir.path}/tv.log'],
        environment: {'http_proxy': '', 'HTTP_PROXY': '', 'no_proxy': '*', 'NO_PROXY': '*'});
    final caster = VcastCaster();
    var keyframes = 0;
    caster.onWantKeyframe = () => keyframes++;
    try {
      await until(() => File('${dir.path}/tv.log').existsSync());
      await caster.search();
      final d = caster.devices.firstWhere((d) => d.name == 'Vcast Fake TV');
      expect((d.manufacturer, d.model), ('Test & Co', 'FakeTV 9000'));

      final (packets, asc) = await _encoderPackets(dir, 8);
      caster.push(EncodedPacket(isVideo: false, isConfig: true, isKeyframe: false, ptsUs: 0, data: asc));
      await caster.castTo(d);
      expect(caster.error, isNull);
      expect(caster.active, isTrue);
      await until(() => caster.viewers == 1);
      expect(keyframes, 1);
      // Real time, like the encoder.
      final start = DateTime.now();
      for (final p in packets) {
        final due = start.add(Duration(microseconds: p.ptsUs));
        final wait = due.difference(DateTime.now());
        if (wait > Duration.zero) await Future<void>.delayed(wait);
        caster.push(p);
      }
      await caster.stopCasting(d);
      expect(caster.active, isFalse);
      final log = File('${dir.path}/tv.log').readAsStringSync();
      expect(log, contains('PLAY'));
      expect(log, contains('STOP'));
      await until(() => _probe('${dir.path}/tv.ts')['streams'] != null, timeout: const Duration(seconds: 5));
      final streams = (_probe('${dir.path}/tv.ts')['streams'] as List).cast<Map>();
      expect(streams.map((s) => s['codec_name']).toSet(), {'h264', 'aac'});
      expect(int.parse('${streams.firstWhere((s) => s['codec_type'] == 'video')['nb_read_frames']}'), greaterThan(60));
    } finally {
      await caster.stopAll();
      tv.kill();
      dir.deleteSync(recursive: true);
    }
  }, skip: _hasTools && _hasFfmpeg ? false : 'Vcast test tools or ffmpeg not available');

  test('Vcast Screen Receiver: Vcast\'s fake Android sender finds OBSpad and casts its screen and sound', () async {
    final dir = Directory.systemTemp.createTempSync('vcastrx');
    final decoder = FakeDecoder();
    final rx = VcastReceiverService(decoder: decoder);
    rx.sync({'s1': 'OBSpad'});
    try {
      await until(() => rx.feed('s1')!.port != 0);
      expect(rx.feed('s1')!.textureId, 42);
      await Future<void>.delayed(const Duration(milliseconds: 200)); // discovery socket bound
      final r = await Process.run('python3', ['$_vcast/tests/fake_android_sender.py', dir.path, '2'])
          .timeout(const Duration(seconds: 60));
      expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
      expect('${r.stdout}', contains('HANDSHAKE VCAST/1 OK OBSpad'));
      expect(decoder.calls.where((c) => c.startsWith('videoConfig s1')), isNotEmpty);
      expect(decoder.calls.where((c) => c.startsWith('video s1')).length, greaterThanOrEqualTo(55));
      expect(decoder.calls.where((c) => c.startsWith('video s1') && c.endsWith(' key')), isNotEmpty);
      expect(decoder.calls, contains('audioConfig s1 17,144'));
      expect(decoder.calls.where((c) => c.startsWith('audio s1')).length, greaterThan(80));
      // BYE: back to waiting.
      await until(() => rx.feed('s1')!.state == VcastReceiverState.waiting);
    } finally {
      rx.sync({});
      rx.dispose();
      dir.deleteSync(recursive: true);
    }
  }, skip: _hasTools && _hasFfmpeg ? false : 'Vcast test tools or ffmpeg not available');

  test('Send Program to OBS: Vcast\'s reference receiver finds OBSpad\'s picture and sound valid', () async {
    final dir = Directory.systemTemp.createTempSync('vcastsend');
    final (packets, asc) = await _encoderPackets(dir, 10);
    // The OBS side, as in the Vcast repo (android/tools/mock_receiver.py), on free ports.
    final port = 21000 + Random().nextInt(20000), disc = port + 1;
    final obs = await Process.start('python3', [
      '$_vcast/android/tools/mock_receiver.py', '--name', 'Church PC', '--port', '$port',
      '--discovery-port', '$disc', '--out', dir.path, '--once',
    ]);
    final log = StringBuffer();
    obs.stdout.transform(utf8.decoder).listen(log.write);
    obs.stderr.transform(utf8.decoder).listen(log.write);
    final sender = VcastSender(discoveryPort: disc, deviceName: 'OBSpad test');
    var keyframes = 0, started = 0;
    sender
      ..onWantKeyframe = (() => keyframes++)
      ..onStart = (() async => started++);
    var stop = false;
    try {
      await until(() => log.toString().contains('stream: listening'));
      // Found by discovery, by name.
      await sender.search();
      final r = sender.receivers.firstWhere((r) => r.name == 'Church PC');
      expect(r.port, port);
      sender.push(_videoConfig(packets));
      sender.push(EncodedPacket(isVideo: false, isConfig: true, isKeyframe: false, ptsUs: 0, data: asc));
      await sender.sendTo(r);
      expect(started, 1);
      await until(() => sender.connected == 1);
      expect(sender.links[r.key]!.remoteName, 'Church PC');
      expect(keyframes, greaterThan(0));
      // 4 seconds of Program, then stop (BYE).
      final feeder = feedLoop(_SenderSink(sender), packets, 10000000, () => stop);
      await Future<void>.delayed(const Duration(seconds: 4));
      stop = true;
      await feeder;
      await sender.stopAll();
      expect(await obs.exitCode.timeout(const Duration(seconds: 10)), 0, reason: '$log');
      final out = log.toString();
      expect(out, contains('handshake OK'));
      expect(out, contains('HELLO {'));
      expect(out, contains('OBSpad test'));
      expect(out, contains('VIDEO_CONFIG codec=H.264'));
      expect(out, contains('640x360'));
      expect(out, contains('AUDIO_CONFIG codec=1 rate=48000 channels=2'));
      expect(out, contains('] BYE'));
      expect(out, isNot(contains('without BYE')));
      expect(out, contains('0 warnings, 0 errors'));
      // What OBS receives decodes cleanly: picture and sound.
      final h264 = Directory(dir.path).listSync().whereType<File>().firstWhere((f) => f.path.endsWith('.h264'));
      final aac = Directory(dir.path).listSync().whereType<File>().firstWhere((f) => f.path.endsWith('.aac') && !f.path.endsWith('a.aac'));
      final v = (_probe(h264.path)['streams'] as List).cast<Map>().single;
      expect((v['codec_name'], v['width'], v['height']), ('h264', 640, 360));
      expect(int.parse('${v['nb_read_frames']}'), greaterThan(100));
      expect('${Process.runSync('ffmpeg', ['-v', 'error', '-i', h264.path, '-f', 'null', '-']).stderr}'.trim(), isEmpty);
      final a = (_probe(aac.path)['streams'] as List).cast<Map>().single;
      expect((a['codec_name'], a['sample_rate'], a['channels']), ('aac', '48000', 2));
      expect(int.parse('${a['nb_read_frames']}'), greaterThan(150));
    } finally {
      stop = true;
      await sender.stopAll();
      obs.kill();
      dir.deleteSync(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)), skip: File('$_vcast/android/tools/mock_receiver.py').existsSync() && _hasFfmpeg ? false : 'Vcast mock receiver or ffmpeg not available');

  test('Send Program to OBS: another OBSpad\'s Vcast Screen Receiver shows it, and it reconnects', () async {
    final dir = Directory.systemTemp.createTempSync('vcastsend2');
    final (packets, asc) = await _encoderPackets(dir, 10);
    final decoder = FakeDecoder();
    final rx = VcastReceiverService(decoder: decoder, basePort: 23000 + Random().nextInt(20000));
    rx.sync({'s1': 'Hall OBSpad'});
    final sender = VcastSender(deviceName: 'Front tablet');
    var stop = false;
    try {
      await until(() => rx.feed('s1')!.port != 0);
      final r = VcastSender.parseAddress('127.0.0.1:${rx.feed('s1')!.port}')!;
      sender.push(_videoConfig(packets));
      sender.push(EncodedPacket(isVideo: false, isConfig: true, isKeyframe: false, ptsUs: 0, data: asc));
      await sender.sendTo(r);
      final feeder = feedLoop(_SenderSink(sender), packets, 10000000, () => stop);
      await until(() => rx.feed('s1')!.state == VcastReceiverState.live && rx.feed('s1')!.device == 'Front tablet');
      await until(() => decoder.calls.where((c) => c.startsWith('video s1')).length > 30);
      expect(decoder.calls.firstWhere((c) => c.startsWith('video s1')), endsWith(' key'));
      expect(decoder.calls, contains('audioConfig s1 ${asc.join(',')}'));
      await until(() => decoder.calls.where((c) => c.startsWith('audio s1')).length > 30);

      // The receiver goes away (OBS closed) and comes back: OBSpad reconnects.
      final port = rx.feed('s1')!.port;
      rx.sync({});
      await until(() => sender.links[r.key]!.state != VcastSendState.sending);
      decoder.calls.clear();
      final rx2 = VcastReceiverService(decoder: decoder, basePort: port);
      rx2.sync({'s1': 'Hall OBSpad'});
      await until(() => decoder.calls.where((c) => c.startsWith('video s1')).length > 10,
          timeout: const Duration(seconds: 15));
      expect(sender.links[r.key]!.state, VcastSendState.sending);
      stop = true;
      await feeder;
      await sender.stopAll();
      await until(() => rx2.feed('s1')!.state == VcastReceiverState.waiting); // BYE
      rx2.sync({});
      rx2.dispose();
    } finally {
      stop = true;
      await sender.stopAll();
      rx.dispose();
      dir.deleteSync(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)), skip: _hasFfmpeg ? false : 'ffmpeg with libx264 not installed');
}

/// Lets [feedLoop] feed a [VcastSender].
class _SenderSink extends VcastCaster {
  _SenderSink(this.sender);
  final VcastSender sender;
  @override
  void push(EncodedPacket p) => sender.push(p);
}
