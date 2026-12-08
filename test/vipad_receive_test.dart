// Microphones from other devices into OBSpad:
// - Vipad Link: Vipad's own Send tab (its microphone) joins OBSpad's receiver
//   page by code; OBSpad accepts it and gets the sound back as PCM.
// - VBAN: Vipad desktop's VBAN sender (electron/vban.cjs) to OBSpad's receiver.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:obs_tablet/vipad/vban.dart';
import 'package:obs_tablet/vipad/vipad_link_page.dart';

const _vipad = String.fromEnvironment('VIPAD_REPO', defaultValue: '/home/user/abahvictor360-sketch/vipad');
bool _node(String check) {
  try {
    return Process.runSync('node', ['-e', check]).exitCode == 0;
  } catch (_) {
    return false;
  }
}

bool get _web => File('$_vipad/dist/app.html').existsSync() && _node("require('playwright')");
bool get _vban => File('$_vipad/electron/vban.cjs').existsSync() && _node('1');

void main() {
  test('VBAN packets: 16-bit, 24-bit and float decode; other packets are ignored', () {
    final p16 = vbanPacket(
        streamName: 'Mic', sampleRate: 48000, channels: 1, frame: 3, samples: Int16List.fromList([16384, -32768]));
    final a = parseVbanPacket(p16)!;
    expect((a.streamName, a.sampleRate, a.channels, a.frame), ('Mic', 48000, 1, 3));
    expect(a.samples, [0.5, -1.0]);
    // 24-bit: 0x400000 = 0.5, 0xC00000 = -0.5
    final p24 = Uint8List.fromList([...p16.sublist(0, 28), 0, 0, 0x40, 0, 0, 0xC0])..[7] = 0x02;
    expect(parseVbanPacket(p24)!.samples, [0.5, -0.5]);
    final f = ByteData(8)
      ..setFloat32(0, 0.25, Endian.little)
      ..setFloat32(4, -0.75, Endian.little);
    final p32 = Uint8List.fromList([...p16.sublist(0, 28), ...f.buffer.asUint8List()])..[7] = 0x04;
    expect(parseVbanPacket(p32)!.samples, [0.25, -0.75]);
    expect(parseVbanPacket(Uint8List.fromList([...p16]..[4] = 0x40)), isNull); // serial / text
    expect(parseVbanPacket(Uint8List(10)), isNull);
  });

  test('VBAN: the Vipad desktop app\'s sender reaches OBSpad\'s receiver, sample for sample', () async {
    final rx = VbanReceiver(port: 31000 + DateTime.now().millisecond);
    final got = <(VbanAudio, String)>[];
    rx.onAudio = (a, from) => got.add((a, from));
    await rx.start();
    final dir = Directory.systemTemp.createTempSync('vbanrx');
    final js = File('${dir.path}/tx.js')..writeAsStringSync('''
const { createSender } = require(${jsonEncode('$_vipad/electron/vban.cjs')});
const tx = createSender({ host: '127.0.0.1', port: ${rx.port}, streamName: 'Pastor mic' });
const s = new Int16Array(1024 * 2);
for (let i = 0; i < 1024; i++) { s[i * 2] = i * 16; s[i * 2 + 1] = -i * 16; }
let n = 0;
const t = setInterval(() => { tx.send(48000, 2, s); if (++n === 10) { clearInterval(t); setTimeout(() => { tx.close(); }, 100); } }, 21);
''');
    final r = await Process.run('node', [js.path]);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    rx.stop();
    dir.deleteSync(recursive: true);
    expect(got, isNotEmpty);
    final a = got.first.$1;
    expect((a.streamName, a.sampleRate, a.channels, got.first.$2), ('Pastor mic', 48000, 2, '127.0.0.1'));
    final frames = got.fold<int>(0, (n, g) => n + g.$1.samples.length ~/ 2);
    expect(frames, 10 * 1024);
    expect(a.samples.sublist(0, 4), [0, 0, 16 / 32768, -16 / 32768]);
  }, skip: _vban ? false : 'the Vipad repo (electron/vban.cjs) or node not available');

  test('Vipad Link: Vipad\'s Send tab (its microphone) joins OBSpad, is accepted, and its sound arrives', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final res = req.response;
      final path = req.uri.path == '/' ? '/index.html' : req.uri.path;
      if (path == '/obspad-rx.html') {
        res.headers.contentType = ContentType.html;
        res.write(vipadLinkReceiverPage());
        await res.close();
        return;
      }
      final f = File('$_vipad/dist$path');
      if (!f.existsSync()) {
        res.statusCode = 404;
        await res.close();
        return;
      }
      res.headers.contentType = switch (path.split('.').last) {
        'html' => ContentType.html,
        'js' => ContentType('application', 'javascript', charset: 'utf-8'),
        'css' => ContentType('text', 'css', charset: 'utf-8'),
        'svg' => ContentType('image', 'svg+xml'),
        'json' || 'webmanifest' => ContentType.json,
        _ => ContentType.binary,
      };
      await res.addStream(f.openRead());
      await res.close();
    });
    final dir = Directory.systemTemp.createTempSync('vipadrx');
    final script = File('${dir.path}/rx.js')..writeAsStringSync(r"""
const { chromium } = require('playwright');
(async () => {
  const base = process.argv[2];
  // Chromium's fake microphone: a beep, like a real mic on the other device.
  const b = await chromium.launch({ args: ['--autoplay-policy=no-user-gesture-required', '--use-fake-device-for-media-stream', '--use-fake-ui-for-media-stream'] });
  const ctx = await b.newContext({ permissions: ['microphone'] });
  const out = { errors: [] };
  const obs = await ctx.newPage();
  obs.on('pageerror', (e) => out.errors.push('obspad: ' + e));
  await obs.goto(base + '/obspad-rx.html');
  await obs.evaluate(() => window.vipadHost({ code: 'KTM482', name: 'OBSpad', signal: 'local' }));
  await obs.waitForFunction(() => window.__status.some((s) => s.status === 'listening'));

  // On the other device: Vipad › Vipad Link › Send, with OBSpad's code.
  const v = await ctx.newPage();
  v.on('pageerror', (e) => out.errors.push('vipad: ' + e));
  await v.goto(base + '/app.html?e2e&signal=local&link=KTM482');
  await v.waitForFunction(() => window.__vipad);
  await v.getByTestId('link-name').fill('Pastor phone');
  await v.getByTestId('link-join').click();
  await obs.waitForFunction(() => window.__status.some((s) => s.type === 'guests' && s.guests.some((g) => g.status === 'pending')), null, { timeout: 15000 });
  const pending = await obs.evaluate(() => window.__status.filter((s) => s.type === 'guests').pop().guests[0]);
  out.pending = pending;
  await obs.evaluate((id) => window.vipadAccept(id), pending.id);
  await obs.waitForFunction(() => window.__status.some((s) => s.type === 'guests' && s.guests.some((g) => g.status === 'connected')), null, { timeout: 20000 });
  out.connected = true;
  for (let i = 0; i < 40 && (await obs.evaluate(() => window.__rx.peak)) < 0.02; i++) await obs.waitForTimeout(250);
  out.rx = await obs.evaluate(() => window.__rx);
  out.vipadStatus = await v.getByTestId('link-send-status').innerText().catch(() => '');
  // Vipad stops sending: OBSpad drops it.
  await v.getByTestId('link-disconnect').click();
  await obs.waitForFunction(() => { const g = window.__status.filter((s) => s.type === 'guests').pop(); return g && g.guests.length === 0; }, null, { timeout: 10000 }).then(() => out.dropped = true).catch(() => {});
  console.log(JSON.stringify(out));
  await b.close();
})().catch((e) => { console.log(JSON.stringify({ fatal: String(e) })); process.exit(1); });
""");
    try {
      final r = await Process.run('node', [script.path, 'http://127.0.0.1:${server.port}'])
          .timeout(const Duration(minutes: 2));
      stdout.writeln('${r.stdout}${r.stderr}');
      final res = jsonDecode('${r.stdout}'.trim().split('\n').last) as Map<String, dynamic>;
      expect(res['fatal'], isNull);
      expect(res['errors'], isEmpty);
      expect((res['pending'] as Map)['name'], 'Pastor phone');
      expect(res['connected'], isTrue);
      expect(((res['rx'] as Map)['blocks'] as num), greaterThan(20)); // 20 ms blocks flowing to OBSpad
      expect(((res['rx'] as Map)['peak'] as num), greaterThan(0.02)); // with the microphone's sound
      expect(res['vipadStatus'], contains('Live'));
      expect(res['dropped'], isTrue);
    } finally {
      await server.close(force: true);
      dir.deleteSync(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 3)), skip: _web ? false : 'Vipad web build (dist/) or Playwright not available');
}
