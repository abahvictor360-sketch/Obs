// The Vcast sender protocol, version 1 (github.com/abahvictor360-sketch/Vcast,
// docs/protocol.md): how the Vcast Android app sends its screen to a
// "Vcast Screen Receiver". All integers are big-endian.
//
// Discovery: the sender broadcasts `VCAST?\n` to UDP 48689; each receiver
// answers `VCAST!\n{"name":..,"port":..,"version":1}`.
// Stream: TCP `VCAST/1\n` -> `VCAST/1 OK <name>\n`, then frames of
// type u8, length u32, pts i64 (microseconds), payload.

import 'dart:convert';
import 'dart:typed_data';

const kVcastDiscoveryPort = 48689;
const kVcastReceiverPort = 48690;
const kVcastMaxPayload = 16 * 1024 * 1024;

class VcastFrameType {
  static const hello = 0x01;
  static const videoConfig = 0x10;
  static const videoFrame = 0x11;
  static const videoKeyframe = 0x12;
  static const audioConfig = 0x20;
  static const audioFrame = 0x21;
  static const ping = 0x30;
  static const bye = 0x31;
}

final kVcastMagic = ascii.encode('VCAST/1\n');
final kVcastQuery = ascii.encode('VCAST?');

/// The answer to a sender's discovery broadcast, for one receiver.
Uint8List vcastDiscoveryReply(String name, int port) =>
    Uint8List.fromList(utf8.encode('VCAST!\n${jsonEncode({'name': name, 'port': port, 'version': 1})}'));

class VcastFrame {
  const VcastFrame(this.type, this.ptsUs, this.payload);
  final int type;
  final int ptsUs;
  final Uint8List payload;
}

/// Reads a Vcast TCP stream: first the 8-byte magic, then frames.
class VcastReader {
  final _buf = BytesBuilder(copy: false);
  Uint8List _pending = Uint8List(0);
  bool _handshake = false;

  /// True once the sender's `VCAST/1\n` has arrived.
  bool get handshakeDone => _handshake;

  /// Feeds received bytes; returns complete frames. Throws [FormatException]
  /// for anything that isn't the Vcast protocol.
  List<VcastFrame> add(List<int> data) {
    if (_pending.isNotEmpty) _buf.add(_pending);
    _buf.add(data);
    final bytes = _buf.takeBytes();
    var p = 0;
    final out = <VcastFrame>[];
    if (!_handshake) {
      if (bytes.length < 8) {
        _pending = Uint8List.fromList(bytes);
        return out;
      }
      for (var i = 0; i < 8; i++) {
        if (bytes[i] != kVcastMagic[i]) throw const FormatException('unsupported protocol');
      }
      _handshake = true;
      p = 8;
    }
    while (bytes.length - p >= 13) {
      final b = ByteData.sublistView(bytes, p);
      final type = b.getUint8(0);
      final length = b.getUint32(1);
      final pts = b.getInt64(5);
      if (length > kVcastMaxPayload) throw const FormatException('frame too large');
      if (bytes.length - p - 13 < length) break;
      out.add(VcastFrame(type, pts, Uint8List.fromList(Uint8List.sublistView(bytes, p + 13, p + 13 + length))));
      p += 13 + length;
    }
    _pending = Uint8List.fromList(Uint8List.sublistView(bytes, p));
    return out;
  }
}

/// The device name in a HELLO frame (`{"device":"Pixel 8",...}`).
String? vcastHelloDevice(Uint8List payload) {
  try {
    final j = jsonDecode(utf8.decode(payload));
    final d = j is Map ? j['device'] : null;
    return d is String && d.isNotEmpty ? (d.length > 64 ? d.substring(0, 64) : d) : null;
  } catch (_) {
    return null;
  }
}

/// Builds a frame (for tests and senders).
Uint8List vcastFrame(int type, List<int> payload, {int ptsUs = 0}) {
  final h = ByteData(13)
    ..setUint8(0, type)
    ..setUint32(1, payload.length)
    ..setInt64(5, ptsUs);
  return Uint8List.fromList([...h.buffer.asUint8List(), ...payload]);
}
