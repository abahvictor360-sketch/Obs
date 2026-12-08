import 'package:flutter/material.dart';

import '../app_scope.dart';
import '../vipad/vban.dart';
import '../vipad/vipad_link.dart';
import 'about.dart';
import 'theme.dart';
import 'vcast_ui.dart' show vcastSoundLine;

/// Tools › Send Sound to Vipad: the Program's sound (the Audio Mixer) to the
/// Vipad audio recorder & editor, with Vipad Link or VBAN.
Future<void> showVipadSheet(BuildContext context) => showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => const VipadSheet(),
    );

class VipadSheet extends StatefulWidget {
  const VipadSheet({super.key});

  @override
  State<VipadSheet> createState() => _VipadSheetState();
}

class _VipadSheetState extends State<VipadSheet> {
  final _code = TextEditingController();
  final _name = TextEditingController(text: 'OBSpad');
  final _host = TextEditingController();
  final _stream = TextEditingController(text: 'OBSpad');
  VipadQuality _quality = VipadQuality.music;

  @override
  void dispose() {
    _code.dispose();
    _name.dispose();
    _host.dispose();
    _stream.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    final out = scope.output;
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.9),
        child: ListenableBuilder(
          listenable: Listenable.merge([out, out.vipadLink, scope.studio]),
          builder: (context, _) {
            final link = out.vipadLink;
            final (linkText, linkColor) = switch (link.status) {
              VipadLinkStatus.idle => ('Not connected', ObsColors.textDim),
              VipadLinkStatus.starting => ('Starting…', ObsColors.textDim),
              VipadLinkStatus.waiting => ('Waiting: on Vipad, tap Accept for "${_name.text}"', ObsColors.warn),
              VipadLinkStatus.connecting => ('Connecting to ${link.hostName ?? 'Vipad'}…', ObsColors.textDim),
              VipadLinkStatus.live => ('Live: sending to ${link.hostName ?? 'Vipad'}', ObsColors.ok),
              VipadLinkStatus.reconnecting => ('Reconnecting…', ObsColors.warn),
              VipadLinkStatus.error || VipadLinkStatus.ended => (link.error ?? 'Stopped', ObsColors.warn),
            };
            return ListView(
              key: const ValueKey('vipad-sheet'),
              shrinkWrap: true,
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
              children: [
                const Text('Send Sound to Vipad', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600)),
                const SizedBox(height: 4),
                const Text(
                  'The Program\'s sound goes to Vipad (audio recorder & editor) to record, edit or pass on.',
                  style: TextStyle(color: ObsColors.textDim),
                ),
                if (out.vipadBusy) vcastSoundLine(context),
                const SizedBox(height: 16),
                // ---------------------------------------------------------------- Vipad Link
                const Text('Vipad Link', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 16)),
                const Text('Vipad on any phone, tablet, computer or the web app. Pairing needs the internet.',
                    style: TextStyle(color: ObsColors.textDim, fontSize: 12)),
                const SizedBox(height: 8),
                Row(children: [
                  Expanded(
                    child: TextField(
                      key: const ValueKey('vipad-code'),
                      controller: _code,
                      textCapitalization: TextCapitalization.characters,
                      enabled: !link.active,
                      decoration: const InputDecoration(labelText: 'Code Vipad shows', hintText: 'ABC-234'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      key: const ValueKey('vipad-name'),
                      controller: _name,
                      enabled: !link.active,
                      decoration: const InputDecoration(labelText: 'Name Vipad sees'),
                    ),
                  ),
                ]),
                const SizedBox(height: 8),
                SegmentedButton<VipadQuality>(
                  segments: [for (final q in VipadQuality.values) ButtonSegment(value: q, label: Text(q.label))],
                  selected: {_quality},
                  onSelectionChanged: link.active ? null : (v) => setState(() => _quality = v.first),
                ),
                Text(_quality.description, style: const TextStyle(color: ObsColors.textDim, fontSize: 12)),
                const SizedBox(height: 8),
                Row(children: [
                  Icon(Icons.circle, size: 10, color: linkColor),
                  const SizedBox(width: 8),
                  Expanded(child: Text(linkText, key: const ValueKey('vipad-link-status'), style: TextStyle(color: linkColor))),
                  if (link.active)
                    OutlinedButton.icon(
                      key: const ValueKey('vipad-leave'),
                      icon: const Icon(Icons.stop),
                      label: const Text('Disconnect'),
                      onPressed: link.leave,
                    )
                  else
                    FilledButton.icon(
                      key: const ValueKey('vipad-join'),
                      icon: const Icon(Icons.link),
                      label: const Text('Connect'),
                      onPressed: () => link.join(_code.text,
                          name: _name.text.trim().isEmpty ? 'OBSpad' : _name.text.trim(), quality: _quality),
                    ),
                ]),
                const Text(
                  'On Vipad: Tools › Vipad Link › Start receiving shows a code. Type it here and tap Connect, '
                  'then tap Accept on Vipad.',
                  style: TextStyle(color: ObsColors.textDim, fontSize: 12),
                ),
                const Divider(height: 32),
                // ---------------------------------------------------------------- VBAN
                const Text('VBAN', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 16)),
                const Text(
                  'The Vipad desktop app (Windows, Mac, Linux) on this Wi-Fi, or Voicemeeter. Uncompressed, no '
                  'internet needed.',
                  style: TextStyle(color: ObsColors.textDim, fontSize: 12),
                ),
                const SizedBox(height: 8),
                Row(children: [
                  Expanded(
                    flex: 3,
                    child: TextField(
                      key: const ValueKey('vban-host'),
                      controller: _host,
                      enabled: !out.vbanActive,
                      keyboardType: TextInputType.url,
                      decoration: const InputDecoration(
                          labelText: 'Computer\'s IP address', hintText: '192.168.1.20 (empty: everyone)'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    flex: 2,
                    child: TextField(
                      key: const ValueKey('vban-stream'),
                      controller: _stream,
                      enabled: !out.vbanActive,
                      decoration: const InputDecoration(labelText: 'Stream name'),
                    ),
                  ),
                ]),
                const SizedBox(height: 8),
                Row(children: [
                  Icon(Icons.circle,
                      size: 10,
                      color: out.vbanError != null
                          ? ObsColors.warn
                          : out.vbanActive
                              ? ObsColors.ok
                              : ObsColors.textDim),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      out.vbanError ??
                          (out.vbanActive
                              ? 'Sending to ${out.vban!.host}:$kVbanPort as "${out.vban!.streamName}"'
                              : 'Not sending'),
                      key: const ValueKey('vban-status'),
                      style: TextStyle(color: out.vbanError != null ? ObsColors.warn : null),
                    ),
                  ),
                  if (out.vbanActive)
                    OutlinedButton.icon(
                      key: const ValueKey('vban-stop'),
                      icon: const Icon(Icons.stop),
                      label: const Text('Stop'),
                      onPressed: out.stopVban,
                    )
                  else
                    FilledButton.icon(
                      key: const ValueKey('vban-start'),
                      icon: const Icon(Icons.graphic_eq),
                      label: const Text('Send'),
                      onPressed: () => out.startVban(
                        host: _host.text.trim().isEmpty ? '255.255.255.255' : _host.text.trim(),
                        streamName: _stream.text.trim().isEmpty ? 'OBSpad' : _stream.text.trim(),
                      ),
                    ),
                ]),
                const Text(
                  'On the computer: Vipad › Tools › Vipad Link › VBAN › Receive (port 6980). The computer\'s '
                  'firewall must allow Vipad.',
                  style: TextStyle(color: ObsColors.textDim, fontSize: 12),
                ),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    style: TextButton.styleFrom(padding: EdgeInsets.zero),
                    icon: const Icon(Icons.open_in_new, size: 16),
                    label: const Text('Get Vipad'),
                    onPressed: () => openWebsite('vipad-five.vercel.app/download.html'),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}
