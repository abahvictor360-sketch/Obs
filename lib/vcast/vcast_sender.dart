// "Send Program to OBS": OBSpad as a Vcast sender. OBS Studio with the
// Vcast plugin shows it in a "Vcast Screen Receiver" source, like a phone
// running the Vcast app (docs/protocol.md in the Vcast repo, version 1):
// UDP discovery on 48689, then a TCP stream of H.264 + AAC frames.

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../output/codec_utils.dart';
import '../output/encoder_backend.dart';
import 'vcast_protocol.dart';

/// A Vcast receiver (an OBS "Vcast Screen Receiver" source, or OBSpad).
class VcastReceiverInfo {
  const VcastReceiverInfo({required this.name, required this.ip, required this.port});
  final String name, ip;
  final int port;
  String get key => '$ip:$port';

  @override
  bool operator ==(Object other) => other is VcastReceiverInfo && other.key == key;
  @override
  int get hashCode => key.hashCode;
}

enum VcastSendState { connecting, sending, retrying }

/// One connection to a receiver.
class VcastSendLink {
  VcastSendLink(this.receiver);
  final VcastReceiverInfo receiver;
  VcastSendState state = VcastSendState.connecting;
  String? message;

  /// The name the receiver answered with.
  String? remoteName;
  Socket? _socket;
  bool _closed = false;
  bool _waitKey = true;
  bool _configSent = false;
  final _queue = Queue<(Uint8List, DateTime)>();
  bool _writing = false;
  DateTime _lastSent = DateTime.now();
  Timer? _retry;

  /// A link this far behind skips to the next keyframe (Wi-Fi too slow).
  static const kMaxLag = Duration(milliseconds: 500);

  bool get _busy {
    if (_queue.isEmpty) return false;
    if (DateTime.now().difference(_queue.first.$2) <= kMaxLag) return false;
    _queue.clear();
    return true;
  }

  void _add(Uint8List frame) {
    final s = _socket;
    if (s == null || _closed) return;
    _queue.add((frame, DateTime.now()));
    if (!_writing) _pump(s);
  }

  Future<void> _pump(Socket s) async {
    _writing = true;
    try {
      while (_queue.isNotEmpty && !_closed && identical(s, _socket)) {
        s.add(_queue.removeFirst().$1);
        _lastSent = DateTime.now();
        await s.flush();
      }
    } catch (_) {
      // The read side notices the drop and reconnects.
    }
    _writing = false;
  }
}

/// Sends the Program (the encoder's H.264 + AAC) to one or more Vcast
/// receivers, reconnecting by itself after a drop.
class VcastSender extends ChangeNotifier {
  VcastSender({this.discoveryPort = kVcastDiscoveryPort, this.deviceName = 'OBSpad'});

  final int discoveryPort;

  /// The name OBS shows for this sender (HELLO).
  String deviceName;

  /// The encoder should make a keyframe (a receiver just connected).
  void Function()? onWantKeyframe;

  /// Starts / stops the encoder for sending.
  Future<void> Function()? onStart;
  Future<void> Function()? onStop;

  List<VcastReceiverInfo> receivers = const [];
  bool searching = false;
  String? error;
  final Map<String, VcastSendLink> links = {};

  Uint8List? _videoConfig, _audioConfig;
  Timer? _ping;

  bool get active => links.isNotEmpty;
  int get connected => links.values.where((l) => l.state == VcastSendState.sending).length;

  /// Finds receivers on the network (or at [ip], `ip` or `ip:port`).
  Future<void> search({String? ip, Duration timeout = const Duration(milliseconds: 1500)}) async {
    if (kIsWeb) return;
    searching = true;
    error = null;
    notifyListeners();
    try {
      final found = await discover(ip: ip, timeout: timeout);
      if (ip != null && found.isEmpty) {
        // No discovery answer (firewall, or discovery off): try it directly.
        final r = parseAddress(ip);
        if (r != null) found.add(r);
      }
      final keep = [for (final l in links.values) l.receiver];
      receivers = {...found, ...receivers.where((r) => ip != null), ...keep}.toList();
      if (receivers.isEmpty) error = ip == null ? null : 'Nothing answered at $ip';
    } catch (e) {
      error = 'Search failed: $e';
    }
    searching = false;
    notifyListeners();
  }

  /// `ip` or `ip:port` (default port 48690) as a receiver.
  static VcastReceiverInfo? parseAddress(String s) {
    final m = RegExp(r'^\s*(\d{1,3}(?:\.\d{1,3}){3})(?::(\d{1,5}))?\s*$').firstMatch(s);
    if (m == null) return null;
    return VcastReceiverInfo(name: m[1]!, ip: m[1]!, port: int.tryParse(m[2] ?? '') ?? kVcastReceiverPort);
  }

  /// Sends `VCAST?` to the network's broadcast addresses (or to [ip]) and
  /// collects the answers.
  Future<List<VcastReceiverInfo>> discover({String? ip, Duration timeout = const Duration(milliseconds: 1500)}) async {
    final sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    sock.broadcastEnabled = true;
    final found = <String, VcastReceiverInfo>{};
    sock.listen((e) {
      if (e != RawSocketEvent.read) return;
      for (var dg = sock.receive(); dg != null; dg = sock.receive()) {
        final r = parseDiscoveryReply(dg.data, dg.address.address);
        if (r == null) continue;
        // One entry per receiver, even when it answers on several addresses
        // (loopback and Wi-Fi): keep the network one.
        final same = '${r.name}\u0000${r.port}';
        final had = found[same];
        if (had == null || had.ip.startsWith('127.')) found[same] = r;
      }
    });
    final targets = <String>{};
    if (ip != null) {
      final host = parseAddress(ip)?.ip;
      if (host != null) targets.add(host);
    } else {
      targets.add('255.255.255.255');
      for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
        for (final a in i.addresses) {
          final p = a.address.split('.');
          if (p.length == 4) targets.add('${p[0]}.${p[1]}.${p[2]}.255');
        }
      }
      targets.add('127.0.0.1'); // OBS on this same device (tests, emulators)
    }
    // Twice: a datagram can be lost.
    for (var round = 0; round < 2; round++) {
      for (final t in targets) {
        try {
          sock.send(kVcastQuery + [10], InternetAddress(t), discoveryPort);
        } catch (_) {}
      }
      await Future<void>.delayed(timeout ~/ 2);
    }
    sock.close();
    return found.values.toList();
  }

  /// One receiver from a discovery answer (`VCAST!\n{json}`), or null.
  static VcastReceiverInfo? parseDiscoveryReply(Uint8List data, String from) {
    try {
      final text = utf8.decode(data);
      if (!text.startsWith('VCAST!\n')) return null;
      final j = jsonDecode(text.substring(7));
      if (j is! Map) return null;
      final port = j['port'];
      if (port is! int || port <= 0 || port > 65535) return null;
      final name = j['name'] is String && (j['name'] as String).isNotEmpty ? j['name'] as String : from;
      return VcastReceiverInfo(name: name, ip: from, port: port);
    } catch (_) {
      return null;
    }
  }

  /// Starts sending the Program to [r].
  Future<void> sendTo(VcastReceiverInfo r) async {
    if (links.containsKey(r.key)) return;
    error = null;
    final first = links.isEmpty;
    final link = VcastSendLink(r);
    links[r.key] = link;
    if (!receivers.contains(r)) receivers = [...receivers, r];
    notifyListeners();
    if (first) {
      try {
        await onStart?.call();
      } catch (e) {
        links.remove(r.key);
        error = 'Could not start the encoder: $e';
        notifyListeners();
        return;
      }
      _ping ??= Timer.periodic(const Duration(seconds: 1), (_) => _keepAlive());
    }
    _connect(link);
  }

  Future<void> stopSending(VcastReceiverInfo r) async {
    final l = links.remove(r.key);
    if (l == null) return;
    await _close(l, bye: true);
    await _maybeStop();
    notifyListeners();
  }

  Future<void> stopAll() async {
    final all = links.values.toList();
    links.clear();
    await Future.wait(all.map((l) => _close(l, bye: true)));
    await _maybeStop();
    notifyListeners();
  }

  Future<void> _maybeStop() async {
    if (links.isNotEmpty) return;
    _ping?.cancel();
    _ping = null;
    await onStop?.call();
  }

  /// Ends [l]; with [bye], says goodbye (BYE) after what is queued.
  Future<void> _close(VcastSendLink l, {bool bye = false}) async {
    l._retry?.cancel();
    final s = l._socket;
    if (s != null && bye && l.state == VcastSendState.sending) {
      l._add(vcastFrame(VcastFrameType.bye, const []));
      final end = DateTime.now().add(const Duration(seconds: 1));
      while ((l._writing || l._queue.isNotEmpty) && DateTime.now().isBefore(end)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }
    l._closed = true;
    l._socket = null;
    s?.destroy();
  }

  Future<void> _connect(VcastSendLink l) async {
    if (l._closed) return;
    l
      ..state = l.remoteName == null ? VcastSendState.connecting : VcastSendState.retrying
      .._waitKey = true
      .._configSent = false
      .._queue.clear();
    notifyListeners();
    Socket? s;
    try {
      s = await Socket.connect(l.receiver.ip, l.receiver.port, timeout: const Duration(seconds: 5));
      s.setOption(SocketOption.tcpNoDelay, true);
      s.add(kVcastMagic);
      final line = Completer<String>();
      final buf = <int>[];
      final sub = s.listen((d) {
        if (line.isCompleted) return; // the receiver sends nothing after its answer
        buf.addAll(d);
        final nl = buf.indexOf(10);
        if (nl >= 0) line.complete(utf8.decode(buf.sublist(0, nl), allowMalformed: true));
      }, onError: (Object e) {
        if (!line.isCompleted) line.completeError(e);
        _dropped(l, s!);
      }, onDone: () {
        if (!line.isCompleted) line.completeError(const SocketException('The receiver closed the connection'));
        _dropped(l, s!);
      }, cancelOnError: true);
      final answer = await line.future.timeout(const Duration(seconds: 5));
      if (!answer.startsWith('VCAST/1 OK')) {
        await sub.cancel();
        s.destroy();
        final why = answer.startsWith('VCAST/1 ERR') ? answer.substring(11).trim() : answer;
        throw SocketException('Refused: $why');
      }
      if (l._closed) {
        s.destroy();
        return;
      }
      l
        .._socket = s
        ..remoteName = answer.substring(10).trim()
        ..state = VcastSendState.sending
        ..message = null;
      l._add(vcastFrame(VcastFrameType.hello,
          utf8.encode(jsonEncode({'device': deviceName, 'os': Platform.operatingSystem, 'app': 'OBSpad'}))));
      _sendConfig(l);
      onWantKeyframe?.call();
      notifyListeners();
    } catch (e) {
      s?.destroy();
      if (l._closed) return;
      l
        ..state = VcastSendState.retrying
        ..message = _friendly(e);
      notifyListeners();
      l._retry = Timer(const Duration(seconds: 2), () => _connect(l));
    }
  }

  void _dropped(VcastSendLink l, Socket s) {
    if (!identical(l._socket, s) || l._closed) return;
    l._socket = null;
    s.destroy();
    l
      ..state = VcastSendState.retrying
      ..message = 'Connection lost, reconnecting…';
    notifyListeners();
    l._retry?.cancel();
    l._retry = Timer(const Duration(seconds: 1), () => _connect(l));
  }

  void _sendConfig(VcastSendLink l) {
    final v = _videoConfig, a = _audioConfig;
    if (v == null) return;
    l._add(vcastFrame(VcastFrameType.videoConfig, [1, ...v]));
    if (a != null) l._add(_audioConfigFrame(a));
    l._configSent = true;
  }

  static Uint8List _audioConfigFrame(Uint8List asc) {
    const rates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350];
    final idx = asc.length >= 2 ? ((asc[0] & 7) << 1) | (asc[1] >> 7) : 3;
    final rate = idx < rates.length ? rates[idx] : 48000;
    var ch = asc.length >= 2 ? (asc[1] >> 3) & 0xF : 2;
    if (ch == 0) ch = 2;
    final b = ByteData(6)
      ..setUint8(0, 1)
      ..setUint32(1, rate)
      ..setUint8(5, ch);
    return vcastFrame(VcastFrameType.audioConfig, [...b.buffer.asUint8List(), ...asc]);
  }

  void _keepAlive() {
    final now = DateTime.now();
    for (final l in links.values) {
      if (l.state != VcastSendState.sending) continue;
      if (now.difference(l._lastSent) > const Duration(milliseconds: 1500)) {
        l._add(vcastFrame(VcastFrameType.ping, const []));
      }
    }
  }

  /// Codec config and frames from the encoder.
  void push(EncodedPacket p) {
    if (p.isConfig) {
      if (p.isVideo) {
        final changed = _videoConfig == null || !listEquals(_videoConfig, p.data);
        _videoConfig = Uint8List.fromList(p.data);
        if (changed) {
          // Reconfigured (another size): config again, then a keyframe.
          for (final l in links.values) {
            if (l.state != VcastSendState.sending) continue;
            l._waitKey = true;
            _sendConfig(l);
          }
        }
      } else {
        _audioConfig = Uint8List.fromList(p.data);
        for (final l in links.values) {
          if (l.state == VcastSendState.sending && l._configSent) l._add(_audioConfigFrame(_audioConfig!));
        }
      }
      return;
    }
    if (links.isEmpty) return;
    final key = p.isVideo &&
        (p.isKeyframe || H264.splitAnnexB(p.data).any((n) => H264.nalType(n) == H264.nalIdr));
    Uint8List? frame;
    for (final l in links.values) {
      if (l.state != VcastSendState.sending) continue;
      if (!l._configSent) {
        _sendConfig(l);
        if (!l._configSent) continue;
      }
      if (l._waitKey) {
        if (!key) continue;
        l._waitKey = false;
      }
      if (l._busy) {
        // Too far behind: skip ahead to the next keyframe.
        l._waitKey = true;
        onWantKeyframe?.call();
        continue;
      }
      frame ??= vcastFrame(
          p.isVideo ? (key ? VcastFrameType.videoKeyframe : VcastFrameType.videoFrame) : VcastFrameType.audioFrame,
          p.data,
          ptsUs: p.ptsUs);
      l._add(frame);
    }
  }

  /// Gives the stored codec config when sending starts mid-stream.
  void primeConfig(EncodedPacket? video, EncodedPacket? audio) {
    if (video != null) push(video);
    if (audio != null) push(audio);
  }

  static String _friendly(Object e) {
    final s = '$e';
    if (s.contains('Refused:')) return s.substring(s.indexOf('Refused:'));
    if (s.contains('Connection refused')) {
      return 'Connection refused: is OBS open with a Vcast Screen Receiver source on Program or Preview?';
    }
    if (s.contains('timed out') || s.contains('TimeoutException')) {
      return 'No answer: check that OBS and this tablet are on the same Wi-Fi, and the PC firewall allows OBS.';
    }
    if (s.contains('No route') || s.contains('unreachable')) return 'Network unreachable: check the address and Wi-Fi.';
    return s.replaceFirst('SocketException: ', '');
  }

  @override
  void dispose() {
    for (final l in links.values) {
      _close(l, bye: true);
    }
    links.clear();
    _ping?.cancel();
    super.dispose();
  }
}
