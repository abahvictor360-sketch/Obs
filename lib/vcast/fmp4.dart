// Fragmented MP4 (ISO BMFF) for web browsers: an init segment (ftyp + moov)
// and one moof + mdat fragment per frame, which Media Source Extensions in
// any modern browser can play as it arrives. H.264 video + AAC audio.

import 'dart:typed_data';

import '../live/mpegts.dart' show H264Packer;

const _videoTrack = 1, _audioTrack = 2;
const _videoTimescale = 90000;

class Fmp4Muxer {
  Uint8List? _sps, _pps, _asc;
  int _sampleRate = 48000, _channels = 2;
  int _width = 0, _height = 0;
  int _seq = 0;
  int _lastVideoPts = -1;
  int _videoDuration = 3000;

  /// Bumped whenever the init segment changes (new size or codec settings).
  int initVersion = 0;
  Uint8List? _init;

  bool get ready => _sps != null && _pps != null;
  bool get hasAudio => _asc != null;
  int get width => _width;
  int get height => _height;

  /// The MSE codecs string, e.g. `avc1.640028,mp4a.40.2`.
  String get codecs {
    final s = _sps!;
    String h(int b) => b.toRadixString(16).padLeft(2, '0');
    return 'avc1.${h(s[1])}${h(s[2])}${h(s[3])}${hasAudio ? ',mp4a.40.2' : ''}';
  }

  /// SPS/PPS from the encoder's video config (Annex B).
  void setVideoConfig(Uint8List annexB) {
    Uint8List? sps, pps;
    for (final n in H264Packer.nalUnits(annexB)) {
      final t = n[0] & 0x1F;
      if (t == 7) sps = Uint8List.fromList(n);
      if (t == 8) pps = Uint8List.fromList(n);
    }
    if (sps == null || pps == null) return;
    if (_sps != null && _eq(_sps!, sps) && _eq(_pps!, pps)) return;
    _sps = sps;
    _pps = pps;
    final size = spsSize(sps);
    _width = size.$1;
    _height = size.$2;
    _changed();
  }

  /// AAC AudioSpecificConfig.
  void setAudioConfig(Uint8List asc) {
    if (asc.length < 2) return;
    if (_asc != null && _eq(_asc!, asc)) return;
    _asc = Uint8List.fromList(asc);
    const rates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350];
    final idx = ((asc[0] & 0x07) << 1) | (asc[1] >> 7);
    _sampleRate = idx < rates.length ? rates[idx] : 48000;
    _channels = (asc[1] >> 3) & 0x0F;
    if (_channels == 0) _channels = 2;
    _changed();
  }

  void _changed() {
    _init = null;
    initVersion++;
  }

  /// ftyp + moov, sent first to every browser.
  Uint8List initSegment() => _init ??= _buildInit();

  /// One video frame (Annex B, as the encoder makes it) at [pts90k].
  Uint8List video(Uint8List annexB, int pts90k, {required bool keyframe}) {
    if (_lastVideoPts >= 0) {
      final d = pts90k - _lastVideoPts;
      if (d > 0 && d < 90000) _videoDuration = d;
    }
    _lastVideoPts = pts90k;
    // Length-prefixed NAL units, without parameter sets / delimiters (they live in avcC).
    final b = BytesBuilder(copy: false);
    for (final n in H264Packer.nalUnits(annexB)) {
      final t = n[0] & 0x1F;
      if (t == 7 || t == 8 || t == 9) continue;
      b.add(_u32(n.length));
      b.add(n);
    }
    return _fragment(_videoTrack, pts90k, _videoDuration, b.takeBytes(),
        keyframe ? 0x02000000 : 0x01010000);
  }

  /// One raw AAC frame at [ptsUs] (microseconds).
  Uint8List audio(Uint8List aac, int ptsUs) =>
      _fragment(_audioTrack, ptsUs * _sampleRate ~/ 1000000, 1024, aac, 0x02000000);

  Uint8List _fragment(int track, int decodeTime, int duration, Uint8List data, int flags) {
    _seq++;
    const trunFlags = 0x000001 | 0x000100 | 0x000200 | 0x000400; // offset, duration, size, flags
    Uint8List trun(int offset) => _full('trun', 0, trunFlags, [
          ..._u32(1),
          ..._u32(offset),
          ..._u32(duration),
          ..._u32(data.length),
          ..._u32(flags),
        ]);
    Uint8List moof(int offset) => _box('moof', [
          _full('mfhd', 0, 0, _u32(_seq)),
          _box('traf', [
            _full('tfhd', 0, 0x020000, _u32(track)), // default-base-is-moof
            _full('tfdt', 1, 0, _u64(decodeTime < 0 ? 0 : decodeTime)),
            trun(offset),
          ]),
        ]);
    final size = moof(0).length;
    final b = BytesBuilder(copy: false)
      ..add(moof(size + 8))
      ..add(_u32(data.length + 8))
      ..add(_ascii('mdat'))
      ..add(data);
    return b.takeBytes();
  }

  Uint8List _buildInit() {
    final ftyp = _box('ftyp', [_ascii('isom'), _u32(512), _ascii('isom'), _ascii('iso5'), _ascii('avc1'), _ascii('mp41')]);
    final traks = [_videoTrak(), if (hasAudio) _audioTrak()];
    final moov = _box('moov', [
      _mvhd(),
      ...traks,
      _box('mvex', [
        _trex(_videoTrack),
        if (hasAudio) _trex(_audioTrack),
      ]),
    ]);
    return Uint8List.fromList([...ftyp, ...moov]);
  }

  Uint8List _mvhd() => _full('mvhd', 0, 0, [
        ..._u32(0), ..._u32(0), // created, modified
        ..._u32(1000), ..._u32(0), // timescale, duration
        ..._u32(0x00010000), ..._u16(0x0100), ..._u16(0), ..._u32(0), ..._u32(0),
        ..._matrix,
        ...List.filled(24, 0),
        ..._u32(_audioTrack + 1), // next track id
      ]);

  Uint8List _tkhd(int id, {required bool video}) => _full('tkhd', 0, 7, [
        ..._u32(0), ..._u32(0), ..._u32(id), ..._u32(0), ..._u32(0), // times, id, reserved, duration
        ..._u32(0), ..._u32(0), ..._u16(0), ..._u16(0), // reserved, layer, group
        ..._u16(video ? 0 : 0x0100), ..._u16(0), // volume
        ..._matrix,
        ..._u32(video ? _width << 16 : 0),
        ..._u32(video ? _height << 16 : 0),
      ]);

  Uint8List _mdhd(int timescale) => _full('mdhd', 0, 0, [
        ..._u32(0), ..._u32(0), ..._u32(timescale), ..._u32(0),
        ..._u16(0x55C4), ..._u16(0), // language "und"
      ]);

  Uint8List _hdlr(String type, String name) => _full('hdlr', 0, 0, [
        ..._u32(0), ..._ascii(type), ..._u32(0), ..._u32(0), ..._u32(0), ..._ascii(name), 0,
      ]);

  Uint8List _dinf() => _box('dinf', [
        _full('dref', 0, 0, [..._u32(1), ..._full('url ', 0, 1, const [])])
      ]);

  Uint8List _emptyTables(Uint8List stsd) => _box('stbl', [
        stsd,
        _full('stts', 0, 0, _u32(0)),
        _full('stsc', 0, 0, _u32(0)),
        _full('stsz', 0, 0, [..._u32(0), ..._u32(0)]),
        _full('stco', 0, 0, _u32(0)),
      ]);

  Uint8List _videoTrak() {
    final avc1 = _box('avc1', [
      List.filled(6, 0), _u16(1), // reserved, data reference index
      List.filled(16, 0),
      _u16(_width), _u16(_height),
      _u32(0x00480000), _u32(0x00480000), _u32(0), _u16(1), // 72 dpi, frame count
      List.filled(32, 0), // compressor name
      _u16(0x0018), _u16(0xFFFF),
      _box('avcC', [H264Packer.avcC(_sps!, _pps!)]),
    ]);
    return _box('trak', [
      _tkhd(_videoTrack, video: true),
      _box('mdia', [
        _mdhd(_videoTimescale),
        _hdlr('vide', 'Video'),
        _box('minf', [
          _full('vmhd', 0, 1, List.filled(8, 0)),
          _dinf(),
          _emptyTables(_full('stsd', 0, 0, [..._u32(1), ...avc1])),
        ]),
      ]),
    ]);
  }

  Uint8List _audioTrak() {
    final asc = _asc!;
    // ES_Descriptor > DecoderConfigDescriptor > DecoderSpecificInfo (the ASC).
    final dsi = [0x05, asc.length, ...asc];
    final dcd = [0x04, 13 + dsi.length, 0x40, 0x15, 0, 0, 0, ..._u32(0), ..._u32(0), ...dsi];
    final es = [0x03, 3 + dcd.length + 3, 0, 0, 0, ...dcd, 0x06, 1, 0x02];
    final mp4a = _box('mp4a', [
      List.filled(6, 0), _u16(1),
      _u32(0), _u32(0), _u16(_channels), _u16(16), _u16(0), _u16(0),
      _u32(_sampleRate << 16),
      _full('esds', 0, 0, es),
    ]);
    return _box('trak', [
      _tkhd(_audioTrack, video: false),
      _box('mdia', [
        _mdhd(_sampleRate),
        _hdlr('soun', 'Sound'),
        _box('minf', [
          _full('smhd', 0, 0, List.filled(4, 0)),
          _dinf(),
          _emptyTables(_full('stsd', 0, 0, [..._u32(1), ...mp4a])),
        ]),
      ]),
    ]);
  }

  Uint8List _trex(int id) => _full('trex', 0, 0, [..._u32(id), ..._u32(1), ..._u32(0), ..._u32(0), ..._u32(0)]);

  static final _matrix = [
    ..._u32(0x00010000), ..._u32(0), ..._u32(0), //
    ..._u32(0), ..._u32(0x00010000), ..._u32(0),
    ..._u32(0), ..._u32(0), ..._u32(0x40000000),
  ];

  /// Width and height from an SPS (without its emulation-prevention bytes).
  static (int, int) spsSize(Uint8List sps) {
    final rbsp = <int>[];
    for (var i = 1; i < sps.length; i++) {
      if (i >= 3 && sps[i] == 3 && sps[i - 1] == 0 && sps[i - 2] == 0) continue;
      rbsp.add(sps[i]);
    }
    final r = _Bits(rbsp);
    final profile = r.bits(8);
    r.bits(16); // constraints, level
    r.ue(); // sps id
    var chroma = 1;
    if (const [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile)) {
      chroma = r.ue();
      if (chroma == 3) r.bits(1);
      r.ue();
      r.ue();
      r.bits(1);
      if (r.bits(1) == 1) {
        for (var i = 0; i < (chroma != 3 ? 8 : 12); i++) {
          if (r.bits(1) == 1) {
            var last = 8, next = 8;
            for (var j = 0; j < (i < 6 ? 16 : 64); j++) {
              if (next != 0) next = (last + r.se() + 256) % 256;
              last = next == 0 ? last : next;
            }
          }
        }
      }
    }
    r.ue(); // log2 max frame num
    final pocType = r.ue();
    if (pocType == 0) {
      r.ue();
    } else if (pocType == 1) {
      r.bits(1);
      r.se();
      r.se();
      final n = r.ue();
      for (var i = 0; i < n; i++) {
        r.se();
      }
    }
    r.ue(); // max ref frames
    r.bits(1);
    final wMbs = r.ue() + 1, hMapUnits = r.ue() + 1;
    final frameMbsOnly = r.bits(1);
    if (frameMbsOnly == 0) r.bits(1);
    r.bits(1);
    var w = wMbs * 16, h = (2 - frameMbsOnly) * hMapUnits * 16;
    if (r.bits(1) == 1) {
      final cl = r.ue(), cr = r.ue(), ct = r.ue(), cb = r.ue();
      final cx = chroma == 0 ? 1 : 2, cy = (chroma == 1 ? 2 : 1) * (2 - frameMbsOnly);
      w -= (cl + cr) * cx;
      h -= (ct + cb) * cy;
    }
    return (w, h);
  }

  static bool _eq(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

class _Bits {
  _Bits(this.b);
  final List<int> b;
  int p = 0;
  int bits(int n) {
    var v = 0;
    for (var i = 0; i < n; i++) {
      final byte = p >> 3;
      final bit = byte < b.length ? (b[byte] >> (7 - (p & 7))) & 1 : 0;
      v = (v << 1) | bit;
      p++;
    }
    return v;
  }

  int ue() {
    var zeros = 0;
    while (bits(1) == 0 && zeros < 32) {
      zeros++;
    }
    return (1 << zeros) - 1 + bits(zeros);
  }

  int se() {
    final v = ue();
    return v.isOdd ? (v + 1) ~/ 2 : -(v ~/ 2);
  }
}

List<int> _u16(int v) => [(v >> 8) & 0xFF, v & 0xFF];
List<int> _u32(int v) => [(v >> 24) & 0xFF, (v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF];
List<int> _u64(int v) => [..._u32(v ~/ 0x100000000), ..._u32(v & 0xFFFFFFFF)];
List<int> _ascii(String s) => s.codeUnits;

Uint8List _box(String type, List<List<int>> parts) {
  final size = 8 + parts.fold<int>(0, (n, p) => n + p.length);
  final b = BytesBuilder(copy: false)
    ..add(_u32(size))
    ..add(_ascii(type));
  for (final p in parts) {
    b.add(p);
  }
  return b.takeBytes();
}

Uint8List _full(String type, int version, int flags, List<int> body) =>
    _box(type, [
      [version, (flags >> 16) & 0xFF, (flags >> 8) & 0xFF, flags & 0xFF],
      body
    ]);
