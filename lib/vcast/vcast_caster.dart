import 'dart:async';

import 'package:flutter/foundation.dart';

import '../output/codec_utils.dart';
import '../output/encoder_backend.dart';
import 'fmp4.dart';
import 'ts_muxer.dart';
import 'vcast_cast.dart';

/// "Cast Program to" a TV with Vcast: muxes the encoder's H.264 + AAC into a
/// live MPEG-TS, serves it over HTTP and drives the TVs over DLNA. Several
/// TVs can play at once, plus players opening the link (VLC, Kodi) and web
/// browsers (fragmented MP4, or motion JPEG).
///
/// The decoder buffer a TV is given: 0.1 s in 90 kHz units.
const kPtsDelay90k = 9000;

class VcastCaster extends ChangeNotifier {
  VcastCaster({Dlna? dlna, VcastStreamServer? server})
      : dlna = dlna ?? Dlna(),
        server = server ?? VcastStreamServer() {
    this.server
      ..mp4Init = (() => _fmp4.ready ? _fmp4.initSegment() : null)
      ..mp4Codecs = (() => _fmp4.codecs)
      ..onViewers = (n) {
        if (n > _lastViewers) onWantKeyframe?.call();
        _lastViewers = n;
        final jpeg = this.server.viewersOf(VcastViewerKind.mjpeg) > 0;
        if (jpeg != _wantJpeg) {
          _wantJpeg = jpeg;
          onWantJpeg?.call(jpeg);
        }
        notifyListeners();
      };
  }

  final _fmp4 = Fmp4Muxer();
  bool _wantJpeg = false;

  /// Browsers on motion JPEG are watching: the encoder should (or no longer
  /// needs to) make JPEG pictures, which come back through [pushJpeg].
  void Function(bool want)? onWantJpeg;

  /// The address web browsers open (the Program, full screen).
  String webUrl([String? forIp]) {
    final host = forIp == null ? (addresses.isEmpty ? '<tablet IP>' : addresses.first) : pickLocalAddress(addresses, forIp);
    return 'http://$host:${server.port}/';
  }

  /// A JPEG picture of the Program for motion-JPEG browsers.
  void pushJpeg(Uint8List jpeg) {
    if (active && _wantJpeg) server.sendJpeg(jpeg);
  }

  final Dlna dlna;
  final VcastStreamServer server;
  final _mux = TsMuxer();
  int _lastViewers = 0;

  /// The encoder should make a keyframe (a viewer just joined).
  void Function()? onWantKeyframe;

  /// Starts / stops the encoder for casting.
  Future<void> Function()? onStart;
  Future<void> Function()? onStop;

  List<DlnaDevice> devices = const [];
  bool searching = false;
  String? error;
  final Map<String, DlnaDevice> playing = {};

  /// The link stays up for players (VLC) even with no TV.
  bool linkOn = false;
  List<String> addresses = const [];
  int? _basePtsUs;

  /// Tests: start the stream clock this far in, to check hours-long casts
  /// (timestamps past 3 hours, the MPEG-TS 26.5-hour wrap) in seconds.
  @visibleForTesting
  int debugStartUs = 0;
  int _lastRelUs = 0;
  bool _rebase = false;

  bool get active => server.running;
  int get viewers => server.viewers;

  /// The stream URL a device at [forIp] (or anyone) should open.
  String url([String? forIp]) {
    final host = forIp == null ? (addresses.isEmpty ? '<tablet IP>' : addresses.first) : pickLocalAddress(addresses, forIp);
    return 'http://$host:${server.port}$kVcastStreamPath';
  }

  Future<void> search({String? ip}) async {
    if (kIsWeb) return;
    searching = true;
    error = null;
    notifyListeners();
    try {
      final found = await dlna.discover(ip: ip);
      if (ip != null) {
        devices = [...devices.where((d) => !found.any((f) => f.udn == d.udn)), ...found];
        if (found.isEmpty) error = 'No TV answered at $ip';
      } else {
        // Keep TVs that are playing even if they didn't answer this time.
        devices = [...found, ...playing.values.where((p) => !found.any((f) => f.udn == p.udn))];
      }
    } catch (e) {
      error = 'Search failed: $e';
    }
    searching = false;
    notifyListeners();
  }

  Future<void> _ensureRunning() async {
    if (active) return;
    _basePtsUs = null;
    _lastRelUs = 0;
    _rebase = false;
    await server.start();
    addresses = await localIpv4Addresses();
    await onStart?.call();
  }

  Future<void> _maybeStop() async {
    if (playing.isNotEmpty || linkOn || !active) return;
    await server.stop();
    await onStop?.call();
  }

  /// Casts the Program to [d].
  Future<void> castTo(DlnaDevice d) async {
    error = null;
    try {
      await _ensureRunning();
      playing[d.udn] = d;
      _lastSeen[d.udn] = DateTime.now();
      _failures.remove(d.udn);
      notifyListeners();
      await dlna.play(d, url(d.ip), title: server.title);
    } catch (e) {
      playing.remove(d.udn);
      error = 'Could not cast to ${d.name}: $e';
      await _maybeStop();
    }
    _watch();
    notifyListeners();
  }

  // Long casts: a smart TV whose connection drops (a Wi-Fi blip, the TV
  // switched input and back) stops for good and doesn't ask again, unlike
  // Vcast TV and web browsers. Notice it and tell it to play again.
  Timer? _watchdog;
  final _lastSeen = <String, DateTime>{};
  final _lastRestart = <String, DateTime>{};
  final _failures = <String, int>{};

  /// A TV not pulling the stream for this long is restarted...
  static const kRestartAfter = Duration(seconds: 6);

  /// ...at most this often, and given up on after [kMaxRestartFailures]
  /// restarts it didn't answer (turned off, left the network).
  static const kRestartEvery = Duration(seconds: 15);
  static const kMaxRestartFailures = 4;

  /// TVs restarted after their connection dropped (for tests and the status).
  int restarts = 0;

  void _watch() {
    if (playing.isEmpty) {
      _watchdog?.cancel();
      _watchdog = null;
      return;
    }
    _watchdog ??= Timer.periodic(const Duration(seconds: 2), (_) => _checkTvs());
  }

  Future<void> _checkTvs() async {
    if (!active || playing.isEmpty) return _watch();
    final now = DateTime.now();
    final peers = server.tsPeers;
    // A TV may pull the stream from another address than the one it
    // announces (Wi-Fi and Ethernet): count unmatched connections as the
    // missing TVs rather than interrupt one that is playing.
    final tvIps = {for (final d in playing.values) d.ip};
    var unmatched = peers.where((p) => !tvIps.contains(p)).length;
    for (final d in playing.values.toList()) {
      if (!peers.contains(d.ip) && unmatched > 0) {
        unmatched--;
        _lastSeen[d.udn] = now;
        continue;
      }
      if (peers.contains(d.ip)) {
        _lastSeen[d.udn] = now;
        _failures.remove(d.udn);
        continue;
      }
      final seen = _lastSeen[d.udn] ?? now;
      final restarted = _lastRestart[d.udn];
      if (now.difference(seen) < kRestartAfter) continue;
      if (restarted != null && now.difference(restarted) < kRestartEvery) continue;
      _lastRestart[d.udn] = now;
      try {
        await dlna.play(d, url(d.ip), title: server.title);
        restarts++;
        _failures.remove(d.udn);
      } catch (_) {
        final n = (_failures[d.udn] ?? 0) + 1;
        _failures[d.udn] = n;
        if (n >= kMaxRestartFailures && playing.remove(d.udn) != null) {
          error = 'Lost ${d.name}: it stopped answering (turned off or left the Wi-Fi?)';
          await _maybeStop();
          _watch();
        }
      }
      notifyListeners();
    }
  }

  Future<void> stopCasting(DlnaDevice d) async {
    playing.remove(d.udn);
    _watch();
    notifyListeners();
    try {
      await dlna.stop(d);
    } catch (_) {}
    await _maybeStop();
    notifyListeners();
  }

  Future<void> setLink(bool on) async {
    linkOn = on;
    if (on) {
      await _ensureRunning();
    } else {
      await _maybeStop();
    }
    notifyListeners();
  }

  Future<void> stopAll() async {
    final tvs = playing.values.toList();
    playing.clear();
    _watch();
    linkOn = false;
    await Future.wait(tvs.map((d) => dlna.stop(d).catchError((_) {})));
    await _maybeStop();
    notifyListeners();
  }

  /// Codec config and frames from the encoder.
  void push(EncodedPacket p) {
    if (!active) return;
    if (p.isConfig) {
      if (p.isVideo) {
        // A new video config mid-cast means the encoder restarted (a stream
        // or recording started at another size): keep the TV's clock going.
        if (_basePtsUs != null && !listEquals(_mux.videoHeaders, p.data)) _rebase = true;
        _mux.videoHeaders = Uint8List.fromList(p.data);
        _setMp4(() => _fmp4.setVideoConfig(p.data));
      } else {
        _mux.setAudioConfig(p.data);
        _setMp4(() => _fmp4.setAudioConfig(p.data));
      }
      return;
    }
    if (server.viewers == 0) return;
    if (_rebase) {
      _rebase = false;
      _basePtsUs = p.ptsUs - (_lastRelUs - debugStartUs + 40000);
    }
    final base = _basePtsUs ??= p.ptsUs;
    final rel = p.ptsUs - base + debugStartUs;
    if (rel > _lastRelUs) _lastRelUs = rel;
    final t90 = (rel * 9) ~/ 100;
    // Show each frame 0.1 s after the clock (PCR): just enough for the TV's
    // decoder, like Vcast for OBS. More only adds delay.
    final pts = t90 + kPtsDelay90k;
    final ts = server.viewersOf(VcastViewerKind.ts) > 0;
    final mp4 = server.viewersOf(VcastViewerKind.mp4) > 0 && _fmp4.ready;
    if (p.isVideo) {
      final key = p.isKeyframe || H264.splitAnnexB(p.data).any((n) => H264.nalType(n) == H264.nalIdr);
      if (ts) server.send(_mux.video(p.data, pts, t90, keyframe: key), keyframe: key, video: true);
      if (mp4) server.sendMp4(_fmp4.video(p.data, t90, keyframe: key), keyframe: key, video: true);
    } else {
      if (ts) server.send(_mux.audio(p.data, pts), keyframe: false, video: false);
      if (mp4 && _fmp4.hasAudio) server.sendMp4(_fmp4.audio(p.data, rel), keyframe: false, video: false);
    }
  }

  /// Updates the browsers' init segment; if it changed, they reconnect.
  void _setMp4(void Function() update) {
    final before = _fmp4.initVersion, wasReady = _fmp4.ready;
    update();
    if (wasReady && _fmp4.initVersion != before) server.resetMp4();
  }

  /// Gives the stored codec config when casting starts mid-stream.
  void primeConfig(EncodedPacket? video, EncodedPacket? audio) {
    if (video != null) push(video);
    if (audio != null) push(audio);
  }
}
