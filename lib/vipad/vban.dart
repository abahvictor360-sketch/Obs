// VBAN: VB-Audio's network audio (Voicemeeter, VBAN Receptor, and the Vipad
// desktop app's Link › VBAN › Receive). Uncompressed 16-bit PCM over UDP:
// a 28-byte header, then at most 256 frames (1436 bytes) per packet.
// Spec: https://vb-audio.com/Voicemeeter/VBANProtocol_Specifications.pdf

import 'dart:io';
import 'dart:typed_data';

const kVbanPort = 6980;
const kVbanMaxPayload = 1436;
const _rates = [
  6000, 12000, 24000, 48000, 96000, 192000, 384000, 8000, 16000, 32000, 64000, 128000, //
  256000, 512000, 11025, 22050, 44100, 88200, 176400, 352800, 705600,
];

/// One VBAN audio packet from interleaved 16-bit [samples].
Uint8List vbanPacket({required String streamName, required int sampleRate, required int channels,
    required int frame, required Int16List samples}) {
  final sr = _rates.indexOf(sampleRate);
  if (sr < 0) throw ArgumentError('VBAN does not support $sampleRate Hz');
  final frames = samples.length ~/ channels;
  if (frames < 1 || frames > 256 || samples.length * 2 > kVbanMaxPayload) {
    throw ArgumentError('VBAN packets carry 1-256 frames, at most $kVbanMaxPayload bytes');
  }
  final b = ByteData(28 + samples.length * 2);
  for (var i = 0; i < 4; i++) {
    b.setUint8(i, 'VBAN'.codeUnitAt(i));
  }
  b
    ..setUint8(4, sr & 0x1F) // sub-protocol 0: audio
    ..setUint8(5, frames - 1)
    ..setUint8(6, channels - 1)
    ..setUint8(7, 0x01); // 16-bit PCM
  final name = streamName.codeUnits.where((c) => c < 128).take(16).toList();
  for (var i = 0; i < name.length; i++) {
    b.setUint8(8 + i, name[i]);
  }
  b.setUint32(24, frame & 0xFFFFFFFF, Endian.little);
  for (var i = 0; i < samples.length; i++) {
    b.setInt16(28 + i * 2, samples[i], Endian.little);
  }
  return b.buffer.asUint8List();
}

/// Sends the Program's sound as a VBAN stream to [host] (a computer, or a
/// broadcast address for every receiver on the network).
class VbanSender {
  VbanSender({required this.host, this.port = kVbanPort, this.streamName = 'OBSpad'});

  final String host;
  final int port;
  final String streamName;
  RawDatagramSocket? _sock;
  InternetAddress? _to;
  int _frame = 0;

  /// Packets sent (for the status line and tests).
  int packets = 0;

  Future<void> start() async {
    _to = (await InternetAddress.lookup(host, type: InternetAddressType.IPv4)).first;
    final s = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    s.broadcastEnabled = true;
    _sock = s;
  }

  /// Interleaved float PCM from the mixer.
  void send(Float32List pcm, int sampleRate, int channels) {
    final s = _sock, to = _to;
    if (s == null || to == null || channels < 1) return;
    final per = (kVbanMaxPayload ~/ 2 ~/ channels).clamp(1, 256);
    final frames = pcm.length ~/ channels;
    for (var off = 0; off < frames; off += per) {
      final n = (frames - off).clamp(0, per);
      final chunk = Int16List(n * channels);
      for (var i = 0; i < chunk.length; i++) {
        final v = pcm[off * channels + i];
        chunk[i] = (v >= 1 ? 32767 : v <= -1 ? -32768 : (v * 32767).round());
      }
      try {
        s.send(vbanPacket(streamName: streamName, sampleRate: sampleRate, channels: channels, frame: _frame++,
            samples: chunk), to, port);
        packets++;
      } catch (_) {
        // A full send buffer drops this packet, like any UDP audio.
      }
    }
  }

  void stop() {
    _sock?.close();
    _sock = null;
  }
}

/// One received VBAN audio packet.
class VbanAudio {
  const VbanAudio(this.streamName, this.sampleRate, this.channels, this.frame, this.samples);
  final String streamName;
  final int sampleRate, channels, frame;

  /// Interleaved float samples.
  final Float32List samples;
}

/// Decodes a VBAN audio packet (16/24-bit PCM or 32-bit float), or null for
/// anything else (text, serial, other codecs, not VBAN).
VbanAudio? parseVbanPacket(Uint8List p) {
  if (p.length < 28 || p[0] != 0x56 || p[1] != 0x42 || p[2] != 0x41 || p[3] != 0x4E) return null;
  if ((p[4] & 0xE0) != 0) return null; // not audio
  final srIndex = p[4] & 0x1F;
  if (srIndex >= _rates.length) return null;
  final frames = p[5] + 1, channels = p[6] + 1;
  if ((p[7] & 0xF0) != 0) return null; // compressed codecs
  final bytes = switch (p[7] & 0x07) { 0x01 => 2, 0x02 => 3, 0x04 => 4, _ => 0 };
  if (bytes == 0) return null;
  final n = frames * channels;
  if (p.length < 28 + n * bytes) return null;
  final b = ByteData.sublistView(p);
  final out = Float32List(n);
  for (var i = 0; i < n; i++) {
    final o = 28 + i * bytes;
    out[i] = switch (bytes) {
      2 => b.getInt16(o, Endian.little) / 32768,
      3 => (((p[o] | (p[o + 1] << 8) | (p[o + 2] << 16)) << 8).toSigned(32) >> 8) / 8388608,
      _ => b.getFloat32(o, Endian.little),
    };
  }
  var end = 8;
  while (end < 24 && p[end] != 0) {
    end++;
  }
  final name = String.fromCharCodes(p.sublist(8, end));
  return VbanAudio(name, _rates[srIndex], channels, b.getUint32(24, Endian.little), out);
}

/// Listens for VBAN streams (from the Vipad desktop app's "Send to VBAN",
/// Voicemeeter, VBAN Talkie...) and hands their sound out by stream name.
class VbanReceiver {
  VbanReceiver({this.port = kVbanPort});
  final int port;
  RawDatagramSocket? _sock;

  /// A packet arrived: its sound, and the sender's address.
  void Function(VbanAudio audio, String from)? onAudio;

  Future<void> start() async {
    final s = await RawDatagramSocket.bind(InternetAddress.anyIPv4, port, reuseAddress: true);
    _sock = s;
    s.listen((e) {
      if (e != RawSocketEvent.read) return;
      for (var dg = s.receive(); dg != null; dg = s.receive()) {
        final a = parseVbanPacket(dg.data);
        if (a != null) onAudio?.call(a, dg.address.address);
      }
    });
  }

  void stop() {
    _sock?.close();
    _sock = null;
  }
}
