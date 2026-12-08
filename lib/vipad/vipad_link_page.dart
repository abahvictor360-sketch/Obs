// The hidden page that makes OBSpad a Vipad Link sender: it joins a Vipad
// receiver by its 6-letter code exactly like Vipad's own "Send" side
// (src/link/store.ts and protocol.ts in the Vipad repo): signalling on the
// Supabase Realtime broadcast channel "vipad-link:<CODE>", then WebRTC with
// Opus, carrying the Program's mix that OBSpad pushes in (instead of a mic).

/// Vipad Link's signalling service (Vipad src/link/signal.ts; a publishable key).
const kVipadSupabaseUrl = 'https://geievghydjqlszwcmhdy.supabase.co';
const kVipadSupabaseKey = 'sb_publishable_LIdtJQeWwQjHEz5s_mZvMA__jUmgZKd';

/// The realtime client Vipad uses, bundled (assets/vipad/realtime-js.min.js:
/// the same version, so the same wire protocol, and no CDN needed).
const kRealtimeAsset = 'assets/vipad/realtime-js.min.js';

/// [realtimeJs]: the bundled client (window.VipadRealtime); not needed for
/// the BroadcastChannel signalling the tests use.
String vipadLinkSenderPage({String realtimeJs = ''}) => r'''<!doctype html>
<html><head><meta charset="utf-8"><title>OBSpad · Vipad Link</title></head>
<body>
<script>__RTCODE__</script>
<script>
(function () {
'use strict';
const SUPABASE_URL = '__URL__', SUPABASE_KEY = '__KEY__';
const QUALITY = { voice: { channels: 1, kbps: 64 }, music: { channels: 2, kbps: 128 }, hifi: { channels: 2, kbps: 256 } };
const me = Math.random().toString(36).slice(2, 10);
let signal = null, pc = null, hostId = null, pendingIce = [], opts = null, helloTimer = null;
let ctx = null, node = null, dest = null, status = 'idle';
window.__status = [];

function report(s, extra) {
  status = s;
  const m = Object.assign({ status: s }, extra || {});
  window.__status.push(m);
  try { window.flutter_inappwebview && window.flutter_inappwebview.callHandler('vipadLink', JSON.stringify(m)); } catch (e) {}
}

// ---- signalling: Supabase Realtime broadcast (or BroadcastChannel for tests)
async function openSignal(room, kind) {
  if (kind === 'local') {
    const bc = new BroadcastChannel('vipad-link-' + room);
    let cb = () => {};
    bc.onmessage = (e) => cb(e.data);
    return { send: (m) => bc.postMessage(m), onMessage: (f) => (cb = f), close: () => bc.close() };
  }
  if (!window.VipadRealtime) throw new Error('Vipad Link is not available in this build.');
  const { RealtimeClient } = window.VipadRealtime;
  const client = new RealtimeClient(SUPABASE_URL.replace('https', 'wss') + '/realtime/v1', { params: { apikey: SUPABASE_KEY } });
  const channel = client.channel('vipad-link:' + room, { config: { broadcast: { self: false, ack: false } } });
  let cb = () => {};
  const queue = [];
  let ready = false;
  channel.on('broadcast', { event: 'signal' }, ({ payload }) => cb(payload));
  await new Promise((resolve, reject) => {
    const t = setTimeout(() => reject(new Error('Could not reach the Vipad Link service. Check the internet connection.')), 12000);
    channel.subscribe((st) => {
      if (st === 'SUBSCRIBED') {
        clearTimeout(t); ready = true;
        for (const m of queue.splice(0)) channel.send({ type: 'broadcast', event: 'signal', payload: m });
        resolve();
      } else if (st === 'CHANNEL_ERROR' || st === 'TIMED_OUT') {
        clearTimeout(t); reject(new Error('The Vipad Link service refused the connection.'));
      }
    });
  });
  return {
    send: (m) => (ready ? channel.send({ type: 'broadcast', event: 'signal', payload: m }) : queue.push(m)),
    onMessage: (f) => (cb = f),
    close: () => { channel.unsubscribe(); client.disconnect(); },
  };
}

function iceServers(turn) {
  const s = [{ urls: ['stun:stun.l.google.com:19302', 'stun:stun1.l.google.com:19302', 'stun:stun.cloudflare.com:3478'] }];
  if (turn && turn.url) s.push({ urls: turn.url, username: turn.username, credential: turn.credential });
  return s;
}

// Same Opus tuning as Vipad: stereo, bitrate, in-band FEC, no DTX, 10 ms frames.
function tuneOpus(sdp, q, lowLatency) {
  const m = sdp.match(/a=rtpmap:(\d+) opus\/48000\/2/i);
  if (!m) return sdp;
  const pt = m[1], Q = QUALITY[q];
  const params = { minptime: lowLatency ? '10' : '20', useinbandfec: '1', usedtx: '0', stereo: Q.channels === 2 ? '1' : '0',
    'sprop-stereo': Q.channels === 2 ? '1' : '0', maxaveragebitrate: String(Q.kbps * 1000), maxplaybackrate: '48000' };
  const re = new RegExp('a=fmtp:' + pt + ' ([^\\r\\n]*)');
  const existing = sdp.match(re);
  const merged = {};
  if (existing) for (const kv of existing[1].split(';')) { const [k, v] = kv.trim().split('='); if (k) merged[k] = v || ''; }
  Object.assign(merged, params);
  const line = 'a=fmtp:' + pt + ' ' + Object.entries(merged).map(([k, v]) => k + '=' + v).join(';');
  let out = existing ? sdp.replace(re, line) : sdp.replace(m[0], m[0] + '\r\n' + line);
  if (lowLatency && !/a=ptime:/.test(out)) out = out.replace(m[0], m[0] + '\r\na=ptime:10');
  return out;
}

// ---- audio: OBSpad pushes the Program mix; a worklet plays it into a WebRTC track
const WORKLET = `
class ObspadFeed extends AudioWorkletProcessor {
  constructor() {
    super();
    this.size = sampleRate * 2; this.ring = [new Float32Array(this.size), new Float32Array(this.size)];
    this.w = 0; this.r = 0; this.started = false; this.target = Math.round(sampleRate * 0.04);
    this.port.onmessage = (e) => {
      const { samples, channels, rate } = e.data;
      const ratio = rate / sampleRate, frames = Math.floor(samples.length / channels / ratio);
      for (let i = 0; i < frames; i++) {
        const j = Math.min(Math.floor(i * ratio), samples.length / channels - 1);
        const l = samples[j * channels], r = channels > 1 ? samples[j * channels + 1] : l;
        this.ring[0][this.w % this.size] = l; this.ring[1][this.w % this.size] = r; this.w++;
      }
      // Too far behind (the page was busy): jump ahead to keep the delay short.
      if (this.w - this.r > this.target * 5) this.r = this.w - this.target;
    };
  }
  process(_, outputs) {
    const out = outputs[0];
    if (!this.started && this.w - this.r >= this.target) this.started = true;
    for (let i = 0; i < out[0].length; i++) {
      let l = 0, r = 0;
      if (this.started && this.r < this.w) { l = this.ring[0][this.r % this.size]; r = this.ring[1][this.r % this.size]; this.r++; }
      else this.started = false;
      out[0][i] = l; if (out[1]) out[1][i] = r;
    }
    return true;
  }
}
registerProcessor('obspad-feed', ObspadFeed);`;

async function ensureAudio() {
  if (ctx) return;
  ctx = new AudioContext({ sampleRate: 48000, latencyHint: 'interactive' });
  const url = URL.createObjectURL(new Blob([WORKLET], { type: 'application/javascript' }));
  await ctx.audioWorklet.addModule(url);
  node = new AudioWorkletNode(ctx, 'obspad-feed', { numberOfInputs: 0, outputChannelCount: [2] });
  dest = ctx.createMediaStreamDestination();
  dest.channelCount = 2;
  node.connect(dest);
  if (ctx.state === 'suspended') await ctx.resume().catch(() => {});
}

/** OBSpad pushes interleaved 16-bit PCM, base64. */
window.vipadPush = function (b64, channels, rate) {
  if (!node) return;
  const bin = atob(b64), n = bin.length >> 1, f = new Float32Array(n);
  for (let i = 0; i < n; i++) {
    let v = bin.charCodeAt(i * 2) | (bin.charCodeAt(i * 2 + 1) << 8);
    if (v >= 0x8000) v -= 0x10000;
    f[i] = v / 32768;
  }
  node.port.postMessage({ samples: f, channels, rate }, [f.buffer]);
  if (ctx.state === 'suspended') ctx.resume().catch(() => {});
};

async function onMessage(m) {
  if (m.to && m.to !== me) return;
  if (m.type === 'welcome') {
    hostId = m.from;
    clearInterval(helloTimer);
    report('connecting', { host: m.host });
    if (pc) pc.close();
    pc = new RTCPeerConnection({ iceServers: iceServers(opts.turn) });
    pc.onicecandidate = (e) => e.candidate && signal.send({ type: 'ice', from: me, to: m.from, candidate: e.candidate.toJSON() });
    for (const t of dest.stream.getAudioTracks()) pc.addTrack(t, dest.stream);
    pc.onconnectionstatechange = () => {
      const st = pc.connectionState;
      if (st === 'connected') report('live', { host: m.host });
      else if (st === 'disconnected') report('reconnecting', { host: m.host });
      else if (st === 'failed') report('error', { error: 'The connection failed. If the devices are on different networks, a TURN relay is needed (Vipad Settings › Vipad Link).' });
    };
    const offer = await pc.createOffer();
    offer.sdp = tuneOpus(offer.sdp || '', opts.quality, opts.lowLatency);
    await pc.setLocalDescription(offer);
    const sender = pc.getSenders()[0];
    if (sender) {
      const p = sender.getParameters();
      p.encodings = p.encodings && p.encodings.length ? p.encodings : [{}];
      p.encodings[0].maxBitrate = QUALITY[opts.quality].kbps * 1000;
      p.encodings[0].priority = 'high';
      p.encodings[0].networkPriority = 'high';
      await sender.setParameters(p).catch(() => {});
    }
    signal.send({ type: 'offer', from: me, to: m.from, sdp: offer.sdp });
  } else if (m.type === 'answer' && pc) {
    await pc.setRemoteDescription({ type: 'answer', sdp: m.sdp });
    for (const c of pendingIce.splice(0)) await pc.addIceCandidate(c).catch(() => {});
  } else if (m.type === 'ice') {
    if (pc && pc.remoteDescription) await pc.addIceCandidate(m.candidate).catch(() => {});
    else pendingIce.push(m.candidate);
  } else if (m.type === 'reject') {
    leave(false);
    report('error', { error: m.reason || 'The receiver declined.' });
  } else if (m.type === 'bye' && m.from === hostId) {
    leave(false);
    report('ended', { error: 'The receiver stopped.' });
  }
}

/** opts: {code, name, quality, lowLatency, signal, turn} */
window.vipadStart = async function (o) {
  leave(false);
  opts = Object.assign({ name: 'OBSpad', quality: 'music', lowLatency: true, signal: 'supabase' }, o);
  report('starting');
  try {
    await ensureAudio();
    signal = await openSignal(opts.code, opts.signal);
    signal.onMessage((m) => { onMessage(m).catch((e) => report('error', { error: String(e && e.message || e) })); });
    const hello = () => signal && signal.send({ type: 'hello', from: me, name: opts.name, device: 'Tablet', quality: opts.quality, lowLatency: opts.lowLatency });
    hello();
    // Repeat until the receiver answers (it may open the code a moment later).
    helloTimer = setInterval(() => { if (status === 'waiting') hello(); }, 3000);
    report('waiting');
  } catch (e) {
    leave(false);
    report('error', { error: String(e && e.message || e) });
  }
};

function leave(bye) {
  clearInterval(helloTimer);
  if (bye && signal && hostId) signal.send({ type: 'bye', from: me, to: hostId });
  if (pc) pc.close();
  pc = null; hostId = null; pendingIce = [];
  if (signal) signal.close();
  signal = null;
}
window.vipadStop = function () { leave(true); report('idle'); };
report('ready');
})();
</script>
</body></html>'''
    .replaceAll('__URL__', kVipadSupabaseUrl)
    .replaceAll('__KEY__', kVipadSupabaseKey)
    // Last, so nothing inside the library is replaced.
    .replaceFirst('__RTCODE__', realtimeJs);

/// The hidden page that makes OBSpad a Vipad Link *receiver*, like Vipad's
/// "Receive" side (src/link/store.ts, onHostMessage): senders (Vipad's Send
/// tab on a phone or computer, with its microphone) join with [code], OBSpad
/// accepts them, and their mixed sound comes back to OBSpad as 16-bit PCM.
String vipadLinkReceiverPage({String realtimeJs = ''}) => r'''<!doctype html>
<html><head><meta charset="utf-8"><title>OBSpad · Vipad Link receiver</title></head>
<body>
<script>__RTCODE__</script>
<script>
(function () {
'use strict';
const SUPABASE_URL = '__URL__', SUPABASE_KEY = '__KEY__';
const QUALITY = { voice: { channels: 1, kbps: 64 }, music: { channels: 2, kbps: 128 }, hifi: { channels: 2, kbps: 256 } };
const me = Math.random().toString(36).slice(2, 10);
let signal = null, opts = null, ctx = null, mix = null, tap = null;
const guests = new Map(); // id -> {id, name, device, quality, lowLatency, status, pc, pendingIce, holder, src}
window.__status = [];
window.__rx = { blocks: 0, peak: 0 };

function post(m) {
  window.__status.push(m);
  try { window.flutter_inappwebview && window.flutter_inappwebview.callHandler('vipadRx', JSON.stringify(m)); } catch (e) {}
}
function report() {
  post({ type: 'guests', guests: [...guests.values()].map((g) => ({ id: g.id, name: g.name, device: g.device, quality: g.quality, status: g.status })) });
}

async function openSignal(room, kind) {
  if (kind === 'local') {
    const bc = new BroadcastChannel('vipad-link-' + room);
    let cb = () => {};
    bc.onmessage = (e) => cb(e.data);
    return { send: (m) => bc.postMessage(m), onMessage: (f) => (cb = f), close: () => bc.close() };
  }
  if (!window.VipadRealtime) throw new Error('Vipad Link is not available in this build.');
  const { RealtimeClient } = window.VipadRealtime;
  const client = new RealtimeClient(SUPABASE_URL.replace('https', 'wss') + '/realtime/v1', { params: { apikey: SUPABASE_KEY } });
  const channel = client.channel('vipad-link:' + room, { config: { broadcast: { self: false, ack: false } } });
  let cb = () => {};
  const queue = [];
  let ready = false;
  channel.on('broadcast', { event: 'signal' }, ({ payload }) => cb(payload));
  await new Promise((resolve, reject) => {
    const t = setTimeout(() => reject(new Error('Could not reach the Vipad Link service. Check the internet connection.')), 12000);
    channel.subscribe((st) => {
      if (st === 'SUBSCRIBED') {
        clearTimeout(t); ready = true;
        for (const m of queue.splice(0)) channel.send({ type: 'broadcast', event: 'signal', payload: m });
        resolve();
      } else if (st === 'CHANNEL_ERROR' || st === 'TIMED_OUT') {
        clearTimeout(t); reject(new Error('The Vipad Link service refused the connection.'));
      }
    });
  });
  return {
    send: (m) => (ready ? channel.send({ type: 'broadcast', event: 'signal', payload: m }) : queue.push(m)),
    onMessage: (f) => (cb = f),
    close: () => { channel.unsubscribe(); client.disconnect(); },
  };
}

function iceServers(turn) {
  const s = [{ urls: ['stun:stun.l.google.com:19302', 'stun:stun1.l.google.com:19302', 'stun:stun.cloudflare.com:3478'] }];
  if (turn && turn.url) s.push({ urls: turn.url, username: turn.username, credential: turn.credential });
  return s;
}

function tuneOpus(sdp, q, lowLatency) {
  const m = sdp.match(/a=rtpmap:(\d+) opus\/48000\/2/i);
  if (!m || !QUALITY[q]) return sdp;
  const pt = m[1], Q = QUALITY[q];
  const params = { minptime: lowLatency ? '10' : '20', useinbandfec: '1', usedtx: '0', stereo: Q.channels === 2 ? '1' : '0',
    'sprop-stereo': Q.channels === 2 ? '1' : '0', maxaveragebitrate: String(Q.kbps * 1000), maxplaybackrate: '48000' };
  const re = new RegExp('a=fmtp:' + pt + ' ([^\\r\\n]*)');
  const existing = sdp.match(re);
  const merged = {};
  if (existing) for (const kv of existing[1].split(';')) { const [k, v] = kv.trim().split('='); if (k) merged[k] = v || ''; }
  Object.assign(merged, params);
  const line = 'a=fmtp:' + pt + ' ' + Object.entries(merged).map(([k, v]) => k + '=' + v).join(';');
  let out = existing ? sdp.replace(re, line) : sdp.replace(m[0], m[0] + '\r\n' + line);
  if (lowLatency && !/a=ptime:/.test(out)) out = out.replace(m[0], m[0] + '\r\na=ptime:10');
  return out;
}

// ---- the senders' sound, mixed, back to OBSpad in 20 ms blocks of 16-bit PCM
const WORKLET = `
class ObspadTap extends AudioWorkletProcessor {
  constructor() { super(); this.block = 960; this.buf = new Int16Array(this.block * 2); this.n = 0; }
  process(inputs) {
    const inp = inputs[0];
    const len = inp && inp.length ? inp[0].length : 128;
    for (let i = 0; i < len; i++) {
      for (let c = 0; c < 2; c++) {
        const ch = inp && inp.length ? (inp[c] || inp[0]) : null;
        const v = ch ? Math.max(-1, Math.min(1, ch[i])) : 0;
        this.buf[this.n * 2 + c] = v < 0 ? v * 32768 : v * 32767;
      }
      if (++this.n === this.block) { this.port.postMessage(this.buf, [this.buf.buffer]); this.buf = new Int16Array(this.block * 2); this.n = 0; }
    }
    return true;
  }
}
registerProcessor('obspad-tap', ObspadTap);`;

async function ensureAudio() {
  if (ctx) return;
  ctx = new AudioContext({ sampleRate: 48000, latencyHint: 'interactive' });
  const url = URL.createObjectURL(new Blob([WORKLET], { type: 'application/javascript' }));
  await ctx.audioWorklet.addModule(url);
  mix = ctx.createGain();
  tap = new AudioWorkletNode(ctx, 'obspad-tap', { numberOfInputs: 1, numberOfOutputs: 0, channelCount: 2, channelCountMode: 'explicit' });
  mix.connect(tap);
  tap.port.onmessage = (e) => {
    const pcm = e.data;
    if (!guests.size) return;
    let peak = 0;
    for (let i = 0; i < pcm.length; i += 8) peak = Math.max(peak, Math.abs(pcm[i]));
    window.__rx.blocks++;
    window.__rx.peak = Math.max(window.__rx.peak, peak / 32768);
    let s = '';
    const u8 = new Uint8Array(pcm.buffer);
    for (let i = 0; i < u8.length; i += 4096) s += String.fromCharCode.apply(null, u8.subarray(i, i + 4096));
    try { window.flutter_inappwebview && window.flutter_inappwebview.callHandler('vipadPcm', btoa(s), 2, 48000); } catch (err) {}
  };
  if (ctx.state === 'suspended') await ctx.resume().catch(() => {});
}

function drop(id) {
  const g = guests.get(id);
  if (!g) return;
  if (g.pc) g.pc.close();
  if (g.src) g.src.disconnect();
  if (g.holder) g.holder.pause();
  guests.delete(id);
}

async function onMessage(m) {
  if (m.to && m.to !== me) return;
  if (m.type === 'hello') {
    if (!guests.has(m.from)) {
      guests.set(m.from, { id: m.from, name: m.name || 'Guest', device: m.device || '', quality: m.quality || 'voice',
        lowLatency: !!m.lowLatency, status: 'pending', pendingIce: [] });
      report();
    }
    if (opts.autoAccept) window.vipadAccept(m.from);
  } else if (m.type === 'offer') {
    const g = guests.get(m.from);
    if (!g || g.status === 'pending') return;
    if (g.pc) g.pc.close();
    const pc = new RTCPeerConnection({ iceServers: iceServers(opts.turn) });
    g.pc = pc;
    pc.onicecandidate = (e) => e.candidate && signal.send({ type: 'ice', from: me, to: m.from, candidate: e.candidate.toJSON() });
    pc.ontrack = (e) => {
      const stream = e.streams[0] || new MediaStream([e.track]);
      // Chrome only pulls remote audio into Web Audio if a media element plays it too.
      const holder = new Audio();
      holder.srcObject = stream;
      holder.muted = true;
      holder.play().catch(() => {});
      const src = ctx.createMediaStreamSource(stream);
      src.connect(mix);
      Object.assign(g, { holder, src });
      if (g.lowLatency && 'jitterBufferTarget' in e.receiver) e.receiver.jitterBufferTarget = 0;
    };
    pc.onconnectionstatechange = () => {
      const st = pc.connectionState;
      if (st === 'connected') g.status = 'connected';
      else if (st === 'disconnected') g.status = 'reconnecting';
      else if (st === 'failed') g.status = 'lost';
      report();
    };
    await pc.setRemoteDescription({ type: 'offer', sdp: m.sdp });
    for (const c of g.pendingIce.splice(0)) await pc.addIceCandidate(c).catch(() => {});
    const answer = await pc.createAnswer();
    answer.sdp = tuneOpus(answer.sdp || '', g.quality, g.lowLatency);
    await pc.setLocalDescription(answer);
    signal.send({ type: 'answer', from: me, to: m.from, sdp: answer.sdp });
    g.status = 'connecting';
    report();
  } else if (m.type === 'ice') {
    const g = guests.get(m.from);
    if (!g) return;
    if (g.pc && g.pc.remoteDescription) await g.pc.addIceCandidate(m.candidate).catch(() => {});
    else g.pendingIce.push(m.candidate);
  } else if (m.type === 'bye') {
    drop(m.from);
    report();
  }
}

/** opts: {code, name, autoAccept, signal, turn} */
window.vipadHost = async function (o) {
  window.vipadStopHost(false);
  opts = Object.assign({ name: 'OBSpad', autoAccept: false, signal: 'supabase' }, o);
  post({ type: 'status', status: 'starting' });
  try {
    await ensureAudio();
    signal = await openSignal(opts.code, opts.signal);
    signal.onMessage((m) => { onMessage(m).catch((e) => post({ type: 'status', status: 'error', error: String(e && e.message || e) })); });
    post({ type: 'status', status: 'listening' });
  } catch (e) {
    window.vipadStopHost(false);
    post({ type: 'status', status: 'error', error: String(e && e.message || e) });
  }
};
window.vipadSetAutoAccept = function (v) {
  if (opts) opts.autoAccept = !!v;
  if (v) for (const g of guests.values()) if (g.status === 'pending') window.vipadAccept(g.id);
};
window.vipadAccept = function (id) {
  const g = guests.get(id);
  if (!g || !signal) return;
  g.status = 'connecting';
  signal.send({ type: 'welcome', from: me, to: id, host: opts.name });
  report();
};
window.vipadReject = function (id, why) {
  if (signal) signal.send({ type: 'reject', from: me, to: id, reason: why || 'The receiver declined your request.' });
  drop(id);
  report();
};
window.vipadStopHost = function (announce) {
  if (signal && announce !== false) signal.send({ type: 'bye', from: me });
  for (const id of [...guests.keys()]) drop(id);
  if (signal) signal.close();
  signal = null;
  report();
};
post({ type: 'status', status: 'ready' });
})();
</script>
</body></html>'''
    .replaceAll('__URL__', kVipadSupabaseUrl)
    .replaceAll('__KEY__', kVipadSupabaseKey)
    .replaceFirst('__RTCODE__', realtimeJs);
