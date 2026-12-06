import 'dart:typed_data';

/// Reads an endless WAV stream (IP Webcam's /audio.wav): the RIFF header,
/// then 16-bit PCM for as long as the phone sends it. Calls [onPcm] with
/// float samples (interleaved) in blocks of at least [blockFrames] frames.
class WavStreamReader {
  WavStreamReader(this.onPcm, {this.blockFrames = 1024});

  final void Function(Float32List pcm, int rate, int channels) onPcm;
  final int blockFrames;

  int rate = 0, channels = 0, bits = 0;
  bool get ready => _inData;

  final _head = BytesBuilder(copy: false);
  bool _inData = false;
  int _odd = -1; // a byte left over from the previous chunk
  final _block = <double>[];

  void add(List<int> chunk) {
    var data = chunk;
    if (!_inData) {
      _head.add(chunk);
      final h = _head.toBytes();
      final start = _parseHeader(h);
      if (start < 0) {
        if (h.length > 64 * 1024) throw const FormatException('not a WAV stream');
        return;
      }
      _head.clear();
      _inData = true;
      data = Uint8List.sublistView(h, start);
    }
    _samples(data);
  }

  /// Where the PCM starts, or -1 if the header isn't complete yet.
  int _parseHeader(Uint8List h) {
    if (h.length < 12) return -1;
    if (String.fromCharCodes(h.sublist(0, 4)) != 'RIFF' || String.fromCharCodes(h.sublist(8, 12)) != 'WAVE') {
      throw const FormatException('not a WAV stream');
    }
    final b = ByteData.sublistView(h);
    var p = 12;
    while (p + 8 <= h.length) {
      final id = String.fromCharCodes(h.sublist(p, p + 4));
      final size = b.getUint32(p + 4, Endian.little);
      if (id == 'fmt ') {
        if (p + 8 + 16 > h.length) return -1;
        final format = b.getUint16(p + 8, Endian.little);
        channels = b.getUint16(p + 10, Endian.little);
        rate = b.getUint32(p + 12, Endian.little);
        bits = b.getUint16(p + 22, Endian.little);
        if ((format != 1 && format != 0xFFFE) || bits != 16 || channels < 1 || channels > 2 || rate < 8000) {
          throw FormatException('unsupported WAV ($format, $bits-bit, $channels ch, $rate Hz)');
        }
      } else if (id == 'data') {
        if (rate == 0) throw const FormatException('WAV data before its format');
        return p + 8; // endless streams give a huge or zero size: ignore it
      }
      // Chunks are padded to an even size.
      p += 8 + size + (size & 1);
      if (size > 1 << 20) return -1;
    }
    return -1;
  }

  void _samples(List<int> data) {
    var i = 0;
    if (_odd >= 0 && data.isNotEmpty) {
      _push(_odd | (data[0] << 8));
      _odd = -1;
      i = 1;
    }
    for (; i + 1 < data.length; i += 2) {
      _push(data[i] | (data[i + 1] << 8));
    }
    if (i < data.length) _odd = data[i];
    if (_block.length >= blockFrames * channels) {
      final n = _block.length - _block.length % channels;
      onPcm(Float32List.fromList(_block.sublist(0, n)), rate, channels);
      _block.removeRange(0, n);
    }
  }

  void _push(int u16) => _block.add((u16 >= 0x8000 ? u16 - 0x10000 : u16) / 32768.0);
}
