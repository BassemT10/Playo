/* Live rooms over Supabase Realtime.
   Exposes the same small room API the game uses inside Claude (presence, onPeers, join, leave),
   so the game code is identical everywhere.

   Supabase allows each client only 5 Presence updates per 30 seconds and closes the channel when a
   client goes over (ClientPresenceRateLimitReached). Game state changes many times a second, so:
   - every state change is sent as a Broadcast message (fast, no such limit), plus a heartbeat so a
     phone that missed a message catches up within a couple of seconds;
   - Presence is only used to know who is in the room, and is re-tracked at most every 10 seconds
     with the latest state (so players who join late still get it).
   Each state carries a version number; the newest copy (broadcast or presence) wins.

   Dead connections: when a phone changes network or its signal drops, the socket often stays "open" while nothing gets
   through, and the library only notices after 30-60 seconds. During that time the player sees their own move but nobody
   else does. So while a room is open we ping the server ourselves, replace a silent connection within a few seconds,
   and check it straight away when the app returns to the screen or the network changes. */
(function () {
  var cfg = window.ZK_CONFIG || {};
  if (!window.supabase || !cfg.supabaseUrl || cfg.supabaseUrl.indexOf('__') === 0) return;
  var sb = window.supabase.createClient(cfg.supabaseUrl, cfg.supabaseKey, {
    auth: { persistSession: false, autoRefreshToken: false },
    realtime: { params: { eventsPerSecond: 40 }, heartbeatIntervalMs: 15000,
      reconnectAfterMs: function (n) { return [300, 800, 1500, 3000][n - 1] || 5000; } }
  });
  window.ZK_SB = sb;   // shared with voice.js (voice chat signalling)
  /* the move log of a live match (supabase/setup.sql: live_moves). Plain web requests, so it works even while the
     realtime connection is down. Both calls answer with the moves from number n on. */
  function rpc(fn, body, ms) {
    var c = new AbortController(), tm = setTimeout(function () { c.abort(); }, ms || 3500);
    return fetch(cfg.supabaseUrl + '/rest/v1/rpc/' + fn, { method: 'POST', signal: c.signal, cache: 'no-store',
      headers: { apikey: cfg.supabaseKey, Authorization: 'Bearer ' + cfg.supabaseKey, 'Content-Type': 'application/json' }, body: JSON.stringify(body) })
      .then(function (r) { if (!r.ok) throw new Error('http ' + r.status); return r.json(); })
      .finally(function () { clearTimeout(tm); });
  }
  window.ZK_LOG = {
    get: function (gid, from) { return rpc('live_get', { p_gid: gid, p_from: from }); },
    put: function (gid, n, m) { return rpc('live_put', { p_gid: gid, p_n: n, p_m: m }); }
  };
  var tab = Math.random().toString(36).slice(2, 12);
  var ver = Date.now();
  var TRACK_GAP = 10500;         // ≥ 10.5 s between Presence updates → never more than 3 per 30 s
  var SEND_GAP = 40;             // batch rapid state changes into one broadcast
  var BEAT_ROOM = 3000, BEAT_LOBBY = 6000, STALE = 9000;

  /* ----- connection watchdog ----- */
  var rt = sb.realtime, rooms = [], lastIn = Date.now(), pingAt = 0, lastRevive = 0, connAt = 0;
  var QUIET = 2500, DEAD = 3000, CONNECT_MAX = 7000;
  rt.stateChangeCallbacks.message.push(function () { lastIn = Date.now(); pingAt = 0; });
  rt.stateChangeCallbacks.open.push(function () {
    lastIn = Date.now(); pingAt = 0; connAt = 0;
    /* re-join the rooms at once instead of waiting for each one's own retry timer */
    rt.channels.slice().forEach(function (c) { if (c.state === 'errored') { c.rejoinTimer.reset(); c._rejoin(); } });
  });
  function ping() {
    if (!pingAt) pingAt = Date.now();
    rt.push({ topic: 'phoenix', event: 'heartbeat', payload: {}, ref: rt._makeRef() });
  }
  function revive() {
    var now = Date.now(); if (now - lastRevive < 2000) return;
    lastRevive = now; pingAt = 0; connAt = now;
    var c = rt.conn; if (c) c.onopen = c.onmessage = c.onerror = function () {};   // the old socket must not speak again
    rt.disconnect(); rt._triggerChanError(); rt.connect();
  }
  function watch() {
    if (!rooms.length) { pingAt = 0; connAt = 0; return; }
    var now = Date.now();
    if (rt.isConnected()) {
      connAt = 0;
      if (pingAt && now - pingAt > (now - lastRevive < 20000 ? DEAD * 2 : DEAD)) revive();   // more patience right after a reconnect: the line may just be slow
      else if (!pingAt && now - lastIn > QUIET) ping();
    } else { if (!connAt) connAt = now; else if (now - connAt > CONNECT_MAX) revive(); }
  }
  setInterval(watch, 1000);
  /* back on screen, or on another network: ask the server now and give it 2 seconds to answer */
  function wake() {
    if (!rooms.length || document.hidden) return;
    if (!rt.isConnected()) { revive(); return; }
    var t0 = Date.now(); pingAt = t0; ping();
    rooms.forEach(function (f) { f(); });
    setTimeout(function () { if (rooms.length && lastIn < t0) revive(); }, 2000);
  }
  document.addEventListener('visibilitychange', wake);
  window.addEventListener('pageshow', wake);
  window.addEventListener('online', wake);
  if (navigator.connection && navigator.connection.addEventListener) navigator.connection.addEventListener('change', wake);

  function mkRoom(name, isLobby) {
    var ch = sb.channel('zk:' + name, { config: { presence: { key: tab }, broadcast: { self: false, ack: false } } });
    var mine = { _v: ++ver }, bc = {}, subs = [], connSubs = [], connected = false, joined = false, left = false;
    var sendTimer = null, echoTimer = null, trackTimer = null, lastTrack = 0, tracked = -1, beat = null, fireQ = false;

    function clean(m) { var p = {}; Object.keys(m || {}).forEach(function (f) { if (f !== 'presence_ref' && f !== '_v') p[f] = m[f]; }); return p; }
    function snap() {
      var st = ch.presenceState(), now = Date.now(), seen = {}, out = [];
      function add(k, m, at) {
        if (seen[k]) return; seen[k] = 1;
        out.push({ peer: k, presence: clean(m), isMe: k === tab, sameTab: k === tab, by: null, kind: 'viewer', guest: false, updatedAt: now, seenAt: k === tab ? now : at || 0 });
      }
      add(tab, mine);
      Object.keys(st).forEach(function (k) {
        if (k === tab) return;
        var metas = st[k] || [], m = metas[metas.length - 1] || {}, b = bc[k];
        add(k, b && (b.v || 0) >= (m._v || 0) ? b.p : m, b && b.at);
      });
      /* someone whose broadcasts arrive before their presence does */
      /* Presence briefly drops a player while their state is re-sent (a leave then a join for the same player), so a player
         who just "left" stays listed for 3 s; a real departure still disappears after that. */
      Object.keys(bc).forEach(function (k) { if (!seen[k] && now - bc[k].at < STALE && (!bc[k].gone || now - bc[k].gone < 3000)) add(k, bc[k].p, bc[k].at); });
      return out;
    }
    function fire() {
      if (fireQ) return; fireQ = true;
      setTimeout(function () {
        fireQ = false; var s = snap();
        subs.forEach(function (f) { try { f({ peers: s, joined: [], left: [], updated: [] }); } catch (e) { console.error(e); } });
      }, 0);
    }
    function setConn(v) { connected = v; connSubs.forEach(function (f) { try { f(v); } catch (e) {} }); }

    function sendNow() {
      sendTimer = null; if (!joined || left) return;
      ch.send({ type: 'broadcast', event: 's', payload: { k: tab, v: mine._v, p: mine } }).catch(function () {});
    }
    function track() {
      trackTimer = null; if (!joined || left) return;
      var wait = lastTrack + TRACK_GAP - Date.now();
      if (wait > 0) { trackTimer = setTimeout(track, wait); return; }
      if (tracked === mine._v) return;
      lastTrack = Date.now(); tracked = mine._v;
      ch.track(mine).catch(function () {});
    }
    function schedule() {
      if (!sendTimer) sendTimer = setTimeout(sendNow, SEND_GAP);
      /* one early repeat, so a single lost message costs under a second and not a whole heartbeat */
      if (!isLobby && joined && rt.isConnected() && !pingAt) ping();   // a move was made: make sure the line is alive right now
      if (!isLobby) { clearTimeout(echoTimer); echoTimer = setTimeout(sendNow, 900); }
      if (!trackTimer) trackTimer = setTimeout(track, Math.max(0, lastTrack + TRACK_GAP - Date.now()));
    }
    function hasLobbyState() { return mine.seek || mine.assign; }

    ch.on('presence', { event: 'sync' }, fire);
    ch.on('presence', { event: 'leave' }, function (e) { if (e && e.key && bc[e.key]) bc[e.key].gone = Date.now(); fire(); setTimeout(fire, 3100); });
    ch.on('presence', { event: 'join' }, function (e) { if (e && e.key && bc[e.key]) bc[e.key].gone = false; if (joined) sendNow(); });
    ch.on('broadcast', { event: 'q' }, function () { if (joined && !isLobby) sendNow(); });   // someone just (re)connected and wants everyone's latest state
    ch.on('broadcast', { event: 's' }, function (msg) {
      var d = msg && msg.payload; if (!d || !d.k || d.k === tab) return;
      var b = bc[d.k];
      if (b && (b.v || 0) > (d.v || 0)) { b.at = Date.now(); return; }
      bc[d.k] = { v: d.v, p: d.p || {}, at: Date.now(), gone: false };
      fire();
    });

    var R = {
      name: name,
      presence: function (patch) {
        var n = {}; Object.keys(mine).forEach(function (k) { n[k] = mine[k]; });
        Object.keys(patch || {}).forEach(function (k) { if (patch[k] === null) delete n[k]; else n[k] = patch[k]; });
        n._v = ++ver; mine = n; schedule(); fire();
        return Promise.resolve();
      },
      onPeers: function (f) { subs.push(f); setTimeout(function () { f({ peers: snap(), joined: [], left: [], updated: [] }); }, 0); return function () { subs = subs.filter(function (x) { return x !== f; }); }; },
      peers: snap,
      connected: function () { return connected; },
      onConnection: function (f) { connSubs.push(f); setTimeout(function () { f(connected); }, 0); return function () {}; },
      emit: function () { return Promise.resolve(); },
      on: function () { return function () {}; },
      /* ms since the server was last heard from (0 while all is well) */
      silence: function () { var d = Date.now() - lastIn; return !connected || d > QUIET + 1500 ? d : 0; },
      leave: function () {
        left = true; joined = false; rooms = rooms.filter(function (f) { return f !== sendNow; });
        clearInterval(beat); clearTimeout(sendTimer); clearTimeout(echoTimer); clearTimeout(trackTimer);
        return ch.untrack().catch(function () {}).then(function () { return sb.removeChannel(ch); }).catch(function () {});
      }
    };
    R._ready = new Promise(function (res) {
      ch.subscribe(function (status) {
        if (left) return;
        if (status === 'SUBSCRIBED') {
          /* first join and every automatic re-join after a dropped connection */
          joined = true; setConn(true); tracked = -1; lastTrack = Math.min(lastTrack, Date.now() - TRACK_GAP);
          if (!isLobby && rooms.indexOf(sendNow) < 0) rooms.push(sendNow);
          track(); sendNow(); res(R);
          if (!isLobby) ch.send({ type: 'broadcast', event: 'q', payload: { k: tab } }).catch(function () {});
        } else if (status === 'CHANNEL_ERROR' || status === 'TIMED_OUT' || status === 'CLOSED') { setConn(false); res(null); }
      });
      setTimeout(function () { res(joined ? R : null); }, 9000);
    });
    /* heartbeat: resend my state so anyone who missed a message (or just arrived) catches up */
    beat = setInterval(function () {
      if (!joined || left) return;
      if (isLobby && !hasLobbyState()) return;
      sendNow();
      var now = Date.now(); Object.keys(bc).forEach(function (k) { if (now - bc[k].at > STALE * 4) delete bc[k]; });
    }, isLobby ? BEAT_LOBBY : BEAT_ROOM);
    return R;
  }

  var lobby = mkRoom('lobby', true);
  lobby.join = function (n) { var r = mkRoom(n, false); return r._ready.then(function (x) { if (!x) throw { code: 'upstream_error' }; return x; }); };
  window.claude = { use: function (n) { if (n !== 'room') return Promise.resolve(null); return lobby._ready; } };
})();
