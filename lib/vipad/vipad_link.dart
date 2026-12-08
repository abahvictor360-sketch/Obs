// OBSpad as a Vipad Link sender: a hidden WebView runs vipadLinkSenderPage()
// (the same pairing and WebRTC/Opus as Vipad's own sender) and OBSpad pushes
// the Program's mixed sound into it instead of a microphone.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter/widgets.dart' show Size;
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../output/encoder_backend.dart';
import 'vipad_link_page.dart';

enum VipadLinkStatus { idle, starting, waiting, connecting, live, reconnecting, error, ended }

/// Vipad Link sound quality (as in Vipad).
enum VipadQuality {
  voice('Voice', 'Mono 64 kbps: speech, lowest data'),
  music('Music', 'Stereo 128 kbps: singing and instruments'),
  hifi('Hi-fi', 'Stereo 256 kbps: near-lossless, needs good Wi-Fi');

  const VipadQuality(this.label, this.description);
  final String label, description;
}

/// Vipad's 6-letter codes (no 0/O, 1/I/L): "abc-234", "ABC 234" -> "ABC234".
String? normalizeVipadCode(String input) {
  const alphabet = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
  final c = input.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '');
  return c.length == 6 && c.split('').every(alphabet.contains) ? c : null;
}

class VipadLinkSender extends ChangeNotifier {
  VipadLinkSender({required this.subscribe});

  /// Starts receiving the Program's mixed sound; returns how to stop.
  final Future<void Function()> Function(void Function(PcmChunk) onPcm) subscribe;

  VipadLinkStatus status = VipadLinkStatus.idle;
  String? error, hostName, code;

  bool get active => status != VipadLinkStatus.idle && status != VipadLinkStatus.error && status != VipadLinkStatus.ended;
  bool get supported => !kIsWeb && (Platform.isAndroid || Platform.isIOS);

  HeadlessInAppWebView? _view;
  InAppWebViewController? _controller;
  void Function()? _unsubscribe;
  final _batch = <PcmChunk>[];
  Completer<void>? _pageReady;

  /// The Program mix as base64 interleaved 16-bit little-endian PCM.
  static String encodePcm(Float32List pcm) {
    final b = ByteData(pcm.length * 2);
    for (var i = 0; i < pcm.length; i++) {
      final v = pcm[i];
      b.setInt16(i * 2, v >= 1 ? 32767 : v <= -1 ? -32768 : (v * 32768).round().clamp(-32768, 32767), Endian.little);
    }
    return base64Encode(b.buffer.asUint8List());
  }

  /// Joins the Vipad receiver showing [code] (Vipad: Link › Receive).
  Future<void> join(String code, {String name = 'OBSpad', VipadQuality quality = VipadQuality.music}) async {
    final c = normalizeVipadCode(code);
    if (c == null) {
      _set(VipadLinkStatus.error, error: 'Type the 6-letter code Vipad shows (Link › Receive), e.g. ABC-234.');
      return;
    }
    if (!supported) {
      _set(VipadLinkStatus.error, error: 'Vipad Link works in the Android and iPad apps.');
      return;
    }
    await leave();
    this.code = c;
    _set(VipadLinkStatus.starting);
    try {
      await _ensurePage();
      _unsubscribe = await subscribe(_onPcm);
      final opts = jsonEncode({'code': c, 'name': name, 'quality': quality.name, 'lowLatency': true});
      await _controller!.evaluateJavascript(source: 'window.vipadStart($opts)');
    } catch (e) {
      await leave();
      _set(VipadLinkStatus.error, error: 'Could not start Vipad Link: $e');
    }
  }

  Future<void> leave() async {
    _unsubscribe?.call();
    _unsubscribe = null;
    _batch.clear();
    try {
      await _controller?.evaluateJavascript(source: 'window.vipadStop && window.vipadStop()');
    } catch (_) {}
    if (status != VipadLinkStatus.error) _set(VipadLinkStatus.idle);
  }

  Future<void> _ensurePage() async {
    if (_controller != null) return _pageReady!.future;
    final ready = _pageReady = Completer<void>();
    _view = HeadlessInAppWebView(
      initialSize: const Size(2, 2),
      // A secure (https) origin, which WebRTC and audio worklets need.
      initialData: InAppWebViewInitialData(
          data: vipadLinkSenderPage(realtimeJs: await rootBundle.loadString(kRealtimeAsset)), baseUrl: WebUri('https://obspad.vercel.app/vipad-link'), mimeType: 'text/html'),
      initialSettings: InAppWebViewSettings(
        javaScriptEnabled: true,
        mediaPlaybackRequiresUserGesture: false,
        allowsInlineMediaPlayback: true,
        isInspectable: kDebugMode,
      ),
      onWebViewCreated: (c) {
        _controller = c;
        c.addJavaScriptHandler(handlerName: 'vipadLink', callback: (args) {
          if (args.isEmpty) return null;
          _onStatus(jsonDecode('${args.first}') as Map<String, dynamic>);
          return null;
        });
      },
      onLoadStop: (_, _) {
        if (!ready.isCompleted) ready.complete();
      },
      onReceivedError: (_, _, e) {
        if (!ready.isCompleted) ready.completeError(e.description);
      },
    );
    await _view!.run();
    await ready.future.timeout(const Duration(seconds: 15));
  }

  void _onStatus(Map<String, dynamic> m) {
    final s = VipadLinkStatus.values.where((v) => v.name == m['status']).firstOrNull;
    if (s == null) return; // 'ready'
    if (m['host'] is String) hostName = m['host'] as String;
    if (s == VipadLinkStatus.idle && status == VipadLinkStatus.idle) return;
    _set(s, error: m['error'] as String?);
    if (s == VipadLinkStatus.error || s == VipadLinkStatus.ended) {
      _unsubscribe?.call();
      _unsubscribe = null;
    }
  }

  void _onPcm(PcmChunk c) {
    final ctl = _controller;
    if (ctl == null) return;
    // Two encoder blocks (~43 ms) per call keeps the bridge light.
    _batch.add(c);
    if (_batch.length < 2) return;
    final n = _batch.fold<int>(0, (a, b) => a + b.samples.length);
    final all = Float32List(n);
    var o = 0;
    for (final b in _batch) {
      all.setAll(o, b.samples);
      o += b.samples.length;
    }
    final ch = _batch.first.channels, rate = _batch.first.sampleRate;
    _batch.clear();
    ctl.evaluateJavascript(source: 'window.vipadPush("${encodePcm(all)}",$ch,$rate)').catchError((_) => null);
  }

  void _set(VipadLinkStatus s, {String? error}) {
    status = s;
    this.error = error;
    notifyListeners();
  }

  @override
  void dispose() {
    _unsubscribe?.call();
    _view?.dispose();
    _view = null;
    _controller = null;
    super.dispose();
  }
}
