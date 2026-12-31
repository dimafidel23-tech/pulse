// Мост между Pulse и iPhone: страница видит обычный Web Bluetooth, а работает системный Bluetooth (Pulse.swift).
// Запускается до страницы. Заодно хранит копию данных в файле приложения.
(() => {
  const call = m => webkit.messageHandlers.pulse.postMessage(m).catch(e => {
    const s = String((e && e.message) || e), i = s.indexOf('|'), x = new Error(i > 0 ? s.slice(i + 1) : s);
    x.name = i > 0 ? s.slice(0, i) : 'NetworkError';
    if (x.name === 'HintError') x.hint = x.message;           // текст, который можно показать человеку
    throw x;
  });
  window.PulseNative = { paste: () => call({ op:'paste' }), ancs: on => call({ op:'ancs', on }), permit: () => call({ op:'permit' }),
    bedtime: b => call({ op:'bedtime', at:b || {} }), notify: n => call({ op:'alert', title:n.title, body:n.body }), settings: () => call({ op:'settings' }) };

  // ---- данные: localStorage как раньше + копия в файле ----
  const KEY = 'pulse2-cache', set = Storage.prototype.setItem;
  try{ if (window.__pulseSaved && !localStorage.getItem(KEY)) set.call(localStorage, KEY, window.__pulseSaved); }catch(e){}
  delete window.__pulseSaved;
  let saveT = null;
  const flush = () => { if (!saveT) return; clearTimeout(saveT); saveT = null; const v = localStorage.getItem(KEY); if (v) call({ op:'save', data:v }).catch(() => {}); };
  Storage.prototype.setItem = function(k, v){ set.call(this, k, v); if (this === localStorage && k === KEY && !saveT) saveT = setTimeout(flush, 2000); };
  document.addEventListener('visibilitychange', () => { if (document.hidden) flush(); });

  try{ Object.defineProperty(navigator, 'clipboard', { configurable:true, value:{ writeText: t => call({ op:'copy', data:String(t) }) } }); }catch(e){}

  // ---- Bluetooth ----
  const full = u => typeof u === 'number' ? u.toString(16).padStart(8, '0') + '-0000-1000-8000-00805f9b34fb' : String(u).toLowerCase();
  const toB64 = buf => { const a = ArrayBuffer.isView(buf) ? new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength) : new Uint8Array(buf); let s = ''; a.forEach(x => s += String.fromCharCode(x)); return btoa(s); };
  const toView = b64 => { const s = atob(b64 || ''), a = new Uint8Array(s.length); for (let i = 0; i < s.length; i++) a[i] = s.charCodeAt(i); return new DataView(a.buffer); };

  const chars = new Map(), devs = new Map();
  class Char extends EventTarget {
    constructor(svc, uuid, properties){ super(); Object.assign(this, { svc, uuid, properties, value:null }); }
    async startNotifications(){ await call({ op:'notify', svc:this.svc, uuid:this.uuid, on:true }); return this; }
    async stopNotifications(){ await call({ op:'notify', svc:this.svc, uuid:this.uuid, on:false }); return this; }
    async readValue(){ return this.value = toView(await call({ op:'read', svc:this.svc, uuid:this.uuid })); }
    writeValueWithResponse(d){ return call({ op:'write', svc:this.svc, uuid:this.uuid, data:toB64(d), resp:true }); }
    writeValueWithoutResponse(d){ return call({ op:'write', svc:this.svc, uuid:this.uuid, data:toB64(d), resp:false }); }
  }
  // один объект на характеристику: после переподключения обработчики не задваиваются
  const charOf = (svc, c) => { const k = svc + '|' + c.uuid; let x = chars.get(k); if (!x) chars.set(k, x = new Char(svc, c.uuid, c.props)); x.properties = c.props; return x; };
  const service = uuid => ({ uuid,
    getCharacteristics: async () => (await call({ op:'chars', svc:uuid })).map(c => charOf(uuid, c)),
    getCharacteristic: async u => { const f = full(u), c = (await call({ op:'chars', svc:uuid })).find(x => x.uuid === f); if (!c) throw Object.assign(new Error('Нет характеристики ' + f), { name:'NotFoundError' }); return charOf(uuid, c); } });
  class Device extends EventTarget {
    constructor(id, name){ super(); this.id = id; this.name = name;
      const g = this.gatt = { device:this, connected:false,
        connect: async () => { await call({ op:'connect', id }); g.connected = true; return g; },
        disconnect: () => { g.connected = false; call({ op:'disconnect', id }).catch(() => {}); },
        getPrimaryService: async u => service((await call({ op:'services', uuid:full(u) }))[0]),
        getPrimaryServices: async () => (await call({ op:'services' })).map(service) }; }
  }
  const devOf = d => { let x = devs.get(d.id); if (!x) devs.set(d.id, x = new Device(d.id, d.name)); if (d.name) x.name = d.name; return x; };
  const bluetooth = {
    getDevices: async () => (await call({ op:'devices' })).map(devOf),
    requestDevice: async o => {
      const names = ((o && o.filters) || []).map(f => f.namePrefix || f.name).filter(Boolean);
      if (!names.length) throw Object.assign(new Error('cancel: ищем только браслет'), { name:'NotFoundError', hint:bluetooth._hint });
      try{ return devOf(await call({ op:'request', names })); }catch(e){ bluetooth._hint = e.hint; throw e; }
    }
  };
  Object.defineProperty(navigator, 'bluetooth', { configurable:true, value:bluetooth });

  // ---- события от iPhone ----
  window.__pulse = {
    value(svc, uuid, b64){ const c = chars.get(svc + '|' + uuid); if (!c) return; c.value = toView(b64); c.dispatchEvent(new Event('characteristicvaluechanged')); },
    lost(id){ const d = devs.get(id); if (d && d.gatt.connected){ d.gatt.connected = false; d.dispatchEvent(new Event('gattserverdisconnected')); } },
    ancs(ok, failed){ if (window.pulseAncs) window.pulseAncs(ok, failed); },
    wake(){ if (window.pulseWake) window.pulseWake(); }
  };

  // шапка не наезжает на часы iPhone при прокрутке
  document.addEventListener('DOMContentLoaded', () => { const s = document.createElement('style');
    s.textContent = 'body::before{content:"";position:fixed;z-index:9;top:0;left:0;right:0;height:env(safe-area-inset-top,0px);background:#1a242b}body{-webkit-user-select:none;user-select:none;-webkit-touch-callout:none}input,textarea{-webkit-user-select:text;user-select:text}';
    document.head.appendChild(s); });
})();
