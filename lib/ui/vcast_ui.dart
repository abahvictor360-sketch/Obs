import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../app_scope.dart';
import '../core/models.dart';
import '../vcast/vcast_cast.dart';
import '../vcast/vcast_caster.dart';
import '../vcast/vcast_receiver.dart';
import '../vcast/vcast_sender.dart';
import 'about.dart';
import 'theme.dart';

/// Program long-press / Tools › Cast to a TV (Vcast). [web] turns the link
/// for web browsers on (Tools › Show Program in a Web Browser).
Future<void> showVcastCastSheet(BuildContext context, {bool web = false}) => showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => VcastCastSheet(web: web),
    );

class VcastCastSheet extends StatefulWidget {
  const VcastCastSheet({super.key, this.web = false});

  final bool web;

  @override
  State<VcastCastSheet> createState() => _VcastCastSheetState();
}

class _VcastCastSheetState extends State<VcastCastSheet> {
  final _ip = TextEditingController();
  VcastCaster? _caster;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_caster == null) {
      _caster = AppScope.of(context).output.vcast;
      if (widget.web && !_caster!.linkOn) _caster!.setLink(true);
      if (!widget.web && !_caster!.searching) _caster!.search();
    }
  }

  @override
  void dispose() {
    _ip.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = _caster!;
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.9),
        child: ListenableBuilder(
          listenable: Listenable.merge([c, AppScope.of(context).output, AppScope.of(context).studio]),
          builder: (context, _) {
            final size = AppScope.of(context).output.encoderConfig;
            final n = c.playing.length;
            final status = !c.active
                ? 'Pick a TV on this network.'
                : 'Casting${n > 0 ? ' to $n TV${n == 1 ? '' : 's'}' : ''}'
                    '${c.linkOn ? '${n > 0 ? ' and' : ''} on the web link' : ''} · '
                    '${c.viewers} watching';
            final web = [
              SwitchListTile(
                key: const ValueKey('vcast-link'),
                contentPadding: EdgeInsets.zero,
                title: const Text('Watch in a web browser, VLC or Kodi'),
                subtitle: const Text('Any screen on this Wi-Fi: a laptop, phone, tablet, smart-TV browser or '
                    'projector PC opens the link and shows the Program full screen. Nothing to install.'),
                value: c.linkOn,
                onChanged: (v) => c.setLink(v),
              ),
              if (c.active) _links(c),
            ];
            return ListView(
              key: const ValueKey('vcast-cast-sheet'),
              shrinkWrap: true,
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
              children: [
                const Text('Cast Program to a TV (Vcast)', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600)),
                const SizedBox(height: 4),
                Text(status,
                    key: const ValueKey('vcast-cast-status'),
                    style: TextStyle(color: c.active ? ObsColors.ok : ObsColors.textDim)),
                if (c.active) vcastSoundLine(context),
                if (c.error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(c.error!, style: const TextStyle(color: ObsColors.warn)),
                  ),
                if (widget.web) ...[const SizedBox(height: 8), ...web, const Divider(height: 32)],
                const SizedBox(height: 12),
                Row(children: [
                  const Expanded(child: Text('TVs on this network', style: TextStyle(fontWeight: FontWeight.w600))),
                  TextButton.icon(
                    key: const ValueKey('vcast-search'),
                    onPressed: c.searching ? null : () => c.search(),
                    icon: c.searching
                        ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.refresh),
                    label: Text(c.searching ? 'Searching…' : 'Search for TVs'),
                  ),
                ]),
                if (c.devices.isEmpty && !c.searching)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 8),
                    child: Text(
                      'No TVs found yet. Turn the TV on, check its "screen share" / DLNA / media renderer option is '
                      'on and that it is on the same Wi-Fi, or add it by IP below.',
                      style: TextStyle(color: ObsColors.textDim),
                    ),
                  ),
                for (final d in c.devices) _tvRow(c, d),
                const SizedBox(height: 8),
                Row(children: [
                  Expanded(
                    child: TextField(
                      key: const ValueKey('vcast-add-ip'),
                      controller: _ip,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(labelText: 'Add a TV by IP address', hintText: '192.168.1.40'),
                      onSubmitted: (v) => v.trim().isEmpty ? null : c.search(ip: v.trim()),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.tonal(
                    onPressed: c.searching || _ip.text.trim().isEmpty ? null : () => c.search(ip: _ip.text.trim()),
                    child: const Text('Add'),
                  ),
                ]),
                const Divider(height: 32),
                if (!widget.web) ...web,
                if (c.active && size != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      'Picture: ${size.width}x${size.height}, 16:9 like the TV, so it fills the whole screen.',
                      key: const ValueKey('vcast-picture'),
                      style: const TextStyle(fontSize: 13),
                    ),
                  ),
                const SizedBox(height: 8),
                const Text(
                  'Edges cut off on the TV, or black bars? Set the TV\'s picture size to "Fit to screen", '
                  '"Screen Fit" (Samsung), "Just Scan" (LG), "Full pixel" (Sony) or turn Overscan off. '
                  'The Vcast TV app always shows the whole picture.',
                  key: ValueKey('vcast-fit-tip'),
                  style: TextStyle(fontSize: 12),
                ),
                const SizedBox(height: 8),
                const Text(
                  'Works with smart TVs that play DLNA (most Samsung, LG, Sony, Philips, Panasonic, Hisense, TCL), '
                  'Android TV / Google TV / Fire TV with the free Vcast TV app, Kodi, Xbox and many AV receivers. '
                  'Cast to several TVs at once. Delay: about 1 second with the Vcast TV app; smart TVs add their own '
                  'buffer, often 2-4 seconds. TVs, browsers and OBS get Full HD (1920x1080), which fills a TV screen; '
                  'while casting, a stream or recording is Full HD too. A cast started during a stream gets the '
                  'stream\'s size until the stream ends.',
                  style: TextStyle(color: ObsColors.textDim, fontSize: 12),
                ),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    style: TextButton.styleFrom(padding: EdgeInsets.zero),
                    icon: const Icon(Icons.open_in_new, size: 16),
                    label: const Text('Vcast TV app for Android TV'),
                    onPressed: () => openWebsite('abahvictor360-sketch.github.io/Vcast/tv'),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _links(VcastCaster c) {
    final hosts = c.addresses.isEmpty ? <String?>[null] : c.addresses;
    Widget link(String label, String url, String key) => Row(children: [
          SizedBox(width: 96, child: Text(label, style: const TextStyle(color: ObsColors.textDim, fontSize: 12))),
          Expanded(
            child: SelectableText(url, key: ValueKey(key), style: const TextStyle(fontFamily: 'monospace')),
          ),
          IconButton(
            tooltip: 'Copy',
            icon: const Icon(Icons.copy, size: 18),
            onPressed: () => Clipboard.setData(ClipboardData(text: url)),
          ),
        ]);
    return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Container(
        color: Colors.white,
        padding: const EdgeInsets.all(6),
        child: QrImageView(key: const ValueKey('vcast-web-qr'), data: c.webUrl(hosts.first), size: 112),
      ),
      const SizedBox(width: 12),
      Expanded(
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          for (final a in hosts) link('Web browser', c.webUrl(a), 'vcast-web-url-$a'),
          for (final a in hosts) link('VLC / Kodi', c.url(a), 'vcast-url-$a'),
          const Text(
            'Phones and tablets: scan the code. On a TV or computer, type the web address into its browser; '
            'press Full screen. Tap for sound (browsers start muted).',
            style: TextStyle(color: ObsColors.textDim, fontSize: 12),
          ),
        ]),
      ),
    ]);
  }

  Widget _tvRow(VcastCaster c, DlnaDevice d) {
    final on = c.playing.containsKey(d.udn);
    return ListTile(
      key: ValueKey('vcast-tv-${d.udn}'),
      contentPadding: EdgeInsets.zero,
      leading: Icon(on ? Icons.cast_connected : Icons.tv, color: on ? ObsColors.ok : null),
      title: Text(d.name),
      subtitle: Text([d.manufacturer, d.model, d.ip].where((s) => s.isNotEmpty).join(' · '),
          style: const TextStyle(color: ObsColors.textDim, fontSize: 12)),
      trailing: on
          ? OutlinedButton.icon(
              key: ValueKey('vcast-stop-${d.udn}'),
              icon: const Icon(Icons.stop),
              label: const Text('Stop'),
              onPressed: () => c.stopCasting(d),
            )
          : FilledButton.icon(
              key: ValueKey('vcast-cast-${d.udn}'),
              icon: const Icon(Icons.cast),
              label: const Text('Cast'),
              onPressed: () => c.castTo(d),
            ),
    );
  }
}

/// Properties of a "Vcast Screen Receiver" source.
class VcastReceiverSettings extends StatefulWidget {
  const VcastReceiverSettings({super.key, required this.source});

  final Source source;

  @override
  State<VcastReceiverSettings> createState() => _VcastReceiverSettingsState();
}

class _VcastReceiverSettingsState extends State<VcastReceiverSettings> {
  late final _name = TextEditingController(text: widget.source.settings['receiverName'] as String? ?? 'OBSpad');
  List<String> _addresses = const [];

  @override
  void initState() {
    super.initState();
    localIpv4Addresses().then((a) {
      if (mounted) setState(() => _addresses = a);
    });
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    final service = scope.liveInputs.vcast;
    if (!service.supported) {
      return const Text('Vcast works in the Android and iPad apps.', style: TextStyle(color: ObsColors.warn));
    }
    return ListenableBuilder(
      listenable: service,
      builder: (context, _) {
        final feed = service.feed(widget.source.id);
        final port = feed?.port ?? 0;
        final status = switch (feed?.state) {
          null => 'Shown on Program or Preview to receive',
          VcastReceiverState.waiting => feed!.message ?? 'Waiting for a phone to cast',
          VcastReceiverState.live => feed!.message ??
              'Receiving from ${feed.device ?? feed.from}'
                  '${feed.width > 0 ? ' · ${feed.width}x${feed.height}' : ''}',
        };
        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(status,
              key: const ValueKey('vcast-rx-status'),
              style: TextStyle(color: feed?.state == VcastReceiverState.live ? ObsColors.ok : ObsColors.textDim)),
          if (service.discoveryError != null)
            Text(service.discoveryError!, style: const TextStyle(color: ObsColors.warn, fontSize: 12)),
          const SizedBox(height: 12),
          TextField(
            key: const ValueKey('vcast-rx-name'),
            controller: _name,
            decoration: const InputDecoration(labelText: 'Name phones see', helperText: 'Pick this name in the Vcast app'),
            onSubmitted: (v) => scope.studio.updateSourceSettings(widget.source.id, {'receiverName': v.trim()}),
          ),
          if (port > 0) ...[
            const SizedBox(height: 12),
            SelectableText(
              'Address for the app: ${_addresses.isEmpty ? '<tablet IP>:$port' : _addresses.map((a) => '$a:$port').join('  or  ')}',
              key: const ValueKey('vcast-rx-address'),
            ),
          ],
          const SizedBox(height: 12),
          const Text(
            'On the Android phone or tablet: install the free Vcast app, open it and tap this name. Its screen '
            'and sound appear here, like casting to a TV; a new phone replaces the current one. Not listed? Type '
            'the address above into the app. Both devices must be on the same Wi-Fi (or the phone\'s hotspot).',
            style: TextStyle(color: ObsColors.textDim, fontSize: 13),
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              style: TextButton.styleFrom(padding: EdgeInsets.zero),
              icon: const Icon(Icons.open_in_new, size: 16),
              label: const Text('Get the Vcast app'),
              onPressed: () => openWebsite('github.com/abahvictor360-sketch/Vcast/releases/latest'),
            ),
          ),
        ]);
      },
    );
  }
}

/// What sound goes with the picture: the Audio Mixer, as when streaming.
Widget vcastSoundLine(BuildContext context) {
  final studio = AppScope.of(context).studio;
  final mics = studio.collection.sources.where((s) => s.type == SourceType.audioInput).toList();
  final (text, warn) = mics.isEmpty
      ? ('No microphone: add a Mic/Aux source to send your voice with the picture.', true)
      : mics.first.muted
          ? ('Microphone muted in the Audio Mixer: unmute ${mics.first.name} to send your voice.', true)
          : ('Sound: ${mics.first.name} and video sound, as set in the Audio Mixer.', false);
  return Padding(
    padding: const EdgeInsets.only(top: 6),
    child: Row(children: [
      Icon(warn ? Icons.mic_off : Icons.mic, size: 16, color: warn ? ObsColors.warn : ObsColors.ok),
      const SizedBox(width: 6),
      Expanded(
        child: Text(text,
            key: const ValueKey('vcast-sound'),
            style: TextStyle(fontSize: 13, color: warn ? ObsColors.warn : ObsColors.textDim)),
      ),
    ]),
  );
}


/// Tools › Send Program to OBS (Vcast): OBS Studio on a computer shows the
/// Program in a "Vcast Screen Receiver" source, with its sound.
Future<void> showVcastSendSheet(BuildContext context) => showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => const VcastSendSheet(),
    );

class VcastSendSheet extends StatefulWidget {
  const VcastSendSheet({super.key});

  @override
  State<VcastSendSheet> createState() => _VcastSendSheetState();
}

class _VcastSendSheetState extends State<VcastSendSheet> {
  final _ip = TextEditingController();
  VcastSender? _sender;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_sender == null) {
      _sender = AppScope.of(context).output.vcastSender;
      if (!_sender!.searching) _sender!.search();
    }
  }

  @override
  void dispose() {
    _ip.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = _sender!;
    final scope = AppScope.of(context);
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.9),
        child: ListenableBuilder(
          listenable: Listenable.merge([c, scope.output, scope.studio]),
          builder: (context, _) {
            final size = scope.output.encoderConfig;
            final n = c.connected;
            final status = !c.active
                ? 'Pick the OBS to send to. It must be on this Wi-Fi.'
                : n == 0
                    ? 'Connecting…'
                    : 'Sending to ${n == 1 ? c.links.values.firstWhere((l) => l.state == VcastSendState.sending).remoteName : '$n OBS'}'
                        '${size != null ? ' · ${size.width}x${size.height}' : ''}';
            return ListView(
              key: const ValueKey('vcast-send-sheet'),
              shrinkWrap: true,
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
              children: [
                const Text('Send Program to OBS (Vcast)', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600)),
                const SizedBox(height: 4),
                Text(status,
                    key: const ValueKey('vcast-send-status'),
                    style: TextStyle(color: n > 0 ? ObsColors.ok : ObsColors.textDim)),
                if (c.active) vcastSoundLine(context),
                if (c.error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(c.error!, style: const TextStyle(color: ObsColors.warn)),
                  ),
                const SizedBox(height: 12),
                Row(children: [
                  const Expanded(
                      child: Text('OBS on this network', style: TextStyle(fontWeight: FontWeight.w600))),
                  TextButton.icon(
                    key: const ValueKey('vcast-send-search'),
                    onPressed: c.searching ? null : () => c.search(),
                    icon: c.searching
                        ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.refresh),
                    label: Text(c.searching ? 'Searching…' : 'Search'),
                  ),
                ]),
                if (c.receivers.isEmpty && !c.searching)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 8),
                    child: Text(
                      'No OBS found yet. In OBS, add a "Vcast Screen Receiver" source and put it on Program or '
                      'Preview; allow OBS through the computer\'s firewall; or type its address below.',
                      style: TextStyle(color: ObsColors.textDim),
                    ),
                  ),
                for (final r in c.receivers) _row(c, r),
                const SizedBox(height: 8),
                Row(children: [
                  Expanded(
                    child: TextField(
                      key: const ValueKey('vcast-send-ip'),
                      controller: _ip,
                      keyboardType: TextInputType.url,
                      decoration: const InputDecoration(
                          labelText: 'OBS address', hintText: '192.168.1.20 or 192.168.1.20:48690'),
                      onSubmitted: (v) => v.trim().isEmpty ? null : c.search(ip: v.trim()),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.tonal(
                    onPressed: c.searching ? null : () => _ip.text.trim().isEmpty ? null : c.search(ip: _ip.text.trim()),
                    child: const Text('Add'),
                  ),
                ]),
                const SizedBox(height: 12),
                const Text(
                  'On the computer: install Vcast for OBS (free), restart OBS, then add a source: + › Vcast Screen '
                  'Receiver. OBSpad sends its Program and sound (as in the Audio Mixer) in Full HD with little delay, '
                  'and reconnects by itself if the Wi-Fi drops. The receiver\'s properties in '
                  'OBS show its address. Send to several OBS at once.',
                  style: TextStyle(color: ObsColors.textDim, fontSize: 12),
                ),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    style: TextButton.styleFrom(padding: EdgeInsets.zero),
                    icon: const Icon(Icons.open_in_new, size: 16),
                    label: const Text('Get Vcast for OBS'),
                    onPressed: () => openWebsite('github.com/abahvictor360-sketch/Vcast/releases/latest'),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _row(VcastSender c, VcastReceiverInfo r) {
    final l = c.links[r.key];
    final on = l != null;
    final sub = [
      '${r.ip}:${r.port}',
      if (l != null)
        switch (l.state) {
          VcastSendState.sending => 'sending',
          VcastSendState.connecting => 'connecting…',
          VcastSendState.retrying => l.message ?? 'reconnecting…',
        },
    ].join(' · ');
    return ListTile(
      key: ValueKey('vcast-obs-${r.key}'),
      contentPadding: EdgeInsets.zero,
      leading: Icon(on ? Icons.cast_connected : Icons.desktop_windows_outlined,
          color: l?.state == VcastSendState.sending ? ObsColors.ok : (l != null ? ObsColors.warn : null)),
      title: Text(r.name),
      subtitle: Text(sub,
          style: TextStyle(
              color: l?.state == VcastSendState.retrying ? ObsColors.warn : ObsColors.textDim, fontSize: 12)),
      trailing: on
          ? OutlinedButton.icon(
              key: ValueKey('vcast-send-stop-${r.key}'),
              icon: const Icon(Icons.stop),
              label: const Text('Stop'),
              onPressed: () => c.stopSending(r),
            )
          : FilledButton.icon(
              key: ValueKey('vcast-send-${r.key}'),
              icon: const Icon(Icons.send),
              label: const Text('Send'),
              onPressed: () => c.sendTo(r),
            ),
    );
  }
}
