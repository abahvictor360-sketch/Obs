// "Network Microphone" sources: a microphone on another device, heard in
// OBSpad. Vipad Link: Vipad's Send tab joins this source's code and is
// accepted here (a hidden WebView receives the WebRTC audio). VBAN: the
// Vipad desktop app, Voicemeeter or VBAN Talkie send to this tablet's IP.
// Either way the sound goes into the live mix like a phone over RTMP.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter/widgets.dart' show Size;
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import 'vban.dart';
import 'vipad_link_page.dart';

/// A device asking to send, or sending, to a Vipad Link network microphone.
class NetworkMicGuest {
  const NetworkMicGuest(this.id, this.name, this.device, this.quality, this.status);
  final String id, name, device, quality;

  /// pending | connecting | connected | reconnecting | lost
  final String status;
}

/// Live state of one Network Microphone source.
class NetworkMicFeed {
  NetworkMicFeed(this.mode, this.code);
  final String mode, code;

  /// starting | listening | error (Vipad Link); listening (VBAN).
  String status = 'starting';
  String? error;
  List<NetworkMicGuest> guests = const [];

  /// VBAN: who is sending, and what.
  String? from, format;
  DateTime? lastAudio;
  bool get hearing => lastAudio != null && DateTime.now().difference(lastAudio!) < const Duration(seconds: 2);

  HeadlessInAppWebView? _view;
  InAppWebViewController? _controller;
  bool _autoAccept = false;
  String _stream = '';
}

class NetworkMicService extends ChangeNotifier {
  NetworkMicService({this.vbanPort = kVbanPort});

  final int vbanPort;

  /// The microphone's sound (sourceId, interleaved float PCM).
  void Function(String sourceId, Float32List pcm, int rate, int channels)? onAudio;

  final Map<String, NetworkMicFeed> _feeds = {};
  VbanReceiver? _vban;
  String? vbanError;

  bool get vipadSupported => !kIsWeb && (Platform.isAndroid || Platform.isIOS);
  bool get vbanSupported => !kIsWeb;

  NetworkMicFeed? feed(String sourceId) => _feeds[sourceId];

  /// Keeps exactly [wanted] (sourceId -> settings) listening.
  void sync(Map<String, Map<String, dynamic>> wanted) {
    for (final id in _feeds.keys.toList()) {
      final w = wanted[id];
      final f = _feeds[id]!;
      if (w == null || (w['mode'] ?? 'vipad') != f.mode || (w['code'] ?? '') != f.code) _close(id);
    }
    for (final e in wanted.entries) {
      final mode = e.value['mode'] as String? ?? 'vipad';
      var f = _feeds[e.key];
      if (f == null) {
        f = NetworkMicFeed(mode, e.value['code'] as String? ?? '');
        _feeds[e.key] = f;
        if (mode == 'vipad') _openVipad(e.key, f);
      }
      f._stream = (e.value['stream'] as String? ?? '').trim();
      final auto = e.value['autoAccept'] == true;
      if (auto != f._autoAccept) {
        f._autoAccept = auto;
        f._controller?.evaluateJavascript(source: 'window.vipadSetAutoAccept && window.vipadSetAutoAccept($auto)');
      }
    }
    _updateVban();
    notifyListeners();
  }

  // ---------------------------------------------------------------- VBAN

  void _updateVban() {
    final want = vbanSupported && _feeds.values.any((f) => f.mode == 'vban');
    if (want && _vban == null) {
      final rx = VbanReceiver(port: vbanPort)..onAudio = _onVban;
      _vban = rx;
      rx.start().then((_) {
        vbanError = null;
        for (final f in _feeds.values.where((f) => f.mode == 'vban')) {
          f.status = 'listening';
        }
        notifyListeners();
      }, onError: (Object e) {
        _vban = null;
        vbanError = 'Could not listen on UDP port $vbanPort: $e';
        notifyListeners();
      });
    } else if (!want && _vban != null) {
      _vban!.stop();
      _vban = null;
    }
  }

  void _onVban(VbanAudio a, String from) {
    for (final e in _feeds.entries) {
      final f = e.value;
      if (f.mode != 'vban') continue;
      if (f._stream.isNotEmpty && f._stream.toLowerCase() != a.streamName.toLowerCase()) continue;
      final first = !f.hearing || f.from != '$from · ${a.streamName}';
      f
        ..status = 'listening'
        ..from = '$from · ${a.streamName}'
        ..format = '${a.sampleRate ~/ 1000} kHz · ${a.channels == 1 ? 'mono' : '${a.channels} ch'}'
        ..lastAudio = DateTime.now();
      onAudio?.call(e.key, a.samples, a.sampleRate, a.channels);
      if (first) notifyListeners();
    }
  }

  // ---------------------------------------------------------------- Vipad Link

  Future<void> _openVipad(String id, NetworkMicFeed f) async {
    if (!vipadSupported) {
      f
        ..status = 'error'
        ..error = 'Vipad Link works in the Android and iPad apps; VBAN works everywhere.';
      notifyListeners();
      return;
    }
    try {
      final page = vipadLinkReceiverPage(realtimeJs: await rootBundle.loadString(kRealtimeAsset));
      final loaded = Completer<void>();
      f._view = HeadlessInAppWebView(
        initialSize: const Size(2, 2),
        initialData: InAppWebViewInitialData(
            data: page, baseUrl: WebUri('https://obspad.vercel.app/vipad-receive'), mimeType: 'text/html'),
        initialSettings: InAppWebViewSettings(
          javaScriptEnabled: true,
          mediaPlaybackRequiresUserGesture: false,
          allowsInlineMediaPlayback: true,
          isInspectable: kDebugMode,
        ),
        onWebViewCreated: (c) {
          f._controller = c;
          c.addJavaScriptHandler(handlerName: 'vipadRx', callback: (args) {
            if (args.isNotEmpty) _onPage(f, jsonDecode('${args.first}') as Map<String, dynamic>);
            return null;
          });
          c.addJavaScriptHandler(handlerName: 'vipadPcm', callback: (args) {
            if (args.length >= 3 && _feeds[id] == f) {
              onAudio?.call(id, decodePcm('${args[0]}'), (args[2] as num).toInt(), (args[1] as num).toInt());
              f.lastAudio = DateTime.now();
            }
            return null;
          });
        },
        onLoadStop: (_, _) {
          if (!loaded.isCompleted) loaded.complete();
        },
      );
      await f._view!.run();
      await loaded.future.timeout(const Duration(seconds: 15));
      if (_feeds[id] != f) return;
      final opts = jsonEncode({'code': f.code, 'name': 'OBSpad', 'autoAccept': f._autoAccept});
      await f._controller!.evaluateJavascript(source: 'window.vipadHost($opts)');
    } catch (e) {
      f
        ..status = 'error'
        ..error = 'Could not start Vipad Link: $e';
      notifyListeners();
    }
  }

  void _onPage(NetworkMicFeed f, Map<String, dynamic> m) {
    if (m['type'] == 'status') {
      if (m['status'] == 'ready') return;
      f
        ..status = m['status'] as String
        ..error = m['error'] as String?;
    } else if (m['type'] == 'guests') {
      f.guests = [
        for (final g in (m['guests'] as List).cast<Map>())
          NetworkMicGuest('${g['id']}', '${g['name']}', '${g['device'] ?? ''}', '${g['quality'] ?? ''}',
              '${g['status']}'),
      ];
    }
    notifyListeners();
  }

  /// Lets a pending Vipad sender in.
  void accept(String sourceId, String guestId) =>
      _feeds[sourceId]?._controller?.evaluateJavascript(source: 'window.vipadAccept(${jsonEncode(guestId)})');

  /// Turns a sender away (or disconnects it).
  void reject(String sourceId, String guestId, {bool kick = false}) =>
      _feeds[sourceId]?._controller?.evaluateJavascript(
          source: 'window.vipadReject(${jsonEncode(guestId)}, ${jsonEncode(kick ? 'The receiver disconnected you.' : 'The receiver declined your request.')})');

  /// 16-bit little-endian PCM (base64) to float.
  static Float32List decodePcm(String b64) {
    final bytes = base64Decode(b64);
    final b = ByteData.sublistView(bytes);
    final out = Float32List(bytes.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = b.getInt16(i * 2, Endian.little) / 32768;
    }
    return out;
  }

  void _close(String id) {
    final f = _feeds.remove(id);
    if (f == null) return;
    f._controller?.evaluateJavascript(source: 'window.vipadStopHost && window.vipadStopHost()').catchError((_) => null);
    final v = f._view;
    if (v != null) Future<void>.delayed(const Duration(milliseconds: 300), v.dispose);
  }

  @override
  void dispose() {
    for (final id in _feeds.keys.toList()) {
      _close(id);
    }
    _vban?.stop();
    _vban = null;
    super.dispose();
  }
}
