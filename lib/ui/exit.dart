import 'dart:io' show Platform, exit;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_scope.dart';
import 'dialogs.dart';

/// Test hook: replaces closing the app.
@visibleForTesting
Future<void> Function()? debugExitOverride;

/// File › Exit and the Exit button: stops any stream or recording (after
/// asking), saves the scenes and closes OBSpad.
Future<void> exitApp(BuildContext context) async {
  final scope = AppScope.of(context);
  final out = scope.output;
  final busy = out.isStreaming || out.isRecording || out.ndiActive || out.teleportActive || out.vcastBusy || out.vipadBusy;
  final ok = await confirm(
    context,
    title: 'Exit OBSpad?',
    message: busy
        ? 'You are ${[
            if (out.isStreaming) 'streaming',
            if (out.isRecording) 'recording',
            if (out.ndiActive) 'sending NDI',
            if (out.teleportActive) 'sending Teleport',
            if (out.vcast.active) 'casting to a TV',
            if (out.vcastSender.active) 'sending to OBS',
            if (out.vipadBusy) 'sending sound to Vipad',
          ].join(' and ')}. Exiting stops ${out.isStreaming || out.isRecording ? 'it' : 'sending'}'
            '${out.isRecording ? ' and saves the recording' : ''}. Your scenes and settings are saved.'
        : 'Your scenes and settings are saved.',
    ok: 'Exit',
  );
  if (!ok) return;
  // Each stop on its own, so one failing doesn't keep the app open.
  Future<void> safely(Future<void> Function() f) async {
    try {
      await f();
    } catch (_) {}
  }

  if (out.isStreaming) await safely(out.stopStreaming);
  if (out.isRecording) await safely(out.stopRecording);
  if (out.ndiActive) await safely(out.stopNdi);
  if (out.teleportActive) await safely(out.stopTeleport);
  if (out.vcast.active) await safely(out.vcast.stopAll);
  if (out.vcastSender.active) await safely(out.vcastSender.stopAll);
  if (out.vbanActive) await safely(out.stopVban);
  if (out.vipadLink.active) await safely(out.vipadLink.leave);
  await safely(scope.studio.save);
  if (debugExitOverride != null) return debugExitOverride!();
  if (kIsWeb) return;
  if (Platform.isIOS) {
    // iPadOS has no "close app" call; this ends the process like swiping it away.
    exit(0);
  }
  await SystemNavigator.pop();
}
