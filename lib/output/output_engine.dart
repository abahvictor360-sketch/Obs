import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../vcast/vcast_caster.dart';
import '../vcast/vcast_sender.dart';
import '../vipad/vban.dart';
import '../vipad/vipad_link.dart';
import '../teleport/teleport_output.dart';
import '../core/models.dart';
import '../core/studio_controller.dart';
import 'av_packager.dart';
import '../ndi/ndi_output.dart';
import 'encoder_backend.dart';
import 'flv.dart';
import 'sinks.dart';

enum OutputStatus { idle, starting, active, reconnecting, stopping }

/// Drives streaming and recording, like OBS's output subsystem:
///
///   program canvas --(frame pump)--> native encoder --(packets)--> sinks
///
/// One encoder is shared by the stream and the recording; each has its own
/// [AvPackager] so they can start/stop independently.
class OutputEngine extends ChangeNotifier with WidgetsBindingObserver {
  OutputEngine(
      {required this.studio,
      EncoderBackend? backend,
      NdiOutputSink? ndi,
      TeleportOutput? teleport,
      VcastCaster? vcast,
      VcastSender? vcastSender})
      : backend = backend ?? MethodChannelEncoder() {
    this.ndi = ndi ?? createNdiOutput(onChanged: notifyListeners);
    this.teleport = teleport ?? TeleportOutput();
    this.vcast = vcast ?? VcastCaster();
    // Send Program to OBS (Vcast Screen Receiver).
    this.vcastSender = vcastSender ?? VcastSender();
    this.vcastSender
      ..onStart = (() async {
        await _ensureEncoder();
        _encoderSizeMayChange();
        this.vcastSender.primeConfig(_videoConfig, _audioConfig);
        _updateWakelock();
        notifyListeners();
      })
      ..onStop = (() async {
        await _maybeStopEncoder();
        _encoderSizeMayChange();
        _updateWakelock();
        notifyListeners();
      })
      ..onWantKeyframe = (() => this.backend.requestKeyframe().catchError((_) {}));
    this.vcast
      ..onStart = (() async {
        await _ensureEncoder();
        _encoderSizeMayChange();
        this.vcast.primeConfig(_videoConfig, _audioConfig);
        _updateWakelock();
        notifyListeners();
      })
      ..onStop = (() async {
        await _maybeStopEncoder();
        _encoderSizeMayChange();
        _updateWakelock();
        notifyListeners();
      })
      ..onWantKeyframe = (() => this.backend.requestKeyframe().catchError((_) {}))
      ..onWantJpeg = (want) {
        // Browsers without Media Source Extensions get motion JPEG.
        _vcastJpeg = want;
        if (want) {
          _vcastJpegSub ??= this.backend.jpeg.listen((f) => this.vcast.pushJpeg(f.data));
        } else {
          _vcastJpegSub?.cancel();
          _vcastJpegSub = null;
        }
        _applyJpegTap();
      };
    studio.addListener(_onStudioChanged);
  }

  final StudioController studio;
  final EncoderBackend backend;

  /// NDI® program output (built-in "NDI Output" plugin).
  late final NdiOutputSink ndi;
  bool ndiActive = false;
  String? ndiError;
  String? ndiName;
  String? ndiGroups;
  StreamSubscription<PcmChunk>? _pcmSub;

  /// Vcast: the Program cast to TVs and players (DLNA + MPEG-TS link).
  late final VcastCaster vcast;

  /// Send Program to OBS with Vcast.
  late final VcastSender vcastSender;

  /// Casting to TVs / browsers or sending to OBS.
  bool get vcastBusy => vcast.active || vcastSender.active;

  /// Teleport program output (built-in "Teleport Output" plugin).
  late final TeleportOutput teleport;
  bool get teleportActive => teleport.active;
  String? teleportError;
  int _teleportQuality = 85;
  bool _vcastJpeg = false;
  StreamSubscription<JpegFrame>? _vcastJpegSub;

  /// JPEG pictures for Teleport receivers and motion-JPEG web browsers.
  Future<void> _applyJpegTap() async {
    var q = 0;
    if (teleportActive && teleport.receivers > 0) q = _teleportQuality;
    if (_vcastJpeg && q < 70) q = 70;
    try {
      await backend.setJpegTap(q);
    } catch (_) {}
  }
  StreamSubscription<JpegFrame>? _jpegSub;

  /// Wraps the program canvas; frames are captured from it.
  final GlobalKey programKey = GlobalKey(debugLabel: 'program');

  /// When the program scene contains a Screen Capture source, the program
  /// view is split into the layers below and above it. The native side
  /// composites under + live screen + over, which keeps working while the
  /// user is in another app.
  final GlobalKey underKey = GlobalKey(debugLabel: 'under-screen');
  final GlobalKey overKey = GlobalKey(debugLabel: 'over-screen');

  /// Multiview for a connected screen (see render/multiview.dart).
  final GlobalKey multiviewKey = GlobalKey(debugLabel: 'multiview');

  ScreenCaptureState screenState = const ScreenCaptureState();
  bool screenCaptureSupported = false;

  OutputStatus streamStatus = OutputStatus.idle;
  OutputStatus recordStatus = OutputStatus.idle;
  DateTime? streamStartedAt;
  DateTime? recordStartedAt;
  String? lastError;
  String? lastRecordingPath;

  /// Live stats, refreshed every second.
  double streamKbps = 0;
  int droppedFrames = 0;
  int renderedFrames = 0;
  int laggedFrames = 0;
  double outputFps = 0;
  AudioLevel micLevel = const AudioLevel(0, 0);

  /// What the tablet is playing: video sources and other apps (Android).
  AudioLevel outputLevel = const AudioLevel(0, 0);

  /// Each Media Source's level in the mix (when its audio is mixed natively).
  final Map<String, AudioLevel> mediaLevels = {};

  /// Each Mic/Aux source's level.
  final Map<String, AudioLevel> micLevels = {};
  int reconnectAttempt = 0;

  bool? _supported;
  bool get encoderSupported => _supported ?? false;
  bool get initialized => _supported != null;

  EncoderConfig? _config;

  /// The settings the running encoder uses (null when it's off).
  EncoderConfig? get encoderConfig => _encoderRunning ? _config : null;
  bool _encoderRunning = false;
  Timer? _pumpTimer;
  Timer? _statsTimer;
  bool _capturing = false;
  StreamSubscription<EncodedPacket>? _packetSub;
  StreamSubscription<AudioLevel>? _levelSub;
  StreamSubscription<AudioLevel>? _outputLevelSub;
  StreamSubscription<(String, AudioLevel)>? _mediaLevelSub;
  StreamSubscription<(String, AudioLevel)>? _micLevelSub;
  StreamSubscription<String>? _errorSub;
  StreamSubscription<ScreenCaptureState>? _screenSub;

  bool _appResumed = true;
  bool _compositing = false;
  bool _layersDirty = true;
  int _tick = 0;
  DateTime _lastStaticGrab = DateTime(0);
  ScreenPlacement? _lastPlacement;

  PacketSink? _streamSink;
  AvPackager? _streamPackager;
  PacketSink? _recordSink;
  AvPackager? _recordPackager;
  bool _nativeMp4 = false;

  int _lastStreamBytes = 0;
  int _framesThisSecond = 0;
  double _lastMicGain = -1;
  bool _metering = false;
  String? _lastMicProcessing;
  bool _outputMetering = false;
  double _lastScreenGain = -1;

  /// Called with every program frame sent to the encoder (RGBA), so the
  /// connected screen can reuse it instead of capturing again.
  void Function(Uint8List rgba, int width, int height)? programFrameTap;

  /// True while the encoder pump captures the whole program each frame
  /// (not in screen-capture overlay mode, app in the foreground).
  bool get pumpingProgramFrames => _encoderRunning && !_compositing && _appResumed;

  /// A connected screen is showing the program: keep the tablet awake.
  bool _externalPresenting = false;
  set externalPresenting(bool v) {
    if (v == _externalPresenting) return;
    _externalPresenting = v;
    _updateWakelock();
  }

  bool get isStreaming => streamStatus != OutputStatus.idle;
  int get ndiConnections => ndi.connections;
  bool get isRecording => recordStatus != OutputStatus.idle;

  Future<void> init() async {
    _supported = await backend.isSupported() && sinksSupported;
    _levelSub = backend.levels.listen((l) {
      micLevel = l;
      notifyListeners();
    });
    _outputLevelSub = backend.outputLevels.listen((l) {
      outputLevel = l;
      notifyListeners();
    });
    _mediaLevelSub = backend.mediaLevels.listen((e) {
      mediaLevels[e.$1] = e.$2;
      notifyListeners();
    });
    _micLevelSub = backend.micLevels.listen((e) {
      micLevels[e.$1] = e.$2;
      notifyListeners();
    });
    _errorSub = backend.errors.listen((e) {
      lastError = e;
      notifyListeners();
    });
    _screenSub = backend.screenStates.listen((st) {
      screenState = st;
      _layersDirty = true;
      notifyListeners();
    });
    screenCaptureSupported = await backend.isScreenCaptureSupported();
    WidgetsBinding.instance.addObserver(this);
    _onStudioChanged();
    notifyListeners();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Flutter doesn't render in the background, so stop grabbing frames;
    // the native side keeps compositing the screen with the last overlays
    // (or repeats the last frame).
    // Inactive (notification shade, app switcher, Control Center) is still
    // on screen and still renders: keep going.
    _appResumed = state == AppLifecycleState.resumed || state == AppLifecycleState.inactive;
    // Leaving the app: a fresh keyframe, so the picture iPadOS keeps sending
    // in the background (and Android repeats) is the latest one.
    if (state == AppLifecycleState.inactive && _encoderRunning) {
      backend.requestKeyframe().catchError((_) {});
    }
    if (_appResumed) _layersDirty = true;
    _updateMetering();
  }

  /// Keeps the Mic/Aux meter live (like OBS) whenever the app is in front and
  /// the collection has a microphone, not only while streaming or recording.
  void _updateMetering() {
    final types = {for (final s in studio.collection.sources) s.type};
    final wantOut = encoderSupported &&
        _appResumed &&
        (types.contains(SourceType.media) || types.contains(SourceType.audioOutput) || types.contains(SourceType.screen));
    if (wantOut != _outputMetering) {
      _outputMetering = wantOut;
      if (!wantOut) outputLevel = const AudioLevel(0, 0);
      backend.setOutputMetering(wantOut).catchError((_) {});
    }

    final want = encoderSupported && _appResumed && types.contains(SourceType.audioInput);
    if (want == _metering) return;
    _metering = want;
    if (!want && !_encoderRunning) {
      micLevel = const AudioLevel(0, 0);
      notifyListeners();
    }
    backend.setMetering(want).catchError((_) {});
  }

  /// Test hooks: run the encoder and frame pump steps without real outputs.
  @visibleForTesting
  Future<void> debugStartEncoder() => _ensureEncoder();

  @visibleForTesting
  Future<void> debugCaptureFrame() => _captureFrame();

  // ---------------------------------------------------------------------------
  // Screen capture

  Future<void> startScreenCapture() async {
    try {
      await backend.startScreenCapture();
    } catch (e) {
      screenState = ScreenCaptureState(error: 'Could not start screen capture: $e');
      notifyListeners();
    }
  }

  Future<void> stopScreenCapture() async {
    try {
      await backend.stopScreenCapture();
    } catch (_) {}
  }

  // ---------------------------------------------------------------------------
  // Streaming

  Future<void> startStreaming() async {
    if (isStreaming) return;
    final url = studio.settings.publishUrl;
    if (url.isEmpty) {
      _error('Set a server and stream key in Settings > Stream first.');
      return;
    }
    if (!encoderSupported) {
      _error('Hardware encoder is not available on this device yet.');
      return;
    }
    lastError = null;
    streamStatus = OutputStatus.starting;
    final gen = ++_streamGen;
    notifyListeners();
    try {
      await _ensureEncoderForOutput();
      await _syncVideoBitrate();
      if (gen != _streamGen) return; // stopped while starting
      if (!await _openStreamSink(url, gen)) return;
      streamStatus = OutputStatus.active;
      streamStartedAt = DateTime.now();
      droppedFrames = 0;
      reconnectAttempt = 0;
      await backend.requestKeyframe();
      if (studio.settings.autoRecordWithStream && !isRecording) {
        _autoRecording = true;
        unawaited(startRecording());
      }
    } catch (e) {
      if (gen != _streamGen) return;
      _streamSink = null;
      _streamPackager = null;
      streamStatus = OutputStatus.idle;
      _error('Could not start streaming: $e');
      await _maybeStopEncoder();
    }
    _updateWakelock();
    notifyListeners();
  }

  /// Bumped by every start and stop, so a connect that finishes after the
  /// user pressed Stop is closed instead of going live.
  int _streamGen = 0;

  /// The recording was started by "Automatically record when streaming".
  bool _autoRecording = false;

  /// Opens the RTMP connection. False (and the socket closed) if the stream
  /// was stopped meanwhile.
  Future<bool> _openStreamSink(String url, int gen) async {
    final sink = createRtmpSink(url);
    sink.onError = (e) => _onStreamLost(e);
    await sink.open();
    if (gen != _streamGen) {
      try {
        await sink.close();
      } catch (_) {}
      return false;
    }
    _lastStreamBytes = 0;
    _streamSink = sink;
    _streamPackager = _newPackager(sink);
    return true;
  }

  /// A packager for a new output, primed with the encoder's current video
  /// and audio configuration (sent only once when the encoder starts), so an
  /// output started or reconnected while the encoder runs gets them too.
  AvPackager _newPackager(FlvTarget target) {
    final p = AvPackager(target, metadataBuilder: _metadata);
    if (_videoConfig case final v?) p.push(v);
    if (_audioConfig case final a?) p.push(a);
    return p;
  }

  EncodedPacket? _videoConfig;
  EncodedPacket? _audioConfig;

  Future<void> _onStreamLost(Object error) async {
    if (streamStatus != OutputStatus.active) return;
    streamStatus = OutputStatus.reconnecting;
    _streamSink = null;
    _streamPackager = null;
    _dropDelayed();
    lastError = 'Disconnected: $error';
    final gen = _streamGen;
    notifyListeners();
    // Auto-reconnect like OBS: up to 10 tries, 5 s apart.
    for (reconnectAttempt = 1; reconnectAttempt <= 10; reconnectAttempt++) {
      notifyListeners();
      await Future<void>.delayed(const Duration(seconds: 5));
      if (streamStatus != OutputStatus.reconnecting || gen != _streamGen) return; // user stopped
      try {
        if (!await _openStreamSink(studio.settings.publishUrl, gen)) return;
        streamStatus = OutputStatus.active;
        lastError = null;
        await backend.requestKeyframe();
        notifyListeners();
        return;
      } catch (e) {
        lastError = 'Reconnect $reconnectAttempt failed: $e';
      }
    }
    streamStatus = OutputStatus.idle;
    streamStartedAt = null;
    _error('Stream disconnected and could not reconnect.');
    await _maybeStopEncoder();
    _updateWakelock();
  }

  Future<void> stopStreaming() async {
    if (!isStreaming) return;
    _streamGen++;
    streamStatus = OutputStatus.stopping;
    notifyListeners();
    final sink = _streamSink;
    _streamSink = null;
    _streamPackager = null;
    _dropDelayed();
    try {
      await sink?.close();
    } catch (_) {}
    streamStatus = OutputStatus.idle;
    streamStartedAt = null;
    streamKbps = 0;
    if (_autoRecording && isRecording) await stopRecording();
    _autoRecording = false;
    await _syncVideoBitrate();
    await _maybeStopEncoder();
    _encoderSizeMayChange();
    _updateWakelock();
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // NDI output

  /// Starts sending the program over NDI. Runs the capture pipeline like a
  /// stream or recording would (the hardware encoder idles if nothing else
  /// is using it).
  Future<void> startNdi({required String name, String? groups}) async {
    if (ndiActive && name == ndiName && groups == ndiGroups) return;
    if (ndiActive) await stopNdi();
    ndiError = null;
    if (!ndi.available) {
      ndiError = ndi.unavailableReason;
      notifyListeners();
      return;
    }
    try {
      await ndi.start(name: name, groups: groups);
      ndiActive = true;
      ndiName = name;
      ndiGroups = groups;
      if (encoderSupported) {
        await _ensureEncoder();
        await _updatePcmTap();
      }
    } catch (e) {
      ndiActive = false;
      ndiError = 'NDI output failed: $e';
    }
    _updateWakelock();
    notifyListeners();
  }

  Future<void> stopNdi() async {
    if (!ndiActive) return;
    ndiActive = false;
    ndiName = null;
    await _updatePcmTap();
    await ndi.stop();
    await _maybeStopEncoder();
    _updateWakelock();
    notifyListeners();
  }

  /// The mixed sound goes to NDI and Teleport while either is on.
  Future<void> _updatePcmTap() async {
    final want = ndiActive || teleportActive || vbanActive || _pcmListeners.isNotEmpty;
    if (want) {
      _pcmSub ??= backend.pcm.listen((c) {
        if (ndiActive) ndi.sendAudio(c.samples, c.sampleRate, c.channels);
        teleport.sendAudio(c.samples, c.sampleRate, c.channels);
        vban?.send(c.samples, c.sampleRate, c.channels);
        for (final l in List.of(_pcmListeners)) {
          l(c);
        }
      });
    } else {
      await _pcmSub?.cancel();
      _pcmSub = null;
    }
    try {
      await backend.setPcmTap(want);
    } catch (_) {}
  }

  // ---------------------------------------------------------------------------
  // Sound to Vipad: VBAN (Vipad desktop, Voicemeeter) and Vipad Link

  /// The Program's sound to a Vipad receiver with Vipad Link (WebRTC).
  late final VipadLinkSender vipadLink = VipadLinkSender(subscribe: listenToSound)..addListener(notifyListeners);

  /// Sending sound to Vipad (VBAN or Vipad Link).
  bool get vipadBusy => vbanActive || vipadLink.active;

  /// The Program's sound as a VBAN stream, while on.
  VbanSender? vban;
  bool get vbanActive => vban != null;
  String? vbanError;

  /// Other users of the mixed sound (Vipad Link).
  final List<void Function(PcmChunk)> _pcmListeners = [];

  /// Starts sending the Program's sound with VBAN to [host] (Vipad on a
  /// computer, Voicemeeter, or 255.255.255.255 for everyone on the network).
  Future<void> startVban({required String host, int port = kVbanPort, String streamName = 'OBSpad'}) async {
    await stopVban();
    vbanError = null;
    if (!encoderSupported) {
      vbanError = 'Sending sound needs the Android or iPad app.';
      notifyListeners();
      return;
    }
    final v = VbanSender(host: host, port: port, streamName: streamName);
    try {
      await v.start();
      vban = v;
      await _ensureEncoder();
      await _updatePcmTap();
    } catch (e) {
      v.stop();
      vban = null;
      vbanError = 'Could not send to $host: $e';
    }
    _updateWakelock();
    notifyListeners();
  }

  Future<void> stopVban() async {
    final v = vban;
    if (v == null) return;
    vban = null;
    v.stop();
    await _updatePcmTap();
    await _maybeStopEncoder();
    _updateWakelock();
    notifyListeners();
  }

  /// Receives the Program's mixed sound (float PCM) until the returned
  /// function is called; the encoder runs meanwhile.
  Future<void Function()> listenToSound(void Function(PcmChunk) onPcm) async {
    _pcmListeners.add(onPcm);
    await _ensureEncoder();
    await _updatePcmTap();
    _updateWakelock();
    notifyListeners();
    var done = false;
    return () {
      if (done) return;
      done = true;
      _pcmListeners.remove(onPcm);
      _updatePcmTap().then((_) => _maybeStopEncoder()).then((_) {
        _updateWakelock();
        notifyListeners();
      });
    };
  }

  // ---------------------------------------------------------------------------
  // Teleport output

  /// Starts sending the program with Teleport (receivers: OBS with the
  /// obs-teleport plugin, or a Teleport source in another OBSpad).
  Future<void> startTeleport({required String name, int quality = 85, int port = 0}) async {
    if (teleportActive && name == teleport.name && quality == _teleportQuality && (port == 0 || port == teleport.port)) {
      return;
    }
    if (teleportActive) await stopTeleport();
    teleportError = null;
    if (!encoderSupported || !teleport.supported) {
      teleportError = 'Teleport needs the Android or iPad app.';
      notifyListeners();
      return;
    }
    _teleportQuality = quality.clamp(10, 100);
    try {
      teleport.onReceivers = (n) {
        // Only compress frames while someone is watching.
        _applyJpegTap();
        if (n > 0) backend.requestKeyframe().catchError((_) {});
      };
      await teleport.start(name: name, port: port);
      _jpegSub ??= backend.jpeg.listen((f) => teleport.sendJpeg(f.data));
      await _ensureEncoder();
      await _updatePcmTap();
    } catch (e) {
      teleportError = 'Teleport output failed: $e';
      await teleport.stop();
    }
    _updateWakelock();
    notifyListeners();
  }

  Future<void> stopTeleport() async {
    if (!teleportActive) return;
    await teleport.stop();
    await _jpegSub?.cancel();
    _jpegSub = null;
    await _applyJpegTap();
    await _updatePcmTap();
    await _maybeStopEncoder();
    _updateWakelock();
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // Recording

  Future<void> startRecording() async {
    if (isRecording) return;
    if (!encoderSupported) {
      _error('Hardware encoder is not available on this device yet.');
      return;
    }
    lastError = null;
    recordStatus = OutputStatus.starting;
    notifyListeners();
    try {
      await _ensureEncoderForOutput();
      final wantMp4 = studio.settings.recordingFormat == 'mp4';
      String? path;
      if (wantMp4) {
        try {
          path = await backend.startMp4Recording();
        } catch (_) {
          path = null; // fall back to FLV
        }
      }
      if (path != null) {
        _nativeMp4 = true;
      } else {
        _nativeMp4 = false;
        final dir = await recordingsDirectory();
        path = '$dir/${_timestampName()}.flv';
        final sink = createFlvFileSink(path);
        sink.onError = (e) {
          _error('Recording failed: $e');
          stopRecording();
        };
        await sink.open();
        _recordSink = sink;
        _recordPackager = _newPackager(sink);
      }
      lastRecordingPath = path;
      recordStatus = OutputStatus.active;
      recordStartedAt = DateTime.now();
      await backend.requestKeyframe();
    } catch (e) {
      recordStatus = OutputStatus.idle;
      _error('Could not start recording: $e');
      await _maybeStopEncoder();
    }
    _updateWakelock();
    notifyListeners();
  }

  Future<void> stopRecording() async {
    if (!isRecording) return;
    recordStatus = OutputStatus.stopping;
    notifyListeners();
    try {
      if (_nativeMp4) {
        final path = await backend.stopMp4Recording();
        lastRecordingPath = path;
        if (path == null) _error('Recording failed: nothing was recorded.');
      } else {
        final sink = _recordSink;
        _recordSink = null;
        _recordPackager = null;
        await sink?.close();
      }
    } catch (e) {
      _error('Error finishing recording: $e');
    }
    _nativeMp4 = false;
    recordStatus = OutputStatus.idle;
    recordStartedAt = null;
    await _maybeStopEncoder();
    _encoderSizeMayChange();
    _updateWakelock();
    notifyListeners();
  }

  static String _timestampName() {
    final n = DateTime.now();
    String p(int v) => v.toString().padLeft(2, '0');
    return '${n.year}-${p(n.month)}-${p(n.day)} ${p(n.hour)}-${p(n.minute)}-${p(n.second)}';
  }

  // ---------------------------------------------------------------------------
  // Encoder + frame pump

  Map<String, Object?> _metadata() {
    final c = _config!;
    return Flv.metadata(
      width: c.width,
      height: c.height,
      fps: c.fps,
      videoKbps: c.videoBitrateKbps,
      audioKbps: c.audioBitrateKbps,
      sampleRate: c.sampleRate,
      channels: c.channels,
    );
  }

  Future<void>? _encoderStarting;
  Timer? _reconfigureTimer;

  /// A stream (starting or live) sets the bitrate; without one, recordings
  /// and the replay buffer get the higher recording bitrate.
  int _wantedVideoKbps() {
    final s = studio.settings;
    return streamStatus != OutputStatus.idle ? s.videoBitrateKbps : s.effectiveRecordingKbps;
  }

  /// Moves the running encoder to the bitrate the outputs now need (a stream
  /// starts or stops while recording).
  Future<void> _syncVideoBitrate() async {
    final c = _config;
    if (!_encoderRunning || c == null) return;
    final kbps = _wantedVideoKbps();
    if (kbps == c.videoBitrateKbps) return;
    _config = EncoderConfig(
      width: c.width,
      height: c.height,
      fps: c.fps,
      videoBitrateKbps: kbps,
      audioBitrateKbps: c.audioBitrateKbps,
      keyframeIntervalSec: c.keyframeIntervalSec,
      sampleRate: c.sampleRate,
      channels: c.channels,
    );
    try {
      await backend.setVideoBitrate(kbps);
    } catch (_) {}
  }

  /// Network outputs (TVs, the Vcast TV app, web browsers, OBS) get at
  /// least Full HD: 1920x1080 for a 16:9 output, which fills a TV. While one
  /// runs, a stream or recording uses the same size (there is one encoder).
  static const kCastMinWidth = 1920, kCastMinHeight = 1080;

  /// Keyframe interval while sending over the network: a TV or browser that
  /// joins or skips ahead starts at the next keyframe.
  static const kCastKeyframeSec = 1;

  static (int, int) castSize(int w, int h) {
    if (h >= kCastMinHeight || h <= 0) return (w, h);
    if (w * 9 == h * 16) return (kCastMinWidth, kCastMinHeight);
    return ((w * kCastMinHeight / h).round(), kCastMinHeight);
  }

  EncoderConfig _wantedConfig() {
    final s = studio.settings;
    var w = s.outputWidth, h = s.outputHeight;
    var keyframeSec = s.keyframeIntervalSec;
    if (vcastBusy) {
      (w, h) = castSize(w, h);
      if (keyframeSec > kCastKeyframeSec) keyframeSec = kCastKeyframeSec;
    }
    // Hardware encoders want even dimensions.
    return EncoderConfig(
      width: w & ~1,
      height: h & ~1,
      fps: s.fps,
      videoBitrateKbps: _wantedVideoKbps(),
      audioBitrateKbps: s.audioBitrateKbps,
      channels: s.audioChannels,
      keyframeIntervalSec: keyframeSec,
    );
  }

  static bool _sameExceptBitrate(EncoderConfig a, EncoderConfig b) =>
      _sameConfig(a, EncoderConfig(
        width: b.width,
        height: b.height,
        fps: b.fps,
        videoBitrateKbps: a.videoBitrateKbps,
        audioBitrateKbps: b.audioBitrateKbps,
        channels: b.channels,
        keyframeIntervalSec: b.keyframeIntervalSec,
      ));

  static bool _sameConfig(EncoderConfig a, EncoderConfig b) =>
      a.width == b.width &&
      a.height == b.height &&
      a.fps == b.fps &&
      a.videoBitrateKbps == b.videoBitrateKbps &&
      a.audioBitrateKbps == b.audioBitrateKbps &&
      a.channels == b.channels &&
      a.keyframeIntervalSec == b.keyframeIntervalSec;

  /// Video/output settings changed while only NDI keeps the encoder running:
  /// restart it so they apply (while streaming or recording they apply next
  /// time, and Settings says so).
  void _maybeApplyEncoderSettings() {
    final c = _config;
    if (!_encoderRunning || c == null || isStreaming || isRecording || replayActive) return;
    if (_sameConfig(c, _wantedConfig())) return;
    if (_sameExceptBitrate(c, _wantedConfig())) {
      _syncVideoBitrate();
      return;
    }
    _reconfigureTimer?.cancel();
    _reconfigureTimer = Timer(const Duration(milliseconds: 600), () async {
      if (!_encoderRunning || isStreaming || isRecording) return;
      if (_sameConfig(_config!, _wantedConfig())) return;
      await _stopEncoderNow();
      try {
        await _ensureEncoder();
        if (ndiActive || teleportActive || vbanActive || _pcmListeners.isNotEmpty) await backend.setPcmTap(true);
        await _applyJpegTap();
      } catch (e) {
        _error('Could not apply the new video settings: $e');
      }
    });
  }

  /// Settings that need a restart are in use by a live output.
  bool get encoderSettingsLocked => _encoderRunning && (isStreaming || isRecording || replayActive);

  /// Like [_ensureEncoder] for a stream, recording or replay buffer: if the
  /// encoder runs at another size than the one wanted now, restart it before
  /// the output starts (a TV or browser keeps playing).
  Future<void> _ensureEncoderForOutput() async {
    await _ensureEncoder();
    final c = _config;
    if (c == null) return;
    final want = _wantedConfig();
    if (c.width == want.width && c.height == want.height) return;
    await _stopEncoderNow();
    await _ensureEncoder();
    if (ndiActive || teleportActive || vbanActive || _pcmListeners.isNotEmpty) await backend.setPcmTap(true);
    await _applyJpegTap();
  }

  /// A network output started or a stream/recording ended: move a running
  /// encoder to the size network outputs want (not while live).
  void _encoderSizeMayChange() => _maybeApplyEncoderSettings();

  /// Starts the shared encoder once, even if several outputs ask at the same
  /// time; a failed start leaves nothing behind so it can be retried.
  Future<void> _ensureEncoder() {
    if (_encoderRunning) return Future.value();
    return _encoderStarting ??= _startEncoder().whenComplete(() => _encoderStarting = null);
  }

  Future<void> _startEncoder() async {
    final config = _wantedConfig();
    _config = config;
    _videoConfig = null;
    _audioConfig = null;
    _packetSub = backend.packets.listen(_onPacket);
    try {
      await backend.start(config);
    } catch (_) {
      await _packetSub?.cancel();
      _packetSub = null;
      try {
        await backend.stop();
      } catch (_) {}
      rethrow;
    }
    _lastMicGain = -1;
    _lastScreenGain = -1;
    _onStudioChanged();
    _encoderRunning = true;
    _capturing = false;
    _compositing = false;
    _layersDirty = true;
    _lastPlacement = null;
    renderedFrames = 0;
    laggedFrames = 0;
    _pumpTimer = Timer.periodic(Duration(microseconds: 1000000 ~/ config.fps), (_) => _captureFrame());
    _statsTimer = Timer.periodic(const Duration(seconds: 1), (_) => _tickStats());
  }

  Future<void> _maybeStopEncoder() async {
    if (!_encoderRunning || isStreaming || isRecording || ndiActive || teleportActive || replayActive || vcastBusy ||
        vbanActive || _pcmListeners.isNotEmpty) {
      return;
    }
    await _stopEncoderNow();
  }

  Future<void> _stopEncoderNow() async {
    _encoderRunning = false;
    _waitingFrame = null;
    _pumpTimer?.cancel();
    _statsTimer?.cancel();
    _pumpTimer = null;
    _statsTimer = null;
    await _packetSub?.cancel();
    _packetSub = null;
    try {
      await backend.stop();
    } catch (_) {}
    outputFps = 0;
    micLevel = const AudioLevel(0, 0);
  }

  void _onPacket(EncodedPacket p) {
    if (p.isConfig) {
      if (p.isVideo) {
        _videoConfig = p;
      } else {
        _audioConfig = p;
      }
    }
    _toStream(p);
    vcast.push(p);
    vcastSender.push(p);
    _recordPackager?.push(p);
    if (replayActive) _keepForReplay(p);
  }

  // ---------------------------------------------------------------------------
  // Stream delay

  final _delayed = Queue<(int, EncodedPacket)>();
  Timer? _delayTimer;

  void _toStream(EncodedPacket p) {
    final delay = studio.settings.streamDelaySec;
    if (_streamPackager == null) return;
    if (delay <= 0 && _delayed.isEmpty) {
      _streamPackager!.push(p);
      return;
    }
    _delayed.add((DateTime.now().millisecondsSinceEpoch + delay * 1000, p));
    _delayTimer ??= Timer.periodic(const Duration(milliseconds: 40), (_) => _flushDelayed());
  }

  void _flushDelayed() {
    final now = DateTime.now().millisecondsSinceEpoch;
    while (_delayed.isNotEmpty && _delayed.first.$1 <= now) {
      _streamPackager?.push(_delayed.removeFirst().$2);
    }
    if (_delayed.isEmpty) {
      _delayTimer?.cancel();
      _delayTimer = null;
    }
  }

  /// Seconds of the stream not sent yet (shown while a delay is set).
  double get streamDelayPending =>
      _delayed.isEmpty ? 0 : (_delayed.last.$1 - DateTime.now().millisecondsSinceEpoch) / 1000;

  void _dropDelayed() {
    _delayed.clear();
    _delayTimer?.cancel();
    _delayTimer = null;
  }

  // ---------------------------------------------------------------------------
  // Replay Buffer: the last few seconds kept in memory, saved on request.

  bool replayActive = false;
  final _replay = Queue<EncodedPacket>();
  String? lastReplayPath;

  Future<void> startReplayBuffer() async {
    if (replayActive) return;
    if (!encoderSupported) {
      _error('Hardware encoder is not available on this device yet.');
      return;
    }
    try {
      await _ensureEncoderForOutput();
      replayActive = true;
      _replay.clear();
      await backend.requestKeyframe();
    } catch (e) {
      _error('Could not start the replay buffer: $e');
    }
    _updateWakelock();
    notifyListeners();
  }

  Future<void> stopReplayBuffer() async {
    if (!replayActive) return;
    replayActive = false;
    _replay.clear();
    await _maybeStopEncoder();
    _encoderSizeMayChange();
    _updateWakelock();
    notifyListeners();
  }

  void _keepForReplay(EncodedPacket p) {
    if (p.isConfig) return; // kept separately
    _replay.add(p);
    final keepUs = studio.settings.replaySeconds * 1000000;
    // Drop whole GOPs from the front while the next keyframe is still old
    // enough, so the saved clip always starts on a keyframe.
    while (_replay.isNotEmpty && p.ptsUs - _replay.first.ptsUs > keepUs) {
      final nextKey = _replay.skip(1).where((x) => x.isVideo && x.isKeyframe).firstOrNull;
      if (nextKey == null || p.ptsUs - nextKey.ptsUs < keepUs) break;
      while (_replay.isNotEmpty && !identical(_replay.first, nextKey)) {
        _replay.removeFirst();
      }
    }
  }

  /// Writes the buffered seconds to an FLV file in the recordings folder.
  Future<String?> saveReplay() async {
    if (!replayActive || _replay.isEmpty) return null;
    final packets = _replay.toList();
    final dir = await recordingsDirectory();
    final path = '$dir/Replay ${_timestampName()}.flv';
    try {
      final sink = createFlvFileSink(path);
      await sink.open();
      final pk = _newPackager(sink);
      for (final p in packets) {
        pk.push(p);
      }
      await sink.close();
      lastReplayPath = path;
      notifyListeners();
      return path;
    } catch (e) {
      _error('Could not save the replay: $e');
      return null;
    }
  }

  Future<void> _captureFrame() async {
    if (_capturing) {
      laggedFrames++;
      return;
    }
    if (!_appResumed) return;
    _tick++;
    if (underKey.currentContext != null) {
      _capturing = true;
      try {
        await _captureLayers();
      } catch (e) {
        debugPrint('Overlay capture failed: $e');
      } finally {
        _capturing = false;
      }
      return;
    }
    if (_compositing) {
      _compositing = false;
      _lastPlacement = null;
    }
    final config = _config;
    final ctx = programKey.currentContext;
    final ro = ctx?.findRenderObject();
    if (config == null || ro is! RenderRepaintBoundary || !ro.attached || ro.size.isEmpty) return;
    _capturing = true;
    try {
      final image = await ro.toImage(pixelRatio: config.width / ro.size.width);
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      final w = image.width, h = image.height;
      image.dispose();
      if (data != null && _encoderRunning) {
        final rgba = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
        if (ndiActive) ndi.sendVideo(rgba, w, h, config.fps);
        programFrameTap?.call(rgba, w, h);
        _queueFrame(rgba, w, h);
      }
    } catch (e) {
      debugPrint('Frame capture failed: $e');
    } finally {
      _capturing = false;
    }
  }

  // Two-stage pipeline: the next frame is captured (GPU read-back) while the
  // encoder still draws the previous one. One frame waits at most; a newer
  // one replaces it, so the picture never falls behind.
  bool _pushing = false;
  (Uint8List, int, int)? _waitingFrame;

  void _queueFrame(Uint8List rgba, int w, int h) {
    if (_pushing) {
      if (_waitingFrame != null) laggedFrames++;
      _waitingFrame = (rgba, w, h);
      return;
    }
    _pushing = true;
    backend.pushFrame(rgba, w, h).then((_) {
      renderedFrames++;
      _framesThisSecond++;
    }, onError: (Object e) {
      debugPrint('Frame push failed: $e');
    }).whenComplete(() {
      _pushing = false;
      final next = _waitingFrame;
      _waitingFrame = null;
      if (next != null && _encoderRunning) _queueFrame(next.$1, next.$2, next.$3);
    });
  }

  static RenderRepaintBoundary? _boundary(GlobalKey key) {
    final ro = key.currentContext?.findRenderObject();
    if (ro is! RenderRepaintBoundary || !ro.attached || ro.size.isEmpty) return null;
    return ro;
  }

  Future<(Uint8List, int, int)?> _grab(RenderRepaintBoundary ro, double pixelRatio) async {
    final image = await ro.toImage(pixelRatio: pixelRatio);
    final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    final w = image.width, h = image.height;
    image.dispose();
    if (data == null) return null;
    return (data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes), w, h);
  }

  /// Overlay mode: grab the layers under/over the screen source. Layers with
  /// live content (camera, video) refresh at ~15 fps; static layers only when
  /// the scene changes (or once a second as a safety net), which keeps the
  /// GPU readback cost low while a game is being streamed.
  Future<void> _captureLayers() async {
    final config = _config;
    final under = _boundary(underKey);
    if (config == null || under == null) return;
    final scene = studio.programScene;
    final idx = studio.screenItemIndex(scene);
    if (idx < 0) return;

    final cw = studio.settings.canvasWidth.toDouble();
    final k = config.width / cw;
    final t = scene.items[idx].transform;
    final placement = ScreenPlacement(
      x: t.x * k,
      y: t.y * k,
      width: t.width * k,
      height: t.height * k,
      rotation: t.rotation,
      fit: switch (t.fit) {
        FitMode.cover => 'cover',
        FitMode.stretch => 'stretch',
        FitMode.contain => 'contain',
      },
    );

    bool isLive(int from, int to) {
      for (final it in scene.items.sublist(from, to)) {
        if (!it.visible) continue;
        final src = studio.sourceById(it.sourceId);
        if (src == null) continue;
        // Anything that moves: cameras, video, capture cards, network
        // feeds, web pages, slide shows, plugins, scrolling text.
        const still = {SourceType.text, SourceType.color, SourceType.image};
        if (!still.contains(src.type)) return true;
        if (src.filters.any((f) => f.enabled && f.kind == FilterKind.scroll)) return true;
      }
      return false;
    }

    final now = DateTime.now();
    final staticDue = _layersDirty || !_compositing || now.difference(_lastStaticGrab).inMilliseconds > 1000;
    final liveDue = _tick % math.max(1, (config.fps / 15).round()) == 0;
    final grabUnder = staticDue || (liveDue && isLive(0, idx));
    final over = _boundary(overKey);
    final grabOver = over != null && (staticDue || (liveDue && isLive(idx + 1, scene.items.length)));

    if (!grabUnder && !grabOver && placement == _lastPlacement) {
      _framesThisSecond++; // native keeps producing frames on its own
      return;
    }
    final ratio = config.width / under.size.width;
    final u = grabUnder ? await _grab(under, ratio) : null;
    final o = grabOver ? await _grab(over, ratio) : null;
    if (!_encoderRunning) return;
    final w = u?.$2 ?? o?.$2 ?? config.width;
    final h = u?.$3 ?? o?.$3 ?? config.height;
    await backend.pushOverlays(
      under: u?.$1,
      over: o?.$1,
      clearOver: over == null,
      width: w,
      height: h,
      placement: placement,
    );
    if (staticDue) {
      _lastStaticGrab = now;
      _layersDirty = false;
    }
    _compositing = true;
    _lastPlacement = placement;
    renderedFrames++;
    _framesThisSecond++;
  }

  void _tickStats() {
    outputFps = _framesThisSecond.toDouble();
    _framesThisSecond = 0;
    final sink = _streamSink;
    if (sink != null) {
      final b = sink.bytesWritten;
      streamKbps = (b - _lastStreamBytes) * 8 / 1000;
      _lastStreamBytes = b;
      droppedFrames = sink.droppedFrames;
    }
    notifyListeners();
  }

  void _onStudioChanged() {
    _layersDirty = true;
    final g = studio.micGain;
    final mp = studio.micProcessing;
    final mpKey = jsonEncode(mp);
    if (mpKey != _lastMicProcessing && encoderSupported) {
      _lastMicProcessing = mpKey;
      backend.setMicProcessing(mp).catchError((_) {});
    }
    // Also while idle: the meter shows the level after the fader, like OBS.
    if (g != _lastMicGain) {
      _lastMicGain = g;
      if (encoderSupported) backend.setMicGain(g).catchError((_) {});
    }
    final sg = studio.screenAudioGain;
    if (sg != _lastScreenGain && (_encoderRunning || _lastScreenGain < 0)) {
      _lastScreenGain = sg;
      if (encoderSupported) backend.setScreenAudioGain(sg).catchError((_) {});
    }
    _updateMetering();
    _updateWakelock();
    _maybeApplyEncoderSettings();
  }

  String? _liveText;

  void _updateWakelock() {
    final parts = [
      if (isStreaming) 'Streaming',
      if (isRecording) 'Recording',
      if (ndiActive) 'NDI',
      if (teleportActive) 'Teleport',
      if (vcast.active) 'Casting to TV',
      if (vcastSender.active) 'Sending to OBS',
      if (vbanActive || _pcmListeners.isNotEmpty) 'Sending sound to Vipad',
      if (replayActive) 'Replay buffer',
    ];
    final text = parts.isEmpty ? null : parts.join(' · ');
    if (text != _liveText && encoderSupported) {
      _liveText = text;
      backend.setLiveOutput(text).catchError((_) {});
    }
    final on = (isStreaming || isRecording || ndiActive || teleportActive || replayActive || vcastBusy || vbanActive ||
            _externalPresenting) &&
        studio.settings.keepScreenOn;
    WakelockPlus.toggle(enable: on).catchError((_) {});
  }

  void _error(String msg) {
    lastError = msg;
    notifyListeners();
  }

  void clearError() {
    lastError = null;
    notifyListeners();
  }

  @override
  void dispose() {
    studio.removeListener(_onStudioChanged);
    _reconfigureTimer?.cancel();
    _delayTimer?.cancel();
    _pumpTimer?.cancel();
    _statsTimer?.cancel();
    _packetSub?.cancel();
    _levelSub?.cancel();
    _outputLevelSub?.cancel();
    _mediaLevelSub?.cancel();
    _micLevelSub?.cancel();
    _errorSub?.cancel();
    _screenSub?.cancel();
    _pcmSub?.cancel();
    _jpegSub?.cancel();
    _vcastJpegSub?.cancel();
    if (ndiActive) ndi.stop();
    teleport.stop();
    vcast.stopAll();
    vcastSender.dispose();
    vban?.stop();
    vipadLink.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }
}
