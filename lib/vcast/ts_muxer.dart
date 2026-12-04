// A small live MPEG-2 Transport Stream muxer for one H.264 and one AAC
// stream, like Vcast's ts-muxer: MPEG-TS over HTTP is what smart TVs (DLNA
// renderers), VLC, Kodi and most players handle best for live video.

import 'dart:typed_data';

class TsMuxer {
  static const packetSize = 188;
  static const _pmtPid = 0x1000;
  static const _videoPid = 0x100;
  static const _audioPid = 0x101;

  /// SPS + PPS in Annex-B form, put in front of every keyframe.
  Uint8List? videoHeaders;
  bool hasAudio = true;

  int _aacObject = 2, _aacFreqIndex = 3, _aacChannels = 2;
  int _ccPat = 0, _ccPmt = 0, _ccVideo = 0, _ccAudio = 0;

  /// The AAC AudioSpecificConfig (for the ADTS headers).
  void setAudioConfig(Uint8List asc) {
    if (asc.length < 2) return;
    _aacObject = asc[0] >> 3;
    _aacFreqIndex = ((asc[0] & 7) << 1) | (asc[1] >> 7);
    _aacChannels = (asc[1] >> 3) & 0xF;
  }

  /// One access unit in Annex-B form; times in 90 kHz units. Keyframes get
  /// the PAT/PMT and parameter sets in front so a player can start there.
  Uint8List video(Uint8List annexB, int pts, int pcr, {required bool keyframe}) {
    final out = BytesBuilder(copy: false);
    final es = BytesBuilder(copy: false)..add(const [0, 0, 0, 1, 9, 0xF0]); // access unit delimiter
    if (keyframe) {
      _psi(out);
      final h = videoHeaders;
      if (h != null && !_hasSps(annexB)) es.add(h);
    }
    es.add(annexB);
    _pes(out, _videoPid, 0xE0, es.takeBytes(), pts, keyframe: keyframe, pcr: pcr, video: true);
    return out.takeBytes();
  }

  /// One raw AAC frame (an ADTS header is added).
  Uint8List audio(Uint8List aac, int pts) {
    final len = aac.length + 7;
    final adts = Uint8List.fromList([
      0xFF, 0xF1, //
      ((_aacObject - 1) & 3) << 6 | (_aacFreqIndex & 0xF) << 2 | (_aacChannels >> 2 & 1),
      (_aacChannels & 3) << 6 | (len >> 11 & 3),
      len >> 3 & 0xFF,
      (len & 7) << 5 | 0x1F,
      0xFC,
    ]);
    final out = BytesBuilder(copy: false);
    _pes(out, _audioPid, 0xC0, Uint8List.fromList([...adts, ...aac]), pts, keyframe: false, video: false);
    return out.takeBytes();
  }

  static bool _hasSps(Uint8List b) {
    for (var i = 0; i + 4 < b.length && i < 64; i++) {
      if (b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 && (b[i + 3] & 0x1F) == 7) return true;
    }
    return false;
  }

  void _psi(BytesBuilder out) {
    // PAT: program 1 -> PMT.
    _section(out, 0, _ccPat++, [0x00, 0xB0, 0, 0x00, 0x01, 0xC1, 0x00, 0x00, 0x00, 0x01, 0xE0 | _pmtPid >> 8, _pmtPid & 0xFF]);
    final streams = <int>[
      0x1B, 0xE0 | _videoPid >> 8, _videoPid & 0xFF, 0xF0, 0x00, // H.264
      if (hasAudio) ...[0x0F, 0xE0 | _audioPid >> 8, _audioPid & 0xFF, 0xF0, 0x00], // AAC (ADTS)
    ];
    _section(out, _pmtPid, _ccPmt++, [
      0x02, 0xB0, 0, 0x00, 0x01, 0xC1, 0x00, 0x00, //
      0xE0 | _videoPid >> 8, _videoPid & 0xFF, // PCR PID
      0xF0, 0x00,
      ...streams,
    ]);
    _ccPat &= 0xF;
    _ccPmt &= 0xF;
  }

  void _section(BytesBuilder out, int pid, int cc, List<int> section) {
    final s = Uint8List.fromList([...section, 0, 0, 0, 0]);
    final length = s.length - 3;
    s[1] = 0xB0 | (length >> 8 & 0xF);
    s[2] = length & 0xFF;
    final crc = crc32Mpeg(Uint8List.sublistView(s, 0, s.length - 4));
    ByteData.sublistView(s).setUint32(s.length - 4, crc);
    final p = Uint8List(packetSize)..fillRange(0, packetSize, 0xFF);
    p[0] = 0x47;
    p[1] = 0x40 | (pid >> 8 & 0x1F);
    p[2] = pid & 0xFF;
    p[3] = 0x10 | (cc & 0xF);
    p[4] = 0; // pointer field
    p.setRange(5, 5 + s.length, s);
    out.add(p);
  }

  static void _ts33(List<int> o, int marker, int t) {
    o.addAll([
      marker << 4 | (t >> 29 & 0x0E) | 1,
      t >> 22 & 0xFF,
      (t >> 14 & 0xFE) | 1,
      t >> 7 & 0xFF,
      (t << 1 & 0xFE) | 1,
    ]);
  }

  void _pes(BytesBuilder out, int pid, int streamId, Uint8List es, int pts,
      {required bool keyframe, required bool video, int? pcr}) {
    final header = <int>[0, 0, 1, streamId];
    final pesLen = 3 + 5 + es.length;
    final len = video || pesLen > 0xFFFF ? 0 : pesLen;
    header.addAll([len >> 8, len & 0xFF, 0x80, 0x80, 5]);
    _ts33(header, 0x2, pts & 0x1FFFFFFFF);
    final data = Uint8List.fromList([...header, ...es]);

    var pos = 0;
    var first = true;
    while (pos < data.length) {
      final p = Uint8List(packetSize);
      p[0] = 0x47;
      p[1] = (first ? 0x40 : 0) | (pid >> 8 & 0x1F);
      p[2] = pid & 0xFF;
      final cc = pid == _videoPid ? _ccVideo++ : _ccAudio++;
      _ccVideo &= 0xF;
      _ccAudio &= 0xF;
      // Adaptation field: PCR + random access on the first packet of a
      // video frame, stuffing on the last packet.
      final af = <int>[];
      if (first && pcr != null) {
        final base = pcr & 0x1FFFFFFFF;
        af.addAll([
          (keyframe ? 0x40 : 0) | 0x10,
          base >> 25 & 0xFF,
          base >> 17 & 0xFF,
          base >> 9 & 0xFF,
          base >> 1 & 0xFF,
          (base & 1) << 7 | 0x7E,
          0,
        ]);
      }
      final remaining = data.length - pos;
      var room = packetSize - 4 - (af.isEmpty ? 0 : af.length + 1);
      if (remaining < room) {
        // Stuff so the payload ends exactly at the packet end.
        final stuff = room - remaining;
        if (af.isEmpty) {
          if (stuff == 1) {
            af.add(-1); // a length byte of 0
          } else {
            af.addAll([0x00, ...List.filled(stuff - 2, 0xFF)]);
          }
        } else {
          af.addAll(List.filled(stuff, 0xFF));
        }
        room = remaining;
      }
      var o = 4;
      if (af.isEmpty) {
        p[3] = 0x10 | cc;
      } else {
        p[3] = 0x30 | cc;
        if (af.length == 1 && af[0] == -1) {
          p[4] = 0;
          o = 5;
        } else {
          p[4] = af.length;
          p.setRange(5, 5 + af.length, af);
          o = 5 + af.length;
        }
      }
      p.setRange(o, o + room, data, pos);
      pos += room;
      first = false;
      out.add(p);
    }
  }
}

/// CRC-32/MPEG-2 (polynomial 0x04C11DB7, no reflection), as PSI sections use.
int crc32Mpeg(Uint8List data) {
  var crc = 0xFFFFFFFF;
  for (final b in data) {
    crc ^= b << 24;
    for (var i = 0; i < 8; i++) {
      crc = (crc & 0x80000000) != 0 ? ((crc << 1) ^ 0x04C11DB7) & 0xFFFFFFFF : (crc << 1) & 0xFFFFFFFF;
    }
  }
  return crc;
}
