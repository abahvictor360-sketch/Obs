import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../app_scope.dart';
import '../core/models.dart';
import '../vcast/vcast_cast.dart' show localIpv4Addresses;
import '../vipad/network_mic.dart';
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

/// Properties of a "Network Microphone" source: a microphone on another
/// device, by Vipad Link (Vipad's Send tab) or VBAN.
class NetworkMicSettings extends StatefulWidget {
  const NetworkMicSettings({super.key, required this.source});

  final Source source;

  @override
  State<NetworkMicSettings> createState() => _NetworkMicSettingsState();
}

class _NetworkMicSettingsState extends State<NetworkMicSettings> {
  List<String> _addresses = const [];
  late final _stream = TextEditingController(text: widget.source.settings['stream'] as String? ?? '');

  @override
  void initState() {
    super.initState();
    localIpv4Addresses().then((a) {
      if (mounted) setState(() => _addresses = a);
    });
  }

  @override
  void dispose() {
    _stream.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    final svc = scope.liveInputs.networkMic;
    final s = widget.source.settings;
    void set(String k, Object v) => scope.studio.updateSourceSettings(widget.source.id, {k: v});
    final mode = s['mode'] as String? ?? 'vipad';
    final code = s['code'] as String? ?? '';
    return ListenableBuilder(
      listenable: svc,
      builder: (context, _) {
        final live = svc.feed(widget.source.id);
        // Not on Program or Preview yet: still show the code and address,
        // so the other device can be set up first.
        final feed = live ?? (NetworkMicFeed(mode, code)..status = 'off');
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SegmentedButton<String>(
              key: const ValueKey('netmic-mode'),
              segments: const [
                ButtonSegment(value: 'vipad', label: Text('Vipad Link'), icon: Icon(Icons.link)),
                ButtonSegment(value: 'vban', label: Text('VBAN'), icon: Icon(Icons.lan_outlined)),
              ],
              selected: {mode},
              onSelectionChanged: (v) => set('mode', v.first),
            ),
            const SizedBox(height: 12),
            if (mode == 'vipad')
              ..._vipad(context, svc, feed, code, s['autoAccept'] == true, set)
            else
              ..._vban(svc, feed, set),
          ],
        );
      },
    );
  }

  List<Widget> _vipad(
    BuildContext context,
    NetworkMicService svc,
    NetworkMicFeed feed,
    String code,
    bool auto,
    void Function(String, Object) set,
  ) {
    final pretty = code.length == 6 ? '${code.substring(0, 3)}-${code.substring(3)}' : code;
    final status = switch (feed.status) {
      'listening' => feed.guests.isEmpty ? 'Waiting for a device to send…' : 'Listening',
      'starting' => 'Starting…',
      'off' => 'Put this source on Program or Preview to listen.',
      _ => feed.error ?? 'Not listening',
    };
    return [
      Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            color: Colors.white,
            padding: const EdgeInsets.all(6),
            child: QrImageView(
              key: const ValueKey('netmic-qr'),
              data: 'https://vipad-five.vercel.app/app.html?link=$code',
              size: 112,
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Code', style: TextStyle(color: ObsColors.textDim)),
                SelectableText(
                  pretty,
                  key: const ValueKey('netmic-code'),
                  style: const TextStyle(
                    fontSize: 32,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 2,
                    fontFamily: 'monospace',
                  ),
                ),
                Text(
                  status,
                  key: const ValueKey('netmic-status'),
                  style: TextStyle(color: feed.status == 'error' ? ObsColors.warn : ObsColors.textDim),
                ),
                TextButton.icon(
                  style: TextButton.styleFrom(padding: EdgeInsets.zero),
                  icon: const Icon(Icons.refresh, size: 16),
                  label: const Text('New code'),
                  onPressed: () => set('code', newVipadCode()),
                ),
              ],
            ),
          ),
        ],
      ),
      const SizedBox(height: 8),
      for (final g in feed.guests)
        ListTile(
          key: ValueKey('netmic-guest-${g.id}'),
          contentPadding: EdgeInsets.zero,
          leading: Icon(
            g.status == 'connected' ? Icons.mic : Icons.mic_none,
            color: g.status == 'connected' ? ObsColors.ok : (g.status == 'pending' ? ObsColors.warn : null),
          ),
          title: Text(g.name),
          subtitle: Text(
            [
              if (g.device.isNotEmpty) g.device,
              if (g.quality.isNotEmpty) '${g.quality[0].toUpperCase()}${g.quality.substring(1)}',
              switch (g.status) {
                'pending' => 'wants to send',
                'connected' => 'sending',
                'reconnecting' => 'reconnecting…',
                'lost' => 'connection lost',
                _ => 'connecting…',
              },
            ].join(' · '),
            style: const TextStyle(color: ObsColors.textDim, fontSize: 12),
          ),
          trailing: g.status == 'pending'
              ? Wrap(
                  spacing: 4,
                  children: [
                    FilledButton(
                      key: const ValueKey('netmic-accept'),
                      onPressed: () => svc.accept(widget.source.id, g.id),
                      child: const Text('Accept'),
                    ),
                    TextButton(onPressed: () => svc.reject(widget.source.id, g.id), child: const Text('Decline')),
                  ],
                )
              : IconButton(
                  tooltip: 'Disconnect',
                  icon: const Icon(Icons.close),
                  onPressed: () => svc.reject(widget.source.id, g.id, kick: true),
                ),
        ),
      SwitchListTile(
        key: const ValueKey('netmic-auto'),
        contentPadding: EdgeInsets.zero,
        title: const Text('Accept senders without asking'),
        subtitle: const Text('Anyone with the code can then send.'),
        value: auto,
        onChanged: (v) => set('autoAccept', v),
      ),
      const Text(
        'On the other device (phone, tablet or computer): open Vipad (the app, or vipad-five.vercel.app in a '
        'browser) › Tools › Vipad Link › Send, type this code or scan it, pick the microphone and tap Connect and '
        'send. Then tap Accept here. Its sound appears in the Audio Mixer with this source\'s name. Pairing needs '
        'the internet.',
        style: TextStyle(color: ObsColors.textDim, fontSize: 12),
      ),
    ];
  }

  List<Widget> _vban(NetworkMicService svc, NetworkMicFeed feed, void Function(String, Object) set) {
    final addr = _addresses.isEmpty ? '<tablet IP>' : _addresses.join('  or  ');
    final status = feed.status == 'off'
        ? 'Put this source on Program or Preview to listen.'
        : svc.vbanError ??
            (feed.hearing
                ? 'Receiving ${feed.from} · ${feed.format}'
                : 'Listening on UDP port ${svc.vbanPort}… nothing received yet');
    return [
      SelectableText(
        'This tablet: $addr (port ${svc.vbanPort})',
        key: const ValueKey('netmic-vban-address'),
        style: const TextStyle(fontWeight: FontWeight.w600),
      ),
      const SizedBox(height: 4),
      Text(
        status,
        key: const ValueKey('netmic-vban-status'),
        style: TextStyle(
          color: svc.vbanError != null ? ObsColors.warn : (feed.hearing ? ObsColors.ok : ObsColors.textDim),
        ),
      ),
      const SizedBox(height: 8),
      TextField(
        key: const ValueKey('netmic-vban-stream'),
        controller: _stream,
        decoration: const InputDecoration(labelText: 'Only this stream name (optional)', hintText: 'Any stream'),
        onSubmitted: (v) => set('stream', v.trim()),
      ),
      const SizedBox(height: 8),
      const Text(
        'Vipad desktop app: Tools › Vipad Link › VBAN › Send to VBAN: type this tablet\'s IP as the Destination, '
        'Source: My microphone, then Start sending. Voicemeeter or VBAN Talkie: an outgoing VBAN stream to this IP, '
        'port 6980. Same Wi-Fi; no internet needed.',
        style: TextStyle(color: ObsColors.textDim, fontSize: 12),
      ),
    ];
  }
}
