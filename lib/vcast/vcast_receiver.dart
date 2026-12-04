import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../live/mpegts.dart' show H264Packer;
import '../live/rtmp_input_service.dart' show StreamInDecoder;
import 'vcast_protocol.dart';

enum VcastReceiverState { waiting, live }

/// Live state of one "Vcast Screen Receiver" source.
class VcastFeed extends ChangeNotifier {
  VcastFeed(this.name);

  /// The name senders see.
  final String name;
  int? textureId;
  int port = 0;
  VcastReceiverState state = VcastReceiverState.waiting;

  /// Who is casting: the phone's name (from HELLO) and address.
  String? device, from;
  String? message;
  int width = 0, height = 0;
  bool hasAudio = false;

  void _changed() => notifyListeners();
}

class _Rx {
  _Rx(this.name, this.feed);
  final String name;
  final VcastFeed feed;
  ServerSocket? server;
  _Session? session;
  bool closed = false;
}

class _Session {
  _Session(this.socket);
  final Socket socket;
  final reader = VcastReader();
  final packer = H264Packer();
  Timer? idle;
  bool closed = false;

  void close() {
    if (closed) return;
    closed = true;
    idle?.cancel();
    socket.destroy();
  }
}

/// Receives phones casting with the Vcast app (and any other Vcast sender) on
/// the "Vcast Screen Receiver" sources that are on Program or Preview: each
/// listens on its own TCP port (48690, 48691, ...), all answer the senders'
/// discovery broadcast on UDP 48689, and the H.264 / AAC they send is decoded
/// natively onto a texture and into the stream mix, like a Phone / Encoder.
class VcastReceiverService extends ChangeNotifier {
  VcastReceiverService({required StreamInDecoder decoder, this.basePort = kVcastReceiverPort})
      : _decoder = decoder {
    // The decoder is shared with the Phone / Encoder sources: chain its callbacks.
    final prevSize = decoder.onSize;
    decoder.onSize = (id, w, h) {
      final f = _rx[id]?.feed;
      if (f == null) return prevSize?.call(id, w, h);
      f
        ..width = w
        ..height = h;
      f._changed();
    };
    final prevError = decoder.onError;
    decoder.onError = (id, message) {
      final f = _rx[id]?.feed;
      if (f == null) return prevError?.call(id, message);
      f.message = message;
      f._changed();
    };
  }

  final StreamInDecoder _decoder;
  final int basePort;

  /// Listening for discovery broadcasts (Android needs a multicast lock).
  void Function(bool listening)? onDiscovery;

  final Map<String, _Rx> _rx = {};
  RawDatagramSocket? _udp;
  bool _listening = false;
  String? discoveryError;

  bool get supported => !kIsWeb;

  VcastFeed? feed(String sourceId) => _rx[sourceId]?.feed;

  /// Keeps exactly [wanted] (sourceId -> receiver name) listening.
  void sync(Map<String, String> wanted) {
    var changed = false;
    for (final id in _rx.keys.toList()) {
      if (wanted[id] != _rx[id]!.name) {
        _close(id);
        changed = true;
      }
    }
    for (final e in wanted.entries) {
      if (_rx.containsKey(e.key)) continue;
      final r = _Rx(e.value, VcastFeed(e.value));
      _rx[e.key] = r;
      _open(e.key, r);
      changed = true;
    }
    _updateDiscovery();
    if (changed) notifyListeners();
  }

  Future<void> _open(String id, _Rx r) async {
    if (!supported) return;
    final tex = await _decoder.open(id);
    if (r.closed) {
      _decoder.close(id);
      return;
    }
    r.feed.textureId = tex;
    // Like Vcast in OBS: the next free port of ten.
    final used = {for (final o in _rx.values) o.feed.port};
    for (var i = 0; i < 10 && r.server == null; i++) {
      final port = basePort + i;
      if (used.contains(port)) continue;
      try {
        r.server = await ServerSocket.bind(InternetAddress.anyIPv4, port);
      } catch (_) {}
    }
    if (r.closed) {
      await r.server?.close();
      return;
    }
    final server = r.server;
    if (server == null) {
      r.feed.message = 'Could not open a network port for the Vcast app';
      r.feed._changed();
      return;
    }
    r.feed.port = server.port;
    r.feed._changed();
    server.listen((s) => _accept(id, r, s));
    notifyListeners();
  }

  void _accept(String id, _Rx r, Socket socket) {
    if (r.closed) {
      socket.destroy();
      return;
    }
    socket.setOption(SocketOption.tcpNoDelay, true);
    final s = _Session(socket);
    void end() {
      s.close();
      if (r.session != s) return;
      r.session = null;
      r.feed
        ..state = VcastReceiverState.waiting
        ..device = null
        ..from = null
        ..hasAudio = false;
      r.feed._changed();
      notifyListeners();
    }

    void resetIdle() {
      s.idle?.cancel();
      // The protocol drops a sender after 10 seconds without a frame.
      s.idle = Timer(const Duration(seconds: 10), end);
    }

    resetIdle();
    socket.listen((data) {
      if (s.closed) return;
      final List<VcastFrame> frames;
      final wasHandshake = s.reader.handshakeDone;
      try {
        frames = s.reader.add(data);
      } on FormatException catch (e) {
        if (!s.reader.handshakeDone) socket.add(utf8.encode('VCAST/1 ERR ${e.message}\n'));
        end();
        return;
      }
      if (!wasHandshake && s.reader.handshakeDone) {
        // A new sender replaces the current one, like a TV.
        r.session?.close();
        r.session = s;
        socket.add(utf8.encode('VCAST/1 OK ${r.name}\n'));
        r.feed
          ..state = VcastReceiverState.live
          ..from = socket.remoteAddress.address
          ..message = null;
        r.feed._changed();
        notifyListeners();
      }
      if (frames.isNotEmpty) resetIdle();
      for (final f in frames) {
        if (!_frame(id, r, s, f)) {
          end();
          return;
        }
      }
    }, onError: (_) => end(), onDone: end, cancelOnError: true);
  }

  /// Handles one frame; false ends the session.
  bool _frame(String id, _Rx r, _Session s, VcastFrame f) {
    if (r.session != s) return false;
    switch (f.type) {
      case VcastFrameType.hello:
        final d = vcastHelloDevice(f.payload);
        if (d != null) {
          r.feed.device = d;
          r.feed._changed();
        }
      case VcastFrameType.videoConfig:
        if (f.payload.isEmpty) return true;
        if (f.payload[0] == 2) {
          r.feed.message = 'The phone sends H.265: set the Vcast app to H.264';
          r.feed._changed();
          return true;
        }
        s.packer.add(Uint8List.sublistView(f.payload, 1),
            onConfig: (avcc) => _decoder.videoConfig(id, avcc), onFrame: (_, _) {});
      case VcastFrameType.videoFrame:
      case VcastFrameType.videoKeyframe:
        s.packer.add(f.payload,
            onConfig: (avcc) => _decoder.videoConfig(id, avcc),
            onFrame: (data, key) =>
                _decoder.video(id, data, keyframe: key || f.type == VcastFrameType.videoKeyframe));
      case VcastFrameType.audioConfig:
        if (f.payload.length >= 6 && f.payload[0] == 1) {
          final b = ByteData.sublistView(f.payload);
          final rate = b.getUint32(1), ch = f.payload[5];
          var asc = Uint8List.sublistView(f.payload, 6);
          if (asc.length < 2) asc = _asc(rate, ch);
          _decoder.audioConfig(id, Uint8List.fromList(asc));
          r.feed.hasAudio = true;
          r.feed._changed();
        }
      case VcastFrameType.audioFrame:
        _decoder.audio(id, f.payload);
      case VcastFrameType.bye:
        return false;
      default:
        break; // PING and unknown types (forward compatibility)
    }
    return true;
  }

  /// AAC-LC AudioSpecificConfig for [rate] and [channels].
  static Uint8List _asc(int rate, int channels) {
    const rates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350];
    var idx = rates.indexOf(rate);
    if (idx < 0) idx = 3;
    return Uint8List.fromList([(2 << 3) | (idx >> 1), ((idx & 1) << 7) | (channels << 3)]);
  }

  void _updateDiscovery() {
    final want = supported && _rx.isNotEmpty;
    if (want == _listening) return;
    _listening = want;
    onDiscovery?.call(want);
    if (want) {
      RawDatagramSocket.bind(InternetAddress.anyIPv4, kVcastDiscoveryPort, reuseAddress: true).then((u) {
        if (!_listening) {
          u.close();
          return;
        }
        _udp = u;
        u.broadcastEnabled = true;
        u.listen((e) {
          if (e != RawSocketEvent.read) return;
          while (true) {
            final dg = u.receive();
            if (dg == null) break;
            if (dg.data.length < 6 || !_startsWith(dg.data, kVcastQuery)) continue;
            for (final r in _rx.values) {
              if (r.feed.port == 0) continue;
              try {
                u.send(vcastDiscoveryReply(r.name, r.feed.port), dg.address, dg.port);
              } catch (_) {}
            }
          }
        });
      }).catchError((Object e) {
        discoveryError = 'Phones can\'t find this tablet automatically ($e); type its address in the Vcast app.';
        notifyListeners();
      });
    } else {
      _udp?.close();
      _udp = null;
    }
  }

  static bool _startsWith(Uint8List a, List<int> b) {
    for (var i = 0; i < b.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  void _close(String id) {
    final r = _rx.remove(id);
    if (r == null) return;
    r.closed = true;
    r.session?.close();
    r.server?.close();
    _decoder.close(id);
  }

  @override
  void dispose() {
    for (final id in _rx.keys.toList()) {
      _close(id);
    }
    _updateDiscovery();
    super.dispose();
  }
}
