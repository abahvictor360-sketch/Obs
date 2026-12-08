import 'dart:convert';
import 'dart:typed_data';

import '../core/models.dart';
import '../core/studio_controller.dart';
import '../ndi/ndi_input_service.dart';
import '../network_video/network_video_service.dart';
import '../output/output_engine.dart';
import '../teleport/teleport_input.dart';
import '../vcast/vcast_receiver.dart';
import '../vipad/network_mic.dart';
import 'rtmp_input_service.dart';

/// Video and sound arriving over the network: NDI® Sources and phones or
/// encoders streaming RTMP to the tablet.
class LiveInputs {
  LiveInputs(
      {NdiInputService? ndi,
      RtmpInputService? rtmp,
      TeleportInputService? teleport,
      VcastReceiverService? vcast,
      NetworkMicService? networkMic})
      : networkMic = networkMic ?? NetworkMicService(),
        ndi = ndi ?? NdiInputService(),
        rtmp = rtmp ?? RtmpInputService(decoder: _sharedDecoder),
        teleport = teleport ?? TeleportInputService(),
        vcast = vcast ?? VcastReceiverService(decoder: rtmp?.decoder ?? _sharedDecoder);

  /// One native decoder plugin serves Phone / Encoder and Vcast sources.
  static final StreamInDecoder _sharedDecoder = MethodChannelStreamIn();
  final VcastReceiverService vcast;

  /// Microphones on other devices (Vipad Link, VBAN).
  final NetworkMicService networkMic;

  final NdiInputService ndi;
  final RtmpInputService rtmp;
  final TeleportInputService teleport;

  void dispose() {
    ndi.dispose();
    rtmp.dispose();
    teleport.dispose();
    vcast.dispose();
    networkMic.dispose();
  }
}

/// Connects the network sources that are on Program or Preview, and puts
/// the sound of those on Program into the stream mix (with each source's
/// fader, mute, Gain filters and audio sync offset).
class LiveInputsTracker {
  LiveInputsTracker(this.studio, this.inputs, {this.output, this.networkVideo}) {
    inputs.ndi.onAudio = _onNdiAudio;
    inputs.networkMic.onAudio = _onNdiAudio;
    // IP Webcam's sound (Network Video), like an NDI source's.
    networkVideo?.onAudio = _onNdiAudio;
    inputs.teleport.onAudio = _onNdiAudio;
    inputs.teleport.onDiscovery = (on) => _multicast(teleport: on);
    inputs.vcast.onDiscovery = (on) => _multicast(vcast: on);
    studio.addListener(_sync);
    _sync();
  }

  final StudioController studio;
  final LiveInputs inputs;
  final OutputEngine? output;
  final NetworkVideoService? networkVideo;
  String _lastAudio = '';

  /// Sources whose sound is mixed: {id, gain, delayMs}.
  List<Map<String, Object>> liveAudio() {
    final out = <Map<String, Object>>[];
    for (final s in studio.programSources) {
      if (!s.isLiveSound) continue;
      out.add({'id': s.id, 'gain': s.muted ? 0.0 : s.volume * s.filterGain, 'delayMs': s.syncOffsetMs});
    }
    return out;
  }

  void _sync() {
    final ndi = <String, (String, bool)>{};
    final rtmp = <String, String>{};
    final srt = <String, String>{};
    final teleport = <String, String>{};
    final vcast = <String, String>{};
    final mics = <String, Map<String, dynamic>>{};
    for (final s in studio.activeSources) {
      if (s.type == SourceType.networkMic) {
        mics[s.id] = s.settings;
      } else if (s.type == SourceType.ndiInput) {
        final name = s.settings['ndiName'] as String? ?? '';
        if (name.isNotEmpty) ndi[s.id] = (name, s.settings['lowBandwidth'] as bool? ?? false);
      } else if (s.type == SourceType.vcastReceiver) {
        final n = (s.settings['receiverName'] as String? ?? '').trim();
        vcast[s.id] = n.isEmpty ? 'OBSpad' : n;
      } else if (s.type == SourceType.teleportInput) {
        final t = (s.settings['teleport'] as String? ?? '').trim();
        if (t.isNotEmpty) teleport[s.id] = t;
      } else if (s.type == SourceType.rtmpInput) {
        final key = (s.settings['streamKey'] as String? ?? '').trim();
        if (key.isEmpty) continue;
        if (s.settings['protocol'] == 'srt') {
          srt[s.id] = key;
        } else {
          rtmp[s.id] = key;
        }
      }
    }
    inputs.ndi.sync(ndi);
    inputs.rtmp.sync(rtmp, srt: srt);
    inputs.teleport.sync(teleport);
    inputs.vcast.sync(vcast);
    inputs.networkMic.sync(mics);

    final out = output;
    if (out == null || !out.encoderSupported) return;
    final list = liveAudio();
    final key = jsonEncode(list);
    if (key != _lastAudio) {
      _lastAudio = key;
      out.backend.setLiveAudio(list).catchError((_) {});
    }
  }

  bool _teleportMc = false, _vcastMc = false;

  /// The Wi-Fi multicast lock (Android) while Teleport or Vcast listens.
  void _multicast({bool? teleport, bool? vcast}) {
    _teleportMc = teleport ?? _teleportMc;
    _vcastMc = vcast ?? _vcastMc;
    output?.backend.setMulticast(_teleportMc || _vcastMc).catchError((_) {});
  }

  void _onNdiAudio(String id, Float32List pcm, int rate, int channels) {
    final out = output;
    if (out == null || !out.encoderSupported) return;
    out.backend.pushLiveAudio(id, pcm, channels, rate).catchError((_) {});
  }

  void dispose() {
    studio.removeListener(_sync);
    inputs.ndi.onAudio = null;
    inputs.networkMic.onAudio = null;
    networkVideo?.onAudio = null;
    inputs.teleport.onAudio = null;
    inputs.teleport.onDiscovery = null;
    inputs.vcast.onDiscovery = null;
  }
}
