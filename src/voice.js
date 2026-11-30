/* Rijo voice chat for friends rooms.
   Audio goes straight between the players' devices (WebRTC, a full mesh: fine up to ~10 players).
   Supabase Realtime is only used to introduce the devices to each other (offer / answer / network
   candidates), on a separate channel per room ("zkv:<room>") so it never touches game state.

   Rules that keep two devices from both calling each other at once:
   - for every pair of players, the one with the smaller player id makes the call (the "offer");
   - each call has its own id (sid); messages for an older call are ignored;
   - a call that has not connected after 12 s is retried with a fresh id.
   Every connection is created with an audio slot from the start, so turning the microphone on or off
   later only swaps the track in that slot and needs no new call.

   API (window.RijoVoice): supported(), enter(room, myPid), setPeers([pids]), leave(),
   setMic(bool) -> Promise, setSpeaker(bool), mutePeer(pid, bool), state(), onChange(fn). */
(function () {
  var V = window.RijoVoice = {};
  var cfg = window.ZK_CONFIG || {};
  var ICE = cfg.voiceIce || [{ urls: ['stun:stun.l.google.com:19302', 'stun:stun1.l.google.com:19302'] }];
  var RETRY = 12000;

  var room = null, me = null, ch = null, subscribed = false;
  var want = {};          // pid -> true for players currently in the room (besides me)
  var peers = {};         // pid -> peer record
  var pend = {};          // sid -> [ice candidates that arrived before their call]
  var remote = {};        // pid -> { mic: bool } as announced by that player
  var micOn = false, spkOn = true, muted = {}, local = null, track = null;
  var actx = null, localAn = null, speaking = {}, levelTimer = null, retryTimer = null;
  var subs = [], needGesture = false, box = null;

  V.supported = function () {
    return !!(window.RTCPeerConnection && window.ZK_SB);   // without getUserMedia (some in-app browsers) players can still listen
  };
  function uid() { return Math.random().toString(36).slice(2, 10) + Date.now().toString(36); }
  function emit() {
    var s = V.state();
    subs.forEach(function (f) { try { f(s); } catch (e) { console.error(e); } });
    markDom();
  }
  V.onChange = function (f) { subs.push(f); return function () { subs = subs.filter(function (x) { return x !== f; }); }; };
  V.state = function () {
    return {
      active: !!room, room: room, micOn: micOn, spkOn: spkOn,
      peers: Object.keys(want).map(function (pid) {
        var p = peers[pid];
        var st = p && p.pc ? p.pc.connectionState || p.pc.iceConnectionState : 'new';
        return { pid: pid, state: st === 'completed' ? 'connected' : st, mic: !!(remote[pid] && remote[pid].mic), speaking: !!speaking[pid], muted: !!muted[pid] };
      }),
      meSpeaking: !!speaking[me]
    };
  };
  function markDom() {
    var els = document.querySelectorAll('[data-vpid]');
    for (var i = 0; i < els.length; i++) {
      var pid = els[i].getAttribute('data-vpid');
      els[i].classList.toggle('v-speak', !!speaking[pid]);
    }
  }

  function send(msg) {
    if (!ch || !subscribed) return;
    msg.from = me;
    ch.send({ type: 'broadcast', event: 'v', payload: msg }).catch(function () {});
  }

  /* ---------- connections ---------- */
  function audioBox() {
    if (!box) { box = document.createElement('div'); box.style.display = 'none'; document.body.appendChild(box); }
    return box;
  }
  function closePeer(pid) {
    var p = peers[pid]; if (!p) return;
    delete peers[pid];
    try { p.pc.close(); } catch (e) {}
    if (p.audio) { try { p.audio.srcObject = null; p.audio.remove(); } catch (e) {} }
    if (p.src) { try { p.src.disconnect(); } catch (e) {} }
    delete speaking[pid];
  }
  function newPeer(pid, sid) {
    closePeer(pid);
    var pc = new RTCPeerConnection({ iceServers: ICE });
    var p = { pid: pid, sid: sid, pc: pc, sender: null, audio: null, an: null, src: null, at: Date.now(), ice: [] };
    peers[pid] = p;
    pc.onicecandidate = function (e) { if (e.candidate && peers[pid] === p) send({ k: 'ice', to: pid, sid: sid, c: e.candidate.toJSON ? e.candidate.toJSON() : e.candidate }); };
    pc.ontrack = function (e) {
      if (peers[pid] !== p) return;
      var stream = (e.streams && e.streams[0]) || new MediaStream([e.track]);
      if (!p.audio) {
        p.audio = document.createElement('audio');
        p.audio.autoplay = true; p.audio.setAttribute('playsinline', '');
        audioBox().appendChild(p.audio);
      }
      p.audio.srcObject = stream;
      p.audio.muted = !spkOn || !!muted[pid];
      playAudio(p.audio);
      watchLevel(p, stream);
    };
    pc.onconnectionstatechange = emit;
    pc.oniceconnectionstatechange = emit;
    return p;
  }
  function attachTrack(p) {
    if (p.sender && track) p.sender.replaceTrack(track).catch(function () {});
  }
  function flushIce(p) {
    var list = (pend[p.sid] || []).concat(p.ice); delete pend[p.sid]; p.ice = [];
    list.forEach(function (c) { p.pc.addIceCandidate(c).catch(function () {}); });
  }
  function call(pid) {
    if (!subscribed || !want[pid] || !(me < pid)) return;
    var p = newPeer(pid, uid());
    var tr = p.pc.addTransceiver('audio', { direction: 'sendrecv' });
    p.sender = tr.sender; attachTrack(p);
    p.pc.createOffer().then(function (o) { return p.pc.setLocalDescription(o); }).then(function () {
      if (peers[pid] === p) send({ k: 'offer', to: pid, sid: p.sid, sdp: p.pc.localDescription.sdp });
    }).catch(function (e) { console.warn('voice offer', e); });
    emit();
  }
  function onOffer(m) {
    if (!(m.from < me) || !want[m.from]) return;
    var cur = peers[m.from]; if (cur && cur.sid === m.sid) return;
    var p = newPeer(m.from, m.sid);
    p.pc.setRemoteDescription({ type: 'offer', sdp: m.sdp }).then(function () {
      var tr = p.pc.getTransceivers()[0];
      if (tr) { try { tr.direction = 'sendrecv'; } catch (e) {} p.sender = tr.sender; attachTrack(p); }
      flushIce(p);
      return p.pc.createAnswer();
    }).then(function (a) { return p.pc.setLocalDescription(a); }).then(function () {
      if (peers[m.from] === p) send({ k: 'answer', to: m.from, sid: p.sid, sdp: p.pc.localDescription.sdp });
    }).catch(function (e) { console.warn('voice answer', e); });
    emit();
  }
  function onAnswer(m) {
    var p = peers[m.from]; if (!p || p.sid !== m.sid || p.pc.signalingState !== 'have-local-offer') return;
    p.pc.setRemoteDescription({ type: 'answer', sdp: m.sdp }).then(function () { flushIce(p); emit(); }).catch(function (e) { console.warn('voice', e); });
  }
  function onIce(m) {
    var p = peers[m.from];
    if (p && p.sid === m.sid) {
      if (p.pc.remoteDescription) p.pc.addIceCandidate(m.c).catch(function () {});
      else p.ice.push(m.c);
    } else (pend[m.sid] = pend[m.sid] || []).push(m.c);
  }
  function onMsg(msg) {
    var m = msg && msg.payload; if (!m || !m.from || m.from === me) return;
    if (m.to && m.to !== me) return;
    if (m.k === 'hi' || m.k === 'st') {
      var was = remote[m.from] && remote[m.from].mic;
      remote[m.from] = { mic: !!m.mic };
      if (m.k === 'hi') {
        /* someone (re)joined: the caller rings them, the other side answers with its own hello */
        if (me < m.from) { if (want[m.from] && (!m.re || !peers[m.from])) call(m.from); }
        else if (!m.re) send({ k: 'hi', mic: micOn, re: 1 });
      }
      if (was !== !!m.mic || m.k === 'hi') emit();
    } else if (m.k === 'offer') onOffer(m);
    else if (m.k === 'answer') onAnswer(m);
    else if (m.k === 'ice') onIce(m);
    else if (m.k === 'bye') { closePeer(m.from); delete remote[m.from]; emit(); }
  }
  function retryStale() {
    var now = Date.now();
    Object.keys(want).forEach(function (pid) {
      if (!(me < pid)) return;
      var p = peers[pid], st = p && (p.pc.connectionState || p.pc.iceConnectionState);
      var ok = st === 'connected' || st === 'completed';
      if (!p || (!ok && now - p.at > RETRY) || st === 'failed' || st === 'closed') call(pid);
    });
  }

  /* ---------- audio playback & levels ---------- */
  function playAudio(a) { var r = a.play(); if (r && r.catch) r.catch(function () { needGesture = true; }); }
  function onGesture() {
    if (actx && actx.state === 'suspended') actx.resume().catch(function () {});
    if (!needGesture) return; needGesture = false;
    Object.keys(peers).forEach(function (pid) { if (peers[pid].audio) playAudio(peers[pid].audio); });
  }
  document.addEventListener('pointerdown', onGesture, true);
  function ctx() {
    if (actx) return actx;
    var C = window.AudioContext || window.webkitAudioContext; if (!C) return null;
    try { actx = new C(); } catch (e) { actx = null; }
    return actx;
  }
  function analyser(stream) {
    var c = ctx(); if (!c) return null;
    try {
      var src = c.createMediaStreamSource(stream), an = c.createAnalyser();
      an.fftSize = 512; src.connect(an);
      return { src: src, an: an, buf: new Uint8Array(an.fftSize) };
    } catch (e) { return null; }
  }
  function watchLevel(p, stream) {
    if (p.src) { try { p.src.disconnect(); } catch (e) {} }
    var a = analyser(stream); if (!a) return;
    p.src = a.src; p.an = a; startLevels();
  }
  function level(a) {
    a.an.getByteTimeDomainData(a.buf);
    var sum = 0; for (var i = 0; i < a.buf.length; i++) { var v = (a.buf[i] - 128) / 128; sum += v * v; }
    return Math.sqrt(sum / a.buf.length);
  }
  function startLevels() {
    if (levelTimer) return;
    levelTimer = setInterval(function () {
      var changed = false;
      function chk(pid, a, on) {
        var s = !!(on && a && level(a) > 0.04);
        if (!!speaking[pid] !== s) { speaking[pid] = s; changed = true; }
      }
      Object.keys(peers).forEach(function (pid) { var p = peers[pid]; chk(pid, p.an, spkOn && !muted[pid]); });
      chk(me, localAn, micOn);
      if (changed) emit();
    }, 150);
  }

  /* ---------- public controls ---------- */
  V.enter = function (name, myPid) {
    if (!V.supported()) return;
    if (room === name && me === myPid) return;
    V.leave();
    room = name; me = String(myPid); subscribed = false;
    ch = window.ZK_SB.channel('zkv:' + name, { config: { broadcast: { self: false, ack: false } } });
    ch.on('broadcast', { event: 'v' }, onMsg);
    var mine = ch;
    ch.subscribe(function (status) {
      if (ch !== mine) return;
      if (status === 'SUBSCRIBED') {
        subscribed = true;
        send({ k: 'hi', mic: micOn });
        Object.keys(want).forEach(call);
      } else if (status === 'CHANNEL_ERROR' || status === 'TIMED_OUT' || status === 'CLOSED') subscribed = false;
    });
    retryTimer = setInterval(retryStale, 4000);
    emit();
  };
  V.setPeers = function (pids) {
    if (!room) return;
    var next = {}; (pids || []).forEach(function (pid) { pid = String(pid); if (pid && pid !== me) next[pid] = true; });
    var changed = false;
    Object.keys(want).forEach(function (pid) { if (!next[pid]) { closePeer(pid); delete remote[pid]; changed = true; } });
    var added = Object.keys(next).filter(function (pid) { return !want[pid]; });
    want = next;
    added.forEach(function (pid) { changed = true; call(pid); });
    if (changed) emit();
  };
  V.leave = function () {
    if (!room && !ch) return;
    if (subscribed) send({ k: 'bye' });
    Object.keys(peers).forEach(closePeer);
    var old = ch; ch = null; subscribed = false; room = null; want = {}; remote = {}; pend = {}; speaking = {};
    if (old) setTimeout(function () { window.ZK_SB.removeChannel(old).catch(function () {}); }, 150);
    clearInterval(retryTimer); retryTimer = null;
    clearInterval(levelTimer); levelTimer = null;
    if (local) { local.getTracks().forEach(function (t) { t.stop(); }); }
    if (localAn) { try { localAn.src.disconnect(); } catch (e) {} }
    local = null; track = null; localAn = null; micOn = false;
    emit();
  };
  V.setMic = function (on) {
    on = !!on;
    if (!room) return Promise.resolve(false);
    if (on && !track) {
      if (!(navigator.mediaDevices && navigator.mediaDevices.getUserMedia)) { var er = new Error('no microphone api'); er.name = 'NoMicApi'; return Promise.reject(er); }
      return navigator.mediaDevices.getUserMedia({ audio: { echoCancellation: true, noiseSuppression: true, autoGainControl: true } }).then(function (s) {
        if (!room) { s.getTracks().forEach(function (t) { t.stop(); }); return false; }
        local = s; track = s.getAudioTracks()[0];
        Object.keys(peers).forEach(function (pid) { attachTrack(peers[pid]); });
        localAn = analyser(s); startLevels();
        return V.setMic(true);
      });
    }
    micOn = on; if (track) track.enabled = on;
    send({ k: 'st', mic: micOn }); onGesture(); emit();
    return Promise.resolve(micOn);
  };
  V.setSpeaker = function (on) {
    spkOn = !!on;
    Object.keys(peers).forEach(function (pid) { var p = peers[pid]; if (p.audio) { p.audio.muted = !spkOn || !!muted[pid]; if (spkOn) playAudio(p.audio); } });
    onGesture(); emit();
  };
  V.mutePeer = function (pid, on) {
    if (on) muted[pid] = true; else delete muted[pid];
    var p = peers[pid]; if (p && p.audio) p.audio.muted = !spkOn || !!muted[pid];
    emit();
  };
  window.addEventListener('pagehide', function () { if (room) send({ k: 'bye' }); });
})();
