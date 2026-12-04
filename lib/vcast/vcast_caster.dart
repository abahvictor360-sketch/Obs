import 'dart:async';

import 'package:flutter/foundation.dart';

import '../output/codec_utils.dart';
import '../output/encoder_backend.dart';
import 'ts_muxer.dart';
import 'vcast_cast.dart';

/// "Cast Program to" a TV with Vcast: muxes the encoder's H.264 + AAC into a
/// live MPEG-TS, serves it over HTTP and drives the TVs over DLNA. Several
/// TVs can play at once, plus players opening the link (VLC, Kodi).
/// The decoder buffer a TV is given: 0.1 s in 90 kHz units.
const kPtsDelay90k = 9000;

class VcastCaster extends ChangeNotifier {
  VcastCaster({Dlna? dlna, VcastStreamServer? server})
      : dlna = dlna ?? Dlna(),
        server = server ?? VcastStreamServer() {
    this.server.onViewers = (n) {
      if (n > _lastViewers) onWantKeyframe?.call();
      _lastViewers = n;
      notifyListeners();
    };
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
      notifyListeners();
      await dlna.play(d, url(d.ip), title: server.title);
    } catch (e) {
      playing.remove(d.udn);
      error = 'Could not cast to ${d.name}: $e';
      await _maybeStop();
    }
    notifyListeners();
  }

  Future<void> stopCasting(DlnaDevice d) async {
    playing.remove(d.udn);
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
      } else {
        _mux.setAudioConfig(p.data);
      }
      return;
    }
    if (server.viewers == 0) return;
    if (_rebase) {
      _rebase = false;
      _basePtsUs = p.ptsUs - (_lastRelUs + 40000);
    }
    final base = _basePtsUs ??= p.ptsUs;
    final rel = p.ptsUs - base;
    if (rel > _lastRelUs) _lastRelUs = rel;
    final t90 = (rel * 9) ~/ 100;
    // Show each frame 0.1 s after the clock (PCR): just enough for the TV's
    // decoder, like Vcast for OBS. More only adds delay.
    final pts = t90 + kPtsDelay90k;
    if (p.isVideo) {
      final key = p.isKeyframe || H264.splitAnnexB(p.data).any((n) => H264.nalType(n) == H264.nalIdr);
      server.send(_mux.video(p.data, pts, t90, keyframe: key), keyframe: key, video: true);
    } else {
      server.send(_mux.audio(p.data, pts), keyframe: false, video: false);
    }
  }

  /// Gives the stored codec config when casting starts mid-stream.
  void primeConfig(EncodedPacket? video, EncodedPacket? audio) {
    if (video != null) push(video);
    if (audio != null) push(audio);
  }
}
