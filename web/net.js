// WebSockets for online play (src/client/ws_client.zig). The game polls:
// each socket queues what arrives until zigrant_ws_recv takes it.
addToLibrary({
  $ZWS: { next: 1, socks: {} },

  zigrant_ws_open__deps: ['$ZWS'],
  zigrant_ws_open: function (ptr, len) {
    const url = UTF8ToString(ptr, len);
    const h = ZWS.next++;
    const s = { ws: null, state: 0, inbox: [] };
    try {
      s.ws = new WebSocket(url);
    } catch (e) {
      return -1;
    }
    s.ws.binaryType = 'arraybuffer';
    s.ws.onopen = () => { s.state = 1; };
    s.ws.onclose = () => { if (s.state !== 3) s.state = s.state === 1 ? 2 : 3; };
    s.ws.onerror = () => { if (s.state === 0) s.state = 3; };
    s.ws.onmessage = (ev) => {
      if (typeof ev.data === 'string') s.inbox.push({ text: 1, bytes: new TextEncoder().encode(ev.data) });
      else s.inbox.push({ text: 0, bytes: new Uint8Array(ev.data) });
      if (s.inbox.length > 512) s.inbox.shift(); // the game stalled: drop the oldest
    };
    ZWS.socks[h] = s;
    return h;
  },

  zigrant_ws_state__deps: ['$ZWS'],
  zigrant_ws_state: function (h) {
    const s = ZWS.socks[h];
    return s ? s.state : 3;
  },

  zigrant_ws_send__deps: ['$ZWS'],
  zigrant_ws_send: function (h, ptr, len, text) {
    const s = ZWS.socks[h];
    if (!s || s.state !== 1) return;
    if (text) s.ws.send(UTF8ToString(ptr, len));
    else s.ws.send(HEAPU8.slice(ptr, ptr + len));
  },

  zigrant_ws_recv__deps: ['$ZWS'],
  zigrant_ws_recv: function (h, buf, cap, kindPtr) {
    const s = ZWS.socks[h];
    if (!s || s.inbox.length === 0) return -1;
    const m = s.inbox.shift();
    const n = Math.min(m.bytes.length, cap);
    HEAPU8.set(m.bytes.subarray(0, n), buf);
    HEAP32[kindPtr >> 2] = m.text;
    return n;
  },

  zigrant_ws_close__deps: ['$ZWS'],
  zigrant_ws_close: function (h) {
    const s = ZWS.socks[h];
    if (!s) return;
    try { s.ws.close(); } catch (e) {}
    delete ZWS.socks[h];
  },
});
