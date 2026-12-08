// Vipad Link: OBSpad's hidden sender page against Vipad's real receiver
// (Vipad's web app, built from its repo), in headless Chromium. Signalling
// uses BroadcastChannel (?signal=local), like Vipad's own e2e tests; the
// audio is a real WebRTC/Opus connection carrying the pushed Program mix.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:obs_tablet/vipad/vipad_link.dart';
import 'package:obs_tablet/vipad/vipad_link_page.dart';

const _vipad = String.fromEnvironment('VIPAD_REPO', defaultValue: '/home/user/abahvictor360-sketch/vipad');
bool get _ready {
  try {
    return File('$_vipad/dist/app.html').existsSync() &&
        Process.runSync('node', ['-e', "require('playwright')"]).exitCode == 0;
  } catch (_) {
    return false;
  }
}

void main() {
  test('Dart side: the Program mix becomes base64 16-bit PCM for the page', () {
    final b64 = VipadLinkSender.encodePcm(Float32List.fromList([0, 0.5, -0.5, 1.2, -1]));
    final bytes = base64Decode(b64);
    final s = ByteData.sublistView(bytes);
    expect([for (var i = 0; i < 5; i++) s.getInt16(i * 2, Endian.little)], [0, 16384, -16384, 32767, -32768]);
  });

  test('Vipad\'s receiver accepts OBSpad, hears the Program mix, measures the delay and records it', () async {
    // Serve Vipad and OBSpad's page from one origin (BroadcastChannel is per origin).
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final res = req.response;
      var path = req.uri.path == '/' ? '/index.html' : req.uri.path;
      if (path == '/obspad-link.html' || path == '/obspad-link-online.html') {
        res.headers.contentType = ContentType.html;
        res.write(vipadLinkSenderPage(
            realtimeJs: path.contains('online') ? File('assets/vipad/realtime-js.min.js').readAsStringSync() : ''));
        await res.close();
        return;
      }
      final f = File('$_vipad/dist$path');
      if (!f.existsSync()) {
        res.statusCode = 404;
        await res.close();
        return;
      }
      final ext = path.split('.').last;
      res.headers.contentType = switch (ext) {
        'html' => ContentType.html,
        'js' => ContentType('application', 'javascript', charset: 'utf-8'),
        'css' => ContentType('text', 'css', charset: 'utf-8'),
        'svg' => ContentType('image', 'svg+xml'),
        'json' || 'webmanifest' => ContentType.json,
        'wasm' => ContentType('application', 'wasm'),
        _ => ContentType.binary,
      };
      await res.addStream(f.openRead());
      await res.close();
    });
    final dir = Directory.systemTemp.createTempSync('vipadlink');
    final script = File('${dir.path}/link.js')..writeAsStringSync(r"""
const { chromium } = require('playwright');
(async () => {
  const base = process.argv[2];
  const b = await chromium.launch({ args: ['--autoplay-policy=no-user-gesture-required', '--use-fake-ui-for-media-stream'] });
  const ctx = await b.newContext();
  const out = { errors: [] };
  const host = await ctx.newPage();
  host.on('pageerror', (e) => out.errors.push('host: ' + e));
  await host.goto(base + '/app.html?e2e&signal=local');
  await host.waitForFunction(() => window.__vipad);
  await host.getByTestId('tab-tools').click();
  await host.getByTestId('rb-link').click();
  await host.getByTestId('link-start-receive').click();
  const code = await host.getByTestId('link-code').getAttribute('data-code');

  // OBSpad's hidden page: join with the code, then push the Program mix (a tone) like OBSpad does.
  const obs = await ctx.newPage();
  obs.on('pageerror', (e) => out.errors.push('obspad: ' + e));
  await obs.goto(base + '/obspad-link.html');
  await obs.evaluate((code) => window.vipadStart({ code, name: 'OBSpad (Front tablet)', quality: 'music', lowLatency: true, signal: 'local' }), code);
  await obs.evaluate(() => {
    let t = 0;
    setInterval(() => {
      const frames = 1024, pcm = new Int16Array(frames * 2);
      for (let i = 0; i < frames; i++) { const v = Math.round(Math.sin(2 * Math.PI * 440 * (t + i) / 48000) * 12000); pcm[i * 2] = v; pcm[i * 2 + 1] = v; }
      t += frames;
      let s = ''; const u8 = new Uint8Array(pcm.buffer); for (let i = 0; i < u8.length; i++) s += String.fromCharCode(u8[i]);
      window.vipadPush(btoa(s), 2, 48000);
    }, 21);
  });

  const row = host.getByTestId('link-guest');
  await row.waitFor({ timeout: 15000 });
  out.guest = await row.innerText();
  await host.getByTestId('link-accept').click();
  await host.waitForFunction(() => document.querySelector('[data-testid=link-guest]')?.getAttribute('data-status') === 'connected', null, { timeout: 20000 });
  out.connected = true;
  // The receiver's meter moves with OBSpad's sound, and it measures the delay.
  let level = 0;
  for (let i = 0; i < 60 && level <= 0.01; i++) {
    await host.waitForTimeout(250);
    level = Number(await host.getByTestId('link-guest-level').getAttribute('data-level'));
  }
  out.level = level;
  await host.getByTestId('link-latency').filter({ hasText: 'ms' }).first().waitFor({ timeout: 10000 }).catch(() => {});
  out.latency = await host.getByTestId('link-latency').first().innerText().catch(() => '');
  // Record OBSpad into Vipad.
  await host.getByTestId('link-record-toggle').check();
  await host.keyboard.press('Escape');
  await host.getByTestId('topbar-record').click();
  await host.waitForTimeout(2000);
  await host.getByTestId('rec-badge').click();
  let peak = 0;
  for (let i = 0; i < 40 && peak <= 0.01; i++) {
    await host.waitForTimeout(250);
    peak = await host.evaluate(() => {
      const d = window.__vipad.getState().active();
      if (!d || !d.audio.channels[0].length) return 0;
      let p = 0; for (const c of d.audio.channels) for (let i = 0; i < c.length; i += 5) p = Math.max(p, Math.abs(c[i]));
      return p;
    });
  }
  out.recordedPeak = peak;
  out.status = await obs.evaluate(() => window.__status.map((s) => s.status));
  // The app's page, with the bundled Vipad Link client, joining through the
  // real service (unreachable from this test machine): it loads, joins the
  // same channel Vipad uses, and says plainly that it can't reach it.
  const online = await ctx.newPage();
  online.on('pageerror', (e) => out.errors.push('online: ' + e));
  await online.goto(base + '/obspad-link-online.html');
  out.bundle = await online.evaluate(() => {
    const c = new window.VipadRealtime.RealtimeClient('wss://example.invalid/realtime/v1', { params: { apikey: 'x' } });
    const ch = c.channel('vipad-link:ABC234', { config: { broadcast: { self: false, ack: false } } });
    return ch.topic;
  });
  await online.evaluate(() => window.vipadStart({ code: 'ABC234', signal: 'supabase' }));
  await online.waitForFunction(() => window.__status.some((s) => s.status === 'error'), null, { timeout: 20000 });
  out.onlineError = await online.evaluate(() => window.__status.find((s) => s.status === 'error').error);
  // OBSpad stops: the receiver drops it.
  await obs.evaluate(() => window.vipadStop());
  await host.getByTestId('link-badge').click().catch(() => {});
  let gone = false;
  for (let i = 0; i < 40 && !gone; i++) { await host.waitForTimeout(250); gone = (await host.getByTestId('link-guest').count()) === 0; }
  out.droppedOnStop = gone;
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
      expect(res['guest'], contains('OBSpad (Front tablet)'));
      expect(res['connected'], isTrue);
      expect(res['level'] as num, greaterThan(0.01)); // Vipad's meter moves with OBSpad's sound
      expect(res['latency'], contains('ms'));
      expect(res['recordedPeak'] as num, greaterThan(0.05)); // and it records it
      expect(res['status'], containsAllInOrder(['ready', 'starting', 'waiting', 'connecting', 'live']));
      expect(res['droppedOnStop'], isTrue);
      expect(res['bundle'], 'realtime:vipad-link:ABC234');
      expect(res['onlineError'], anyOf(contains('Could not reach the Vipad Link service'), contains('refused')));
    } finally {
      await server.close(force: true);
      dir.deleteSync(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 3)), skip: _ready ? false : 'Vipad web build (dist/) or Playwright not available');
}
