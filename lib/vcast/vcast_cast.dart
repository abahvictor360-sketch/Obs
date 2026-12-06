// Casting the Program to TVs, like Vcast's "Cast Program to": find DLNA
// renderers (smart TVs, Vcast TV, Kodi) with SSDP, serve the Program as a
// live MPEG-TS over HTTP, and tell the TV to play it (AVTransport
// SetAVTransportURI + Play). VLC and other players can open the link too.

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'web_viewer.dart';

const _ssdpGroup = '239.255.255.250';
const _ssdpPort = 1900;
const kVcastStreamPath = '/stream.ts';
const kVcastStreamPort = 8090;
const _mime = 'video/mp2t';
const _dlnaFeatures = 'DLNA.ORG_OP=00;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000';

/// A TV (DLNA MediaRenderer with an AVTransport service).
class DlnaDevice {
  const DlnaDevice({
    required this.name,
    required this.location,
    required this.udn,
    required this.ip,
    required this.serviceType,
    required this.controlUrl,
    this.model = '',
    this.manufacturer = '',
  });

  final String name, location, udn, ip, serviceType, controlUrl, model, manufacturer;
}

String _xmlUnescape(String s) => s
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&apos;', "'")
    .replaceAllMapped(RegExp(r'&#(x?)([0-9a-fA-F]+);'),
        (m) => String.fromCharCode(int.parse(m[2]!, radix: m[1]!.isEmpty ? 10 : 16)))
    .replaceAll('&amp;', '&');

String xmlEscape(String s) => s
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&apos;');

/// Text of the first `<tag>` (any namespace prefix) in [xml] from [from].
(String, int)? xmlTag(String xml, String tag, [int from = 0]) {
  final m = RegExp('<([A-Za-z0-9_]+:)?$tag(\\s[^>]*)?(/>|>)', dotAll: true).firstMatch(xml.substring(from));
  if (m == null) return null;
  final start = from + m.end;
  if (m[3] == '/>') return ('', start);
  final close = '</${m[1] ?? ''}$tag>';
  final end = xml.indexOf(close, start);
  if (end < 0) return null;
  return (_xmlUnescape(xml.substring(start, end)).trim(), end + close.length);
}

/// Parses a device description into a [DlnaDevice], or null if it can't play.
DlnaDevice? parseDeviceDescription(String xml, String location) {
  final loc = Uri.parse(location);
  final base = xmlTag(xml, 'URLBase')?.$1;
  var pos = 0;
  String? serviceType, control;
  while (true) {
    final svc = xmlTag(xml, 'service', pos);
    if (svc == null) break;
    final type = xmlTag(svc.$1, 'serviceType')?.$1 ?? '';
    if (type.contains(':service:AVTransport:')) {
      serviceType = type;
      control = xmlTag(svc.$1, 'controlURL')?.$1;
      break;
    }
    pos = svc.$2;
  }
  if (serviceType == null || control == null || control.isEmpty) return null;
  final model = xmlTag(xml, 'modelName')?.$1 ?? '';
  final name = xmlTag(xml, 'friendlyName')?.$1 ?? '';
  return DlnaDevice(
    name: name.isNotEmpty ? name : (model.isNotEmpty ? model : loc.host),
    location: location,
    udn: (xmlTag(xml, 'UDN')?.$1 ?? '').isNotEmpty ? xmlTag(xml, 'UDN')!.$1 : location,
    ip: loc.host,
    serviceType: serviceType,
    controlUrl: Uri.parse(base?.isNotEmpty == true ? base! : location).resolve(control).toString(),
    model: model,
    manufacturer: xmlTag(xml, 'manufacturer')?.$1 ?? '',
  );
}

/// The `LOCATION` header of an SSDP answer.
String? ssdpLocation(String response) {
  final m = RegExp(r'^location:\s*(\S+)\s*$', caseSensitive: false, multiLine: true).firstMatch(response);
  return m?[1];
}

/// A minimal HTTP/1.x client (like Vcast's): TV web servers often answer
/// HTTP/1.0 with odd headers that dart:io's HttpClient rejects.
Future<(int, String)> tvHttp(String method, String url,
    {Map<String, String> headers = const {}, String body = '', Duration timeout = const Duration(seconds: 5)}) async {
  final u = Uri.parse(url);
  final socket = await Socket.connect(u.host, u.hasPort ? u.port : 80, timeout: timeout);
  try {
    final b = utf8.encode(body);
    final req = StringBuffer('$method ${u.path.isEmpty ? '/' : u.path}${u.hasQuery ? '?${u.query}' : ''} HTTP/1.1\r\n'
        'Host: ${u.host}:${u.hasPort ? u.port : 80}\r\nConnection: close\r\nUser-Agent: OBSpad Vcast/1.0\r\n');
    headers.forEach((k, v) => req.write('$k: $v\r\n'));
    if (method != 'GET') req.write('Content-Length: ${b.length}\r\n');
    req.write('\r\n');
    socket.add([...utf8.encode(req.toString()), ...b]);
    await socket.flush();
    final data = BytesBuilder(copy: false);
    await socket.timeout(timeout).forEach(data.add);
    final raw = data.takeBytes();
    var split = -1;
    for (var i = 0; i + 3 < raw.length; i++) {
      if (raw[i] == 13 && raw[i + 1] == 10 && raw[i + 2] == 13 && raw[i + 3] == 10) {
        split = i;
        break;
      }
    }
    if (split < 0) throw const HttpException('Bad answer from the TV');
    final head = latin1.decode(raw.sublist(0, split));
    final status = int.tryParse(head.split(' ').elementAtOrNull(1) ?? '') ?? 0;
    var content = raw.sublist(split + 4);
    if (RegExp(r'^transfer-encoding:\s*chunked', caseSensitive: false, multiLine: true).hasMatch(head)) {
      final out = BytesBuilder();
      var p = 0;
      while (p < content.length) {
        final eol = content.indexOf(13, p);
        if (eol < 0) break;
        final n = int.tryParse(latin1.decode(content.sublist(p, eol)).split(';').first.trim(), radix: 16) ?? 0;
        if (n == 0) break;
        out.add(content.sublist(eol + 2, (eol + 2 + n).clamp(0, content.length)));
        p = eol + 2 + n + 2;
      }
      content = out.takeBytes();
    }
    return (status, utf8.decode(content, allowMalformed: true));
  } finally {
    socket.destroy();
  }
}

class Dlna {
  Dlna();

  /// Searches the network (or one [ip]) for TVs for [timeout].
  Future<List<DlnaDevice>> discover({Duration timeout = const Duration(seconds: 3), String? ip}) async {
    final sockets = <RawDatagramSocket>[];
    if (ip == null) {
      try {
        for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
          for (final a in i.addresses) {
            if (a.isLoopback) continue;
            try {
              final s = await RawDatagramSocket.bind(a, 0);
              s.multicastHops = 4;
              try {
                s.setRawOption(RawSocketOption(
                    RawSocketOption.levelIPv4, RawSocketOption.IPv4MulticastInterface, Uint8List.fromList(a.rawAddress)));
              } catch (_) {}
              sockets.add(s);
            } catch (_) {}
          }
        }
      } catch (_) {}
    }
    if (sockets.isEmpty) sockets.add(await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0));
    final target = InternetAddress(ip ?? _ssdpGroup);
    final mx = (timeout.inSeconds - 1).clamp(1, 3);
    final locations = <String>{};
    void search() {
      for (final st in const ['urn:schemas-upnp-org:device:MediaRenderer:1', 'urn:schemas-upnp-org:service:AVTransport:1']) {
        final msg = ascii.encode('M-SEARCH * HTTP/1.1\r\nHOST: ${target.address}:$_ssdpPort\r\n'
            'MAN: "ssdp:discover"\r\nMX: $mx\r\nST: $st\r\n'
            'USER-AGENT: OBSpad/1.0 UPnP/1.1 DLNADOC/1.50 Vcast/1.0\r\n\r\n');
        for (final s in sockets) {
          try {
            s.send(msg, target, _ssdpPort);
          } catch (_) {}
        }
      }
    }

    for (final s in sockets) {
      s.listen((e) {
        if (e != RawSocketEvent.read) return;
        while (true) {
          final dg = s.receive();
          if (dg == null) break;
          final loc = ssdpLocation(utf8.decode(dg.data, allowMalformed: true));
          if (loc != null) locations.add(loc);
        }
      });
    }
    search();
    // UDP is lossy, especially on Wi-Fi: search twice.
    await Future<void>.delayed(const Duration(milliseconds: 700));
    search();
    await Future<void>.delayed(timeout - const Duration(milliseconds: 700));
    for (final s in sockets) {
      s.close();
    }
    final found = await Future.wait(locations.map((l) => describe(l).catchError((_) => null)));
    final seen = <String>{};
    final out = [
      for (final d in found)
        if (d != null && seen.add(d.udn)) d,
    ]..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return out;
  }

  Future<DlnaDevice?> describe(String location) async {
    final (status, body) = await tvHttp('GET', location, timeout: const Duration(seconds: 3));
    return status == 200 ? parseDeviceDescription(body, location) : null;
  }

  Future<void> _soap(DlnaDevice d, String action, String args) async {
    final body = '<?xml version="1.0" encoding="utf-8"?>\r\n'
        '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
        's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><u:$action xmlns:u="${d.serviceType}">'
        '$args</u:$action></s:Body></s:Envelope>';
    final (status, text) = await tvHttp('POST', d.controlUrl, body: body, headers: {
      'Content-Type': 'text/xml; charset="utf-8"',
      'SOAPAction': '"${d.serviceType}#$action"',
    });
    if (status != 200) {
      final code = xmlTag(text, 'errorCode')?.$1;
      final desc = xmlTag(text, 'errorDescription')?.$1;
      throw HttpException('${d.name} refused $action (HTTP $status'
          '${code != null ? ', error $code' : ''}${desc != null ? ': $desc' : ''})');
    }
  }

  /// Tells [d] to play [url].
  Future<void> play(DlnaDevice d, String url, {String title = 'OBSpad'}) async {
    final didl = '<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" '
        'xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">'
        '<item id="vcast-live" parentID="0" restricted="1"><dc:title>${xmlEscape(title)}</dc:title>'
        '<upnp:class>object.item.videoItem</upnp:class>'
        '<res protocolInfo="http-get:*:$_mime:$_dlnaFeatures">${xmlEscape(url)}</res></item></DIDL-Lite>';
    final setUri = '<InstanceID>0</InstanceID><CurrentURI>${xmlEscape(url)}</CurrentURI>'
        '<CurrentURIMetaData>${xmlEscape(didl)}</CurrentURIMetaData>';
    try {
      await _soap(d, 'SetAVTransportURI', setUri);
    } catch (_) {
      // Some TVs refuse a new URI while something plays: stop and retry once.
      await stop(d).catchError((_) {});
      await _soap(d, 'SetAVTransportURI', setUri);
    }
    try {
      await _soap(d, 'Play', '<InstanceID>0</InstanceID><Speed>1</Speed>');
    } catch (_) {
      // A few renderers start on their own and reject Play while switching.
    }
  }

  Future<void> stop(DlnaDevice d) => _soap(d, 'Stop', '<InstanceID>0</InstanceID>');
}

/// What a viewer receives: MPEG-TS (TVs, VLC), fragmented MP4 (web
/// browsers) or motion JPEG (browsers without Media Source Extensions).
enum VcastViewerKind { ts, mp4, mjpeg }

class _Viewer {
  _Viewer(this.socket, this.peer, [this.kind = VcastViewerKind.ts]) {
    socket.setOption(SocketOption.tcpNoDelay, true);
    // A small send buffer, so a slow TV backs up here, where we can see it and
    // skip ahead, instead of seconds of video piling up in the network stack.
    try {
      final soSndBuf = Platform.isIOS || Platform.isMacOS ? 0x1001 : 7;
      socket.setRawOption(RawSocketOption.fromInt(RawSocketOption.levelSocket, soSndBuf, kSendBufferBytes));
    } catch (_) {}
    done = _closed.future;
  }

  /// About a quarter second of Full HD video.
  static const kSendBufferBytes = 256 * 1024;

  /// A viewer this far behind live skips to the next keyframe.
  static const kMaxLag = Duration(milliseconds: 400);

  final Socket socket;
  final String peer;
  final VcastViewerKind kind;
  final _queue = Queue<(Uint8List, DateTime)>();
  final _closed = Completer<void>();
  late final Future<void> done;
  bool _writing = false;
  bool _dead = false;

  /// Waiting for a keyframe to start (or to skip ahead after falling behind).
  bool waitKey = true;

  /// Bytes waiting to be sent (for tests).
  int get queuedBytes => _queue.fold(0, (n, e) => n + e.$1.length);

  /// The oldest unsent data is older than [kMaxLag]: drop it all.
  bool get busy {
    if (_queue.isEmpty) return false;
    if (DateTime.now().difference(_queue.first.$2) <= kMaxLag) return false;
    _queue.clear();
    return true;
  }

  void add(Uint8List b) {
    if (_dead) return;
    _queue.add((b, DateTime.now()));
    if (!_writing) _pump();
  }

  Future<void> _pump() async {
    _writing = true;
    try {
      while (_queue.isNotEmpty && !_dead) {
        socket.add(_queue.removeFirst().$1);
        await socket.flush();
      }
    } catch (_) {
      _end();
    }
    _writing = false;
  }

  void _end() {
    _dead = true;
    _queue.clear();
    if (!_closed.isCompleted) _closed.complete();
  }

  void close() {
    _end();
    socket.destroy();
  }
}

/// Serves the live MPEG-TS to TVs and players: `/stream.ts`, a `/vcast.m3u`
/// playlist and a small page with the link. Each viewer starts at a
/// keyframe; one that falls behind skips ahead instead of slowing others.
class VcastStreamServer {
  HttpServer? _server;
  final _viewers = <_Viewer>[];
  int port = 0;
  String title = 'OBSpad';

  /// A viewer connected (ask the encoder for a keyframe) or the count changed.
  void Function(int viewers)? onViewers;

  int get viewers => _viewers.length;

  /// Viewers of each kind (TVs and VLC; web browsers; motion JPEG).
  int viewersOf(VcastViewerKind k) => _viewers.where((v) => v.kind == k).length;

  /// Addresses of the TVs / players pulling the MPEG-TS right now.
  Set<String> get tsPeers => {for (final v in _viewers) if (v.kind == VcastViewerKind.ts) v.peer};

  /// The fragmented MP4 init segment and its codecs, once the encoder has
  /// sent its config (null until then).
  Uint8List? Function()? mp4Init;
  String Function()? mp4Codecs;
  DateTime _lastJpeg = DateTime.fromMillisecondsSinceEpoch(0);

  /// Motion JPEG frames at most this often (Wi-Fi friendly).
  static const kJpegInterval = Duration(milliseconds: 66);

  /// Bytes waiting to go out to all viewers (stays under ~0.4 s of video).
  int get queuedBytes => _viewers.fold(0, (n, v) => n + v.queuedBytes);
  bool get running => _server != null;

  Future<int> start({int port = kVcastStreamPort}) async {
    if (_server != null) return this.port;
    Object? last;
    // Like Vcast: if the port is busy, try the next 9.
    for (var i = 0; i < 10; i++) {
      try {
        _server = await HttpServer.bind(InternetAddress.anyIPv4, port + i, shared: true);
        break;
      } catch (e) {
        last = e;
      }
    }
    final server = _server;
    if (server == null) throw last ?? const SocketException('No free port');
    server.autoCompress = false;
    server.listen((req) {
      _handle(req).then((_) {}, onError: (Object e, StackTrace s) {});
    });
    this.port = server.port;
    return this.port;
  }

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    final path = req.uri.path;
    final head = req.method == 'HEAD';
    if (req.method != 'GET' && !head) {
      res.statusCode = HttpStatus.methodNotAllowed;
      await res.close();
      return;
    }
    final host = req.headers.host ?? req.requestedUri.host;
    final url = 'http://$host:$port$kVcastStreamPath';
    if (path == kVcastStreamPath || path == '/live.ts' || path == '/vcast.ts') {
      if (head) {
        res.headers
          ..contentType = ContentType('video', 'mp2t')
          ..set('transferMode.dlna.org', 'Streaming');
        await res.close();
        return;
      }
      // Raw headers: dart:io would announce chunked encoding, but the TS
      // goes straight onto the socket until the player hangs up.
      final features = req.headers.value('getcontentFeatures.dlna.org') != null
          ? 'contentFeatures.dlna.org: http-get:*:$_mime:$_dlnaFeatures\r\n'
          : '';
      final socket = await res.detachSocket(writeHeaders: false);
      socket.add(ascii.encode('HTTP/1.1 200 OK\r\n'
          'Server: OBSpad Vcast\r\n'
          'Content-Type: $_mime\r\n'
          'Cache-Control: no-cache, no-store\r\n'
          'Pragma: no-cache\r\n'
          'Accept-Ranges: none\r\n'
          'transferMode.dlna.org: Streaming\r\n'
          '$features'
          'Connection: close\r\n\r\n'));
      _addViewer(socket, req, VcastViewerKind.ts);
    } else if (path == '/live.mp4') {
      final init = mp4Init?.call();
      if (init == null) {
        // The encoder is still starting: the page retries.
        res.statusCode = HttpStatus.serviceUnavailable;
        res.headers.set('Retry-After', '1');
        await res.close();
        return;
      }
      final socket = await res.detachSocket(writeHeaders: false);
      socket.add(ascii.encode('HTTP/1.1 200 OK\r\n'
          'Server: OBSpad Vcast\r\n'
          'Content-Type: video/mp4\r\n'
          'X-Codecs: ${mp4Codecs?.call() ?? ''}\r\n'
          'Cache-Control: no-cache, no-store\r\n'
          'Connection: close\r\n\r\n'));
      _addViewer(socket, req, VcastViewerKind.mp4).add(init);
    } else if (path == '/live.mjpg') {
      final socket = await res.detachSocket(writeHeaders: false);
      socket.add(ascii.encode('HTTP/1.1 200 OK\r\n'
          'Server: OBSpad Vcast\r\n'
          'Content-Type: multipart/x-mixed-replace; boundary=vcastframe\r\n'
          'Cache-Control: no-cache, no-store\r\n'
          'Connection: close\r\n\r\n'));
      _addViewer(socket, req, VcastViewerKind.mjpeg).waitKey = false;
    } else if (path == '/vcast.m3u' || path == '/vcast.m3u8') {
      res.headers.contentType = ContentType('audio', 'x-mpegurl');
      if (!head) res.write('#EXTM3U\n#EXTINF:-1,$title (Vcast)\n$url\n');
      await res.close();
    } else if (path == '/' || path == '/index.html' || path == '/watch') {
      res.headers
        ..contentType = ContentType.html
        ..set('Cache-Control', 'no-cache');
      if (!head) res.write(vcastViewerPage(title, url));
      await res.close();
    } else {
      res.statusCode = HttpStatus.notFound;
      await res.close();
    }
  }

  _Viewer _addViewer(Socket socket, HttpRequest req, VcastViewerKind kind) {
    final v = _Viewer(socket, req.connectionInfo?.remoteAddress.address ?? '', kind);
    _viewers.add(v);
    onViewers?.call(_viewers.length);
    socket.listen((_) {}, onError: (_) => _drop(v), onDone: () => _drop(v), cancelOnError: true);
    v.done.whenComplete(() => _drop(v));
    return v;
  }

  void _drop(_Viewer v) {
    if (!_viewers.remove(v)) return;
    v.close();
    onViewers?.call(_viewers.length);
  }

  /// Sends a muxed access unit to every TV / player (MPEG-TS).
  void send(Uint8List ts, {required bool keyframe, required bool video}) =>
      _send(VcastViewerKind.ts, ts, keyframe: keyframe, video: video);

  /// Sends a fragmented MP4 fragment to every web browser.
  void sendMp4(Uint8List fragment, {required bool keyframe, required bool video}) =>
      _send(VcastViewerKind.mp4, fragment, keyframe: keyframe, video: video);

  /// Sends a JPEG picture to browsers on motion JPEG (at most ~15 a second).
  void sendJpeg(Uint8List jpeg) {
    final now = DateTime.now();
    if (now.difference(_lastJpeg) < kJpegInterval) return;
    _lastJpeg = now;
    final part = BytesBuilder(copy: false)
      ..add(ascii.encode('--vcastframe\r\nContent-Type: image/jpeg\r\nContent-Length: ${jpeg.length}\r\n\r\n'))
      ..add(jpeg)
      ..add(const [13, 10]);
    final bytes = part.takeBytes();
    for (final v in List.of(_viewers)) {
      if (v.kind != VcastViewerKind.mjpeg) continue;
      // Behind: this picture is skipped (the next one replaces it anyway).
      if (v.busy) continue;
      v.add(bytes);
    }
  }

  /// The browsers' init segment changed (new picture size): reconnect them.
  void resetMp4() {
    for (final v in List.of(_viewers)) {
      if (v.kind == VcastViewerKind.mp4) _drop(v);
    }
  }

  void _send(VcastViewerKind kind, Uint8List data, {required bool keyframe, required bool video}) {
    for (final v in List.of(_viewers)) {
      if (v.kind != kind) continue;
      if (v.waitKey) {
        if (!(video && keyframe)) continue;
        v.waitKey = false;
      }
      if (v.busy) {
        // Too far behind: skip ahead to the next keyframe.
        v.waitKey = true;
        continue;
      }
      v.add(data);
    }
  }

  Future<void> stop() async {
    for (final v in List.of(_viewers)) {
      v.close();
    }
    _viewers.clear();
    await _server?.close(force: true);
    _server = null;
    onViewers?.call(0);
  }
}

/// This device's IPv4 addresses on its networks (for the stream URL).
Future<List<String>> localIpv4Addresses() async {
  try {
    return [
      for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4))
        for (final a in i.addresses)
          if (!a.isLoopback) a.address,
    ];
  } catch (_) {
    return const [];
  }
}

/// The address a TV at [tvIp] can reach this device on: the local address on
/// the same subnet, else the first one.
String pickLocalAddress(List<String> mine, String tvIp) {
  if (mine.isEmpty) return '127.0.0.1';
  final t = tvIp.split('.');
  for (final m in mine) {
    final p = m.split('.');
    if (p.length == 4 && t.length == 4 && p[0] == t[0] && p[1] == t[1] && p[2] == t[2]) return m;
  }
  return mine.first;
}
