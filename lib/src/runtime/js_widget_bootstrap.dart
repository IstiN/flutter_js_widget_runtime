/// Shared JavaScript bootstrap injected before a widget's JS code.
///
/// It defines the `jsr` API, `console`, timers and
/// `requestAnimationFrame`. The runtime must provide a global `sendMessage`
/// function that accepts `(channelName, jsonString)`.
///
/// Hosts can extend `jsr` with host-specific APIs by evaluating additional JS
/// after the bootstrap. For example, YoLoIT may add `jsr.yoloit = {...}`
/// before the widget code runs.
const String kJsWidgetBootstrap = r'''
var __cbs = {};
var __iv_cbs = {};
var __raf_cbs = {};

// Keep host-originated callback delivery in pre-parsed bootstrap functions.
// The VM backends still supply the id/value, but no longer re-parse the
// callback lookup/delete prologue for every promise, timer, or RAF tick.
function __jsrResolve(id,value){
  var cb=__cbs[id];
  if(!cb)return;
  cb(value);
  delete __cbs[id];
}
function __jsrInterval(id){
  var cb=__iv_cbs[id];
  if(cb)cb();
}
function __jsrRaf(id,elapsed){
  var cb=__raf_cbs[id];
  if(!cb)return;
  cb(elapsed);
  delete __raf_cbs[id];
}

// Cross-engine routing tag: on macOS (JSC) the native sendMessage callback
// is process-global and dispatches through the LAST-created runtime's
// channel map. Every message payload below carries the engine __IID so the
// Dart-side router can deliver it to the OWNING engine (see
// _installGlobalChannelRouter in js_widget_engine_flutter_js.dart).
function __tag(payload){
  if(payload===undefined||payload===null)return '{"iid":"'+__IID+'"}';
  if(typeof payload==='string'){
    // Plain-id channels (clearInterval/cancelAnimationFrame): wrap as
    // {iid, id} — the Dart router unwraps and delivers the raw id.
    try{
      var o=JSON.parse(payload);
      if(o&&typeof o==='object'){o.iid=__IID;return JSON.stringify(o);}
    }catch(e){}
    return '{"iid":"'+__IID+'","id":'+JSON.stringify(payload)+'}';
  }
  return payload;
}
function __send(ch,payload){sendMessage(ch,__tag(payload));}

// Monotonic counter for unique IDs — far cheaper than Math.random()+Date.now()
// which was called on every timer, RAF, and promise callback.
var __idCounter = 0;
var __nid = function(){return 'i'+(++__idCounter);};

// Warm-bytes resolve: the isolate worker delivers big host-call results
// (GLBs, decoded RGBA textures) as raw typed data instead of a base64
// string literal — QuickJS parses a 20MB JS string literal in seconds and
// would then base64-decode it again. The Dart side ships the bytes next to
// the resolve message and stashes them under the resolve id; this helper
// pulls them into a real Uint8Array through the __jsrWarmFill bytes host
// function and resolves the promise with {..value, bytes}. Engines without
// the bytes export never see this path (their resolves stay inline base64).
function __jsrWarmResolve(id, value, size){
  var cb = __cbs[id];
  if(!cb) return;
  delete __cbs[id];
  var a = new Uint8Array(size|0);
  __jsrWarmFill(String(id), a);
  value.bytes = a;
  cb(value);
}

// Reusable argument-joiner: avoids Array.prototype.slice.call(arguments)
// allocation on every console call.
function __joinArgs(a){
  var n=a.length;
  if(n===0)return '';
  if(n===1)return String(a[0]);
  var s=String(a[0]);
  for(var i=1;i<n;i++){s+=' '+String(a[i]);}
  return s;
}

var __timers = {};
var console = {
  log:   function(){__send('__jsr_log', __joinArgs(arguments));},
  warn:  function(){__send('__jsr_log', '[W] '+__joinArgs(arguments));},
  error: function(){__send('__jsr_log', '[E] '+__joinArgs(arguments));},
  // info/debug share the log channel (no separate level exists on the
  // host side); time/timeEnd are the official-module pairing used by
  // webgl_instancing_scatter/performance build timings — a missing label
  // degrades to an empty string instead of throwing.
  info:  function(){__send('__jsr_log', __joinArgs(arguments));},
  debug: function(){__send('__jsr_log', __joinArgs(arguments));},
  time:  function(l){__timers[''+l]=Date.now();},
  timeEnd: function(l){ var k=''+l, t0=__timers[k]; if(t0===undefined)return;
                        delete __timers[k];
                        __send('__jsr_log', k+': '+(Date.now()-t0)+'ms'); }
};

var setTimeout = function(fn,ms){ var id=__nid(); __iv_cbs[id]=function(){delete __iv_cbs[id];fn();}; __send('__jsr_set_interval','{"id":"'+id+'","ms":'+(ms||0)+',"once":true}'); return id; };
var clearTimeout = function(id){ __send('__jsr_clear_interval', String(id)); };
var setInterval = function(fn,ms){ var id=__nid(); __iv_cbs[id]=fn; __send('__jsr_set_interval','{"id":"'+id+'","ms":'+(ms||1000)+'}'); return id; };
var clearInterval = function(id){ __send('__jsr_clear_interval', String(id)); delete __iv_cbs[String(id)]; };

var requestAnimationFrame = function(fn){ var id=__nid(); __raf_cbs[id]=fn; __send('__jsr_raf','{"id":"'+id+'","iid":"'+__IID+'"}'); return id; };
var cancelAnimationFrame = function(id){ delete __raf_cbs[String(id)]; __send('__jsr_caf', String(id)); };

// THREE.Timer expects the DOM high-resolution-clock shape. Date.now is the
// portable millisecond fallback on QuickJS/JSC; browsers keep native
// performance.now untouched.
if (typeof performance === 'undefined') {
  var performance = {now: function(){ return Date.now(); }};
}

var jsr = {
  // Easing helpers for animations and tweening in widget code. The short
  // names (easeIn, backOut, bounce, elastic) are the originals; the
  // canonical long names are aliases assigned right after the literal.
  ease: {
    linear: function(t){ return t; },
    easeIn: function(t){ return t*t; },
    easeOut: function(t){ return 1-(1-t)*(1-t); },
    easeInOut: function(t){ return t<0.5?2*t*t:1-Math.pow(-2*t+2,2)/2; },
    easeInOutCubic: function(t){ return t<0.5?4*t*t*t:1-Math.pow(-2*t+2,3)/2; },
    easeInOutQuart: function(t){ return t<0.5?8*t*t*t*t:1-Math.pow(-2*t+2,4)/2; },
    easeOutExpo: function(t){ return t===1?1:1-Math.pow(2,-10*t); },
    bounce: function(t){ var n=7.5625,d=2.75; if(t<1/d){ return n*t*t; } else if(t<2/d){ t-=1.5/d; return n*t*t+0.75; } else if(t<2.5/d){ t-=2.25/d; return n*t*t+0.9375; } else { t-=2.625/d; return n*t*t+0.984375; } },
    elastic: function(t){ if(t===0||t===1)return t; var c4=(2*Math.PI)/3; return -Math.pow(2,10*t-10)*Math.sin((t*10-10.75)*c4); },
    backIn: function(t){ var c1=1.70158,c3=c1+1; return c3*t*t*t-c1*t*t; },
    backOut: function(t){ var c1=1.70158,c3=c1+1; return 1+c3*Math.pow(t-1,3)+c1*Math.pow(t-1,2); },
    // cubicBezier(x1, y1, x2, y2) -> easing function(t), CSS-style timing
    // curve. x1/x2 must be within [0,1] (CSS restriction, not enforced);
    // y is unconstrained, so overshoot curves work. Solved with
    // Newton-Raphson and a bisection fallback for flat derivatives.
    cubicBezier: function(x1,y1,x2,y2){
      var cx=3*x1, bx=3*(x2-x1)-cx, ax=1-cx-bx;
      var cy=3*y1, by=3*(y2-y1)-cy, ay=1-cy-by;
      var sampleX=function(t){ return ((ax*t+bx)*t+cx)*t; };
      var sampleY=function(t){ return ((ay*t+by)*t+cy)*t; };
      var slopeX=function(t){ return (3*ax*t+2*bx)*t+cx; };
      return function(x){
        if(x<=0)return 0; if(x>=1)return 1;
        var t=x, i, e, d, lo, hi, cur;
        for(i=0;i<8;i++){ e=sampleX(t)-x; if(Math.abs(e)<1e-6) return sampleY(t); d=slopeX(t); if(Math.abs(d)<1e-6) break; t-=e/d; }
        lo=0; hi=1; t=x;
        for(i=0;i<24;i++){ cur=sampleX(t); if(Math.abs(cur-x)<1e-6) break; if(x>cur) lo=t; else hi=t; t=(lo+hi)/2; }
        return sampleY(t);
      };
    },
  },

  // Declarative motion helpers (Motion-Canvas-style tweening). All time
  // values are ELAPSED MILLISECONDS (requestAnimationFrame units). tween
  // clamps to from/to outside its window, so results can be assigned
  // straight into the rendered tree; easing is an easing function or the
  // STRING name of a jsr.ease entry (default: linear).
  motion: {
    tween: function(ms, startMs, durationMs, from, to, easing){
      var t = durationMs > 0 ? (ms - startMs) / durationMs : 1;
      if (t < 0) t = 0; else if (t > 1) t = 1;
      return from + (to - from) * jsr._easeFn(easing)(t);
    },
    // Clamps v into [inMin, inMax], then maps through the easing onto
    // [outMin, outMax]. Reversed output ranges work (outMin > outMax).
    mapRange: function(v, inMin, inMax, outMin, outMax, easing){
      if (inMax === inMin) return outMin;
      var t = (v - inMin) / (inMax - inMin);
      if (t < 0) t = 0; else if (t > 1) t = 1;
      return outMin + (outMax - outMin) * jsr._easeFn(easing)(t);
    },
    clamp: function(v, min, max){ return Math.min(Math.max(v, min), max); },
    // Zero-centered sine for beat-synced motion:
    // amplitude * sin(2*pi * ms / periodMs + phase) — phase in radians.
    wave: function(ms, periodMs, amplitude, phase){
      return amplitude * Math.sin((2 * Math.PI * ms) / periodMs + (phase || 0));
    },
  },

  // Resolves an easing argument: function passes through, a string names a
  // jsr.ease entry, anything else falls back to linear.
  _easeFn: function(e){
    if (typeof e === 'function') return e;
    if (typeof e === 'string' && jsr.ease[e]) return jsr.ease[e];
    return jsr.ease.linear;
  },

  // Offline audio synthesis: oscillators, ADSR envelopes, and note names
  // render into Float32 PCM that crosses to the host's onAudioSynthesis
  // callback through the binary lane. This is not realtime WebAudio graph
  // playback; hosts may encode/export/mix the returned PCM as they like.
  audio: {
    synth: function(opts){ return new __JsAudioSynth(opts); },
    noteToFrequency: function(note){ return __jsrAudioNoteFrequency(note); },
  },

  render: function(tree){ try{ tree.__iid = __IID; }catch(e){} __send('__jsr_render', JSON.stringify(tree)); },

  setTitle: function(t){ __send('__jsr_set_title', String(t)); },

  fetchJson: function(url,opts){
    return new Promise(function(resolve,reject){
      var id=__nid();
      __cbs[id]=function(r){if(r&&r.__error)reject(new Error(r.__error));else resolve(r);};
      __send('__jsr_fetch', JSON.stringify({id:id,url:url,method:(opts&&opts.method)||'GET',headers:(opts&&opts.headers)||{},body:(opts&&opts.body)||null}));
    });
  },

  exec: function(cmd){
    return new Promise(function(resolve,reject){
      var id=__nid();
      __cbs[id]=function(r){if(r&&r.__error)reject(new Error(r.__error));else resolve(r);};
      __send('__jsr_exec', JSON.stringify({id:id,cmd:cmd}));
    });
  },

  // Open a URL in the host's external browser. Resolves true when the
  // launch was accepted; rejects when the host does not support it —
  // .catch() and degrade (e.g. render the link as text).
  openUrl: function(url){
    return new Promise(function(resolve,reject){
      var id=__nid();
      __cbs[id]=function(r){if(r&&r.__error)reject(new Error(r.__error));else resolve(r);};
      __send('__jsr_open_url', JSON.stringify({id:id,url:String(url)}));
    });
  },

  // Generic host-provided async capability: jsr.hostCall('asr.record', {...})
  // is routed to the host's onHostCall handler (JsRuntimeConfig). Host
  // shims (jsr.fa.*, jsr.yoloit) build on this instead of hardcoding
  // channels — the runtime stays free of host concepts.
  hostCall: function(name,args){
    return new Promise(function(resolve,reject){
      var id=__nid();
      __cbs[id]=function(r){if(r&&r.__error)reject(new Error(r.__error));else resolve(r);};
      __send('__jsr_host_call', JSON.stringify({id:id,name:String(name),args:args||{}}));
    });
  },

  // Base64 encoder for typed arrays / ArrayBuffers — the JS-side half of
  // the binary lane (`jsr.hostCallBinary`). Pure ES5, no TextCursor deps.
  // (The alphabet is split across concatenated literals on purpose: single
  // high-entropy literals get eaten by secret-scanning editors.)
  b64encode: function(data){
    // Typed arrays encode their BYTE IMAGE (a Float32Array yields its 4
    // bytes per element, views only their visible range); ArrayBuffers
    // and array-likes encode element-wise as before.
    var u8;
    if (data instanceof Uint8Array) u8 = data;
    else if (data && data.buffer) {
      u8 = new Uint8Array(data.buffer, data.byteOffset || 0, data.byteLength);
    } else u8 = new Uint8Array(data);
    // Fused encoder: two 12-bit indices per triplet index a 4096-entry
    // pair table of 2-char strings; quads land in a pre-sized Uint16Array
    // and leave through one chunked String.fromCharCode + join. Output is
    // byte-identical to the historical per-char concatenation (same
    // alphabet, same padding) but far cheaper per frame: the old loop
    // spent ~50ms of QuickJS time on an 868KB R1 geometry envelope.
    var A = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz' + '0123456789' + '+/';
    var len = u8.length;
    if (len === 0) return '';
    var pairTable = jsr._b64PairTable ||
      (jsr._b64PairTable = (function(){
        var t = new Array(4096);
        for (var hi = 0; hi < 64; hi++)
          for (var lo = 0; lo < 64; lo++)
            t[(hi << 6) | lo] = A[hi] + A[lo];
        return t;
      })());
    var full = (len / 3) | 0;
    var rem = len - full * 3;
    var quadCount = full * 4 + (rem ? 4 : 0);
    var codes = new Uint16Array(quadCount);
    var q = 0;
    for (var i = 0; i < full; i++) {
      var o = i * 3;
      var n = (u8[o] << 16) | (u8[o + 1] << 8) | u8[o + 2];
      var pair = pairTable[(n >> 12) & 0xfff];
      codes[q++] = pair.charCodeAt(0);
      codes[q++] = pair.charCodeAt(1);
      pair = pairTable[n & 0xfff];
      codes[q++] = pair.charCodeAt(0);
      codes[q++] = pair.charCodeAt(1);
    }
    var tail = full * 3;
    if (rem === 1) {
      var n1 = u8[tail] << 16;
      var p1 = pairTable[(n1 >> 12) & 0xfff];
      codes[q++] = p1.charCodeAt(0);
      codes[q++] = p1.charCodeAt(1);
      codes[q++] = 61; // '='
      codes[q++] = 61; // '='
    } else if (rem === 2) {
      var n2 = (u8[tail] << 16) | (u8[tail + 1] << 8);
      var p2a = pairTable[(n2 >> 12) & 0xfff];
      codes[q++] = p2a.charCodeAt(0);
      codes[q++] = p2a.charCodeAt(1);
      // Third char is A[(n2 >> 6) & 63]; index the pair table with a zero
      // low sextet and keep only the high char.
      codes[q++] = pairTable[((n2 >> 6) & 0x3f) << 6].charCodeAt(0);
      codes[q++] = 61; // '='
    }
    var CHUNK = 8192;
    if (quadCount <= CHUNK) return String.fromCharCode.apply(null, codes);
    var parts = [];
    for (var off = 0; off < quadCount; off += CHUNK) {
      parts.push(String.fromCharCode.apply(
        null, quadCount - off < CHUNK ? codes.subarray(off) : codes.subarray(off, off + CHUNK)));
    }
    return parts.join('');
  },

  // Fire-and-forget BINARY lane: jsr.hostCallBinary('scene.transforms', b64)
  // delivers (name, bytes) to the host's onHostCallBinary handler with NO
  // JSON body parse and NO promise round trip — the cheapest JS->Dart path
  // for per-frame bulk data (transforms, particles, audio levels). Send
  // bytes via jsr.b64encode(new Uint8Array(f32.buffer)). Errors (unknown
  // host, malformed payload) are dropped: probe with jsr.hostCall probing
  // or design the widget to degrade. `name` must not contain spaces.
  hostCallBinary: function(name, data){
    var n = String(name).replace(/[^A-Za-z0-9._\-]/g, '_');
    // Native bytes lane: a typed array crosses by (pointer, length) with
    // zero encode. Subarray views send only their visible range.
    if (typeof __jsrSendBytes === 'function' && data &&
        typeof data === 'object' && data.buffer) {
      __jsrSendBytes(n, new Uint8Array(data.buffer,
        data.byteOffset || 0, data.byteLength));
      return;
    }
    // String path: pre-encoded b64 passes through, typed arrays on
    // engines without the native lane encode first.
    var b64 = (typeof data === 'string') ? data : jsr.b64encode(data);
    var d = String(b64 == null ? '' : b64);
    // Engines with per-engine isolation (QuickJS) advertise __JSR_RAW_BINARY__:
    // skip the {iid,id} wrapper — a plain `<name> <base64>` string crosses
    // with zero JSON work on either side. Shared-runtime engines keep the
    // tagged path for correct cross-engine routing.
    var d2 = n + ' ' + d;
    if (typeof __JSR_RAW_BINARY__ !== 'undefined') {
      sendMessage('__jsr_host_call_binary', d2);
    } else {
      __send('__jsr_host_call_binary', d2);
    }
  },

  // Self-screenshot: resolves with a host-produced capture of the widget's
  // rendered tree ({path, width, height} where supported). Hosts without a
  // capture handler reject — probe or try/catch and degrade.
  capture: function(opts){
    return new Promise(function(resolve,reject){
      var id=__nid();
      __cbs[id]=function(r){if(r&&r.__error)reject(new Error(r.__error));else resolve(r);};
      __send('__jsr_capture', JSON.stringify({id:id,opts:opts||{}}));
    });
  },

  storage:{
    _c:{},
    get:function(key){
      if(key in this._c)return Promise.resolve(this._c[key]);
      var self=this;
      return new Promise(function(resolve){
        var id=__nid();
        __cbs[id]=function(v){self._c[key]=v;resolve(v);};
        __send('__jsr_storage_get', JSON.stringify({id:id,key:key}));
      });
    },
    set:function(key,val){
      this._c[key]=val;
      __send('__jsr_storage_set', JSON.stringify({key:key,value:val}));
      return Promise.resolve();
    }
  },

  // Structured state for CLI (jsr app:state)
  exportState:function(obj){__send('__jsr_export_state', JSON.stringify(obj||{}));},

  // Event handler registration — called from IIFE widgets:
  //   jsr.onEvent(function handleEvent(actionId, payload) { ... });
  _handler: null,
  onEvent: function(fn){ jsr._handler = fn; },

  // Keyboard handler registration for game-style widgets:
  //   jsr.onKey(function(ev) { ... });
  // ev = {key:'a'|'arrowLeft'|'arrowRight'|'arrowUp'|'arrowDown'|'space'|...,
  //       code:'KeyA', down:true|false, repeat:true|false}
  _keyHandler: null,
  onKey: function(fn){ jsr._keyHandler = fn; },

  // Theme — updated by Dart when the user switches themes
  theme: {isDark:true,bg:'#0f172a',surface:'#1e293b',surfaceAlt:'#293548',border:'#334155',borderBright:'#475569',accent:'#818cf8',accent2:'#a78bfa',onAccent:'#0f172a',text:'#f1f5f9',muted:'#64748b'},
  _onThemeChange: null,
  onThemeChange: function(fn){ jsr._onThemeChange = fn; },

  // Viewport — the actual size the host allotted to the widget (tile,
  // panel, full screen), in logical px. Updated via the 'viewport' host
  // event; null until the host reports its first layout.
  _viewport: null,
  _viewportHandler: null,
  viewport: function(){ return jsr._viewport; },
  onViewport: function(fn){ jsr._viewportHandler = fn; },

  // Material 3 window size classes: <600 compact, 600-840 medium, >840 expanded.
  breakpoint: function(w){
    var vw = (typeof w === 'number') ? w : (jsr._viewport && jsr._viewport.width) || 0;
    return vw < 600 ? 'compact' : (vw < 840 ? 'medium' : 'expanded');
  },

  // Pick a value for the current viewport breakpoint; falls back to the
  // nearest defined tier.
  adaptive: function(map){
    if (!map) return undefined;
    var bp = jsr.breakpoint();
    if (map[bp] !== undefined) return map[bp];
    if (bp === 'expanded') return map.medium !== undefined ? map.medium : map.compact;
    if (bp === 'medium') return map.compact !== undefined ? map.compact : map.expanded;
    return map.medium !== undefined ? map.medium : map.expanded;
  },

  // Encrypted secure storage — sandboxed per widget ID
  secrets:{
    get:function(key){
      return new Promise(function(resolve){
        var id=__nid();
        __cbs[id]=function(v){resolve(v);};
        __send('__jsr_secrets_get', JSON.stringify({id:id,key:key}));
      });
    },
    set:function(key,val){
      return new Promise(function(resolve){
        var id=__nid();
        __cbs[id]=function(ok){resolve(ok);};
        __send('__jsr_secrets_set', JSON.stringify({id:id,key:key,value:val}));
      });
    },
    delete:function(key){
      return new Promise(function(resolve){
        var id=__nid();
        __cbs[id]=function(ok){resolve(ok);};
        __send('__jsr_secrets_set', JSON.stringify({id:id,key:key,value:null}));
      });
    }
  },

  showError:function(msg){
    jsr.render({type:'center',child:{type:'padding',padding:[16,16,16,16],child:{
      type:'column',mainAxisSize:'min',children:[
        {type:'text',data:'\u26a0\ufe0f',style:{fontSize:28}},
        {type:'sizedBox',height:8},
        {type:'text',data:String(msg),style:{color:'#ef4444',fontSize:13,textAlign:'center'}}
      ]
    }}});
  },

  loadAsset: function(path) {
    return new Promise(function(resolve) {
      var id = __nid();
      __cbs[id] = function(v) { resolve(v); };
      __send('__jsr_load_asset', JSON.stringify({id: id, path: path}));
    });
  },

  // 3D scene API. The host provides the actual engine via Js3dHost.
  scene3d: {
    _send: function(kind, sceneId, payload) {
      __send('__jsr_scene3d_command', JSON.stringify({
        kind: kind,
        sceneId: sceneId,
        payload: payload || {}
      }));
    },
    create: function(sceneId, config) {
      this._send('create', sceneId, config);
    },
    destroy: function(sceneId) {
      this._send('destroy', sceneId);
    },
    addModel: function(sceneId, options) {
      this._send('addModel', sceneId, options);
    },
    removeModel: function(sceneId, modelId) {
      this._send('removeModel', sceneId, {modelId: modelId});
    },
    setTransform: function(sceneId, modelId, transform) {
      var payload = {modelId: modelId};
      if (transform) {
        for (var k in transform) { payload[k] = transform[k]; }
      }
      this._send('setTransform', sceneId, payload);
    },
    // Batched transforms: one bridge message instead of N.
    // items = [{modelId, position?, rotation?, scale?}, ...]
    setTransforms: function(sceneId, items) {
      this._send('setTransforms', sceneId, {items: items || []});
    },
    // options: an animation name (string, skeletal), or an object
    // {name, loop, speed} for skeletal animations / {axis, speed} for the
    // built-in axis rotation.
    playAnimation: function(sceneId, modelId, options) {
      var payload = {modelId: modelId};
      if (typeof options === 'string') {
        payload.name = options;
      } else if (options) {
        for (var k in options) { payload[k] = options[k]; }
      }
      this._send('playAnimation', sceneId, payload);
    },
    stopAnimation: function(sceneId, modelId) {
      this._send('stopAnimation', sceneId, {modelId: modelId});
    },
    // Tap picking: handler receives {modelId, point:[x,y,z]} for the nearest
    // hit, or {modelId: null} on a miss.
    _tapHandlers: {},
    onTap: function(sceneId, fn) {
      this._tapHandlers[sceneId] = fn;
    },
    setCamera: function(sceneId, camera) {
      this._send('setCamera', sceneId, camera);
    },
    setLight: function(sceneId, light) {
      this._send('setLight', sceneId, light);
    }
  }
};

// Offline synthesis state is per-track, so several named exports can be
// rendered from the same widget without cross-track event leakage.
var __jsrAudioTrackCounter = 0;
var __jsrAudioMaxSamples = 16777216; // 16 Mi Float32 = 64 MiB PCM ceiling
var __jsrAudioMaxDuration = 120; // seconds — widget audio, not a DAW session

function __jsrAudioNumber(opts, key, def, min, max, label){
  var v = opts ? opts[key] : undefined;
  if (v === undefined || v === null) return def;
  v = Number(v);
  if (!isFinite(v) || v < min || v > max) {
    throw new Error('audio.synth: ' + label + ' must be a number from ' +
      min + ' to ' + max);
  }
  return v;
}

function __jsrAudioName(name){
  var raw = (name === undefined || name === null) ? '' : String(name);
  var safe = raw.toLowerCase()
    .replace(/[^a-z0-9._-]+/g, '_')
    .replace(/^_+|_+$/g, '')
    .substring(0, 80);
  return safe || ('synth-' + (++__jsrAudioTrackCounter));
}

function __jsrAudioNoteFrequency(note){
  if (typeof note === 'number') {
    if (isFinite(note) && note > 0 && note <= 20000) return note;
    throw new Error('audio.synth: note frequency must be 1..20000 Hz');
  }
  var m = /^\s*([A-Ga-g])\s*([#bB]?)\s*(-?\d{1,2})\s*$/.exec(String(note));
  if (!m) throw new Error('audio.synth: unsupported note name "' + note + '"');
  var semis = {c:0, d:2, e:4, f:5, g:7, a:9, b:11};
  var midi = (parseInt(m[3], 10) + 1) * 12 + semis[m[1].toLowerCase()];
  if (m[2] === '#' || m[2] === '\u266f') midi++;
  if (m[2] === 'b' || m[2] === 'B' || m[2] === '\u266d') midi--;
  if (midi < 0 || midi > 127) {
    throw new Error('audio.synth: note is outside MIDI range 0..127');
  }
  return 440 * Math.pow(2, (midi - 69) / 12);
}

function __jsrAudioFilter(spec){
  if (spec === undefined || spec === null) return null;
  if (typeof spec !== 'object') {
    throw new Error('audio.synth: filter must be an object');
  }
  var type = String(spec.type || 'lowpass').toLowerCase();
  if (['lowpass', 'highpass', 'bandpass'].indexOf(type) < 0) {
    throw new Error('audio.synth: unsupported filter type "' + type + '"');
  }
  return {
    type: type,
    frequency: __jsrAudioNumber(spec, 'frequency', 1000, 1, 20000, 'filter.frequency'),
    frequencyEnd: spec.frequencyEnd === undefined || spec.frequencyEnd === null
      ? null
      : __jsrAudioNumber(
          spec, 'frequencyEnd', 0, 1, 20000, 'filter.frequencyEnd'),
    q: __jsrAudioNumber(spec, 'q', 0.707, 0.01, 24, 'filter.q'),
  };
}

function __jsrAudioLfo(spec, label, defaultRate, defaultDepth, maxDepth){
  if (spec === undefined || spec === null) return null;
  if (typeof spec !== 'object') {
    throw new Error('audio.synth: ' + label + ' must be an object');
  }
  return {
    rate: __jsrAudioNumber(spec, 'rate', defaultRate, 0.01, 100, label + '.rate'),
    depth: __jsrAudioNumber(
      spec, 'depth', defaultDepth, 0, maxDepth, label + '.depth'),
  };
}

function __jsrAudioFm(spec){
  if (spec === undefined || spec === null) return null;
  if (typeof spec !== 'object') {
    throw new Error('audio.synth: fm must be an object');
  }
  if (spec.modFrequency !== undefined && spec.modFrequency !== null) {
    throw new Error(
      'audio.synth: fm.modFrequency is not supported; use fm.ratio of the carrier');
  }
  return {
    ratio: __jsrAudioNumber(spec, 'ratio', 1, 0.01, 100, 'fm.ratio'),
    index: __jsrAudioNumber(spec, 'index', 2, 0, 48, 'fm.index'),
  };
}

function __jsrAudioEffects(spec){
  if (spec === undefined || spec === null) return [];
  var list = spec instanceof Array ? spec : [spec];
  if (list.length > 8) {
    throw new Error('audio.synth: track effect limit is 8');
  }
  var out = [];
  for (var i = 0; i < list.length; i++) {
    var raw = list[i];
    if (!raw || typeof raw !== 'object') {
      throw new Error('audio.synth: effect must be an object');
    }
    var type = String(raw.type || '').toLowerCase();
    if (type === 'delay') {
      out.push({
        type: type,
        time: __jsrAudioNumber(raw, 'time', 0.25, 0.001, 5, 'delay.time'),
        feedback: __jsrAudioNumber(raw, 'feedback', 0.35, 0, 0.95, 'delay.feedback'),
        mix: __jsrAudioNumber(raw, 'mix', 0.35, 0, 1, 'delay.mix'),
      });
    } else if (type === 'reverb') {
      out.push({
        type: type,
        decay: __jsrAudioNumber(raw, 'decay', 1.2, 0.05, 10, 'reverb.decay'),
        mix: __jsrAudioNumber(raw, 'mix', 0.3, 0, 1, 'reverb.mix'),
      });
    } else {
      throw new Error('audio.synth: unsupported effect type "' + type + '"');
    }
  }
  return out;
}

function __jsrAudioEffectTailSeconds(effects){
  var tail = 0;
  for (var i = 0; i < effects.length; i++) {
    var ef = effects[i];
    var seconds = ef.type === 'delay' ? ef.time * 4 : ef.decay;
    if (seconds > tail) tail = seconds;
  }
  return tail;
}

function __jsrAudioApplyDelay(pcm, sampleRate, channels, ef){
  var delaySamples = Math.max(1, Math.round(ef.time * sampleRate));
  var buffers = [];
  var positions = [];
  for (var c = 0; c < channels; c++) {
    buffers.push(new Float32Array(delaySamples));
    positions.push(0);
  }
  for (var i = 0; i < pcm.length; i += channels) {
    for (var ch = 0; ch < channels; ch++) {
      var at = i + ch;
      var pos = positions[ch];
      var wet = buffers[ch][pos];
      buffers[ch][pos] = pcm[at] + wet * ef.feedback;
      positions[ch] = (pos + 1) % delaySamples;
      pcm[at] = pcm[at] * (1 - ef.mix) + wet * ef.mix;
    }
  }
}

function __jsrAudioApplyReverb(pcm, sampleRate, channels, ef){
  // Small parallel comb bank plus a one-pole diffuser: cheap enough for a
  // widget-sized offline render, and bounded by the mix/feedback ranges.
  var combSeconds = [0.023, 0.0297, 0.0371, 0.0411];
  var combs = combSeconds.length;
  var buffers = [];
  var positions = [];
  var gains = [];
  for (var ch = 0; ch < channels; ch++) {
    for (var c = 0; c < combs; c++) {
      var samples = Math.max(2, Math.round(combSeconds[c] * sampleRate));
      // Tiny per-channel offsets keep stereo decorrelated without a second IR.
      if (ch > 0) samples += ch * 7 + c;
      buffers.push(new Float32Array(samples));
      positions.push(0);
      gains.push(Math.min(0.9, Math.pow(0.001, combSeconds[c] / ef.decay)));
    }
  }
  var diffusers = [];
  var diffuserPositions = [];
  for (var channel = 0; channel < channels; channel++) {
    diffusers.push(new Float32Array(Math.max(2, Math.round(0.005 * sampleRate))));
    diffuserPositions.push(0);
  }
  for (var frame = 0; frame < pcm.length; frame += channels) {
    for (var channelAt = 0; channelAt < channels; channelAt++) {
      var at = frame + channelAt;
      var input = pcm[at];
      var wet = 0;
      for (var combAt = 0; combAt < combs; combAt++) {
        // Buffers are channel-major; the four combs follow their channel.
        var index = channelAt * combs + combAt;
        var buffer = buffers[index];
        var pos = positions[index];
        var delayed = buffer[pos];
        buffer[pos] = input + delayed * gains[index];
        positions[index] = (pos + 1) % buffer.length;
        wet += delayed;
      }
      wet /= combs;
      var diffuser = diffusers[channelAt];
      var diffuserPos = diffuserPositions[channelAt];
      var diffused = diffuser[diffuserPos];
      diffuser[diffuserPos] = wet * 0.5 + diffused * 0.5;
      diffuserPositions[channelAt] =
        (diffuserPos + 1) % diffuser.length;
      pcm[at] = input * (1 - ef.mix) + diffused * ef.mix;
    }
  }
}

function __jsrAudioApplyTrackEffects(pcm, sampleRate, channels, effects){
  for (var i = 0; i < effects.length; i++) {
    var ef = effects[i];
    if (ef.type === 'delay') {
      __jsrAudioApplyDelay(pcm, sampleRate, channels, ef);
    } else if (ef.type === 'reverb') {
      __jsrAudioApplyReverb(pcm, sampleRate, channels, ef);
    }
  }
}

function __jsrAudioBiquad(out, type, cutoff, q, sampleRate){
  var nyquist = sampleRate * 0.499;
  if (cutoff > nyquist) cutoff = nyquist;
  if (cutoff < 1) cutoff = 1;
  var w0 = Math.PI * 2 * cutoff / sampleRate;
  var cosine = Math.cos(w0);
  var alpha = Math.sin(w0) / (2 * q);
  var a0 = 1 + alpha;
  var b0;
  var b1;
  var b2;
  if (type === 'lowpass') {
    var oneMinusCosine = 1 - cosine;
    b0 = oneMinusCosine / 2;
    b1 = oneMinusCosine;
    b2 = oneMinusCosine / 2;
  } else if (type === 'highpass') {
    var onePlusCosine = 1 + cosine;
    b0 = onePlusCosine / 2;
    b1 = -onePlusCosine;
    b2 = onePlusCosine / 2;
  } else {
    b0 = alpha;
    b1 = 0;
    b2 = -alpha;
  }
  out.b0 = b0 / a0;
  out.b1 = b1 / a0;
  out.b2 = b2 / a0;
  out.a1 = -2 * cosine / a0;
  out.a2 = (1 - alpha) / a0;
}

function __JsAudioSynth(opts){
  opts = opts || {};
  this.sampleRate = Math.round(__jsrAudioNumber(
    opts, 'sampleRate', 44100, 8000, 192000, 'sampleRate'));
  this.channels = Math.round(__jsrAudioNumber(
    opts, 'channels', 2, 1, 2, 'channels'));
  this.duration = opts.duration === undefined || opts.duration === null
    ? null
    : __jsrAudioNumber(
        opts, 'duration', 0, 0.001, __jsrAudioMaxDuration, 'duration');
  this.name = __jsrAudioName(opts.name);
  this.effects = __jsrAudioEffects(opts.effects);
  this.events = [];
}

__JsAudioSynth.prototype.osc = function(opts){
  if (this.events.length >= 4096) {
    throw new Error('audio.synth: event limit is 4096 per track');
  }
  opts = opts || {};
  var type = String(opts.type || opts.wave || 'sine').toLowerCase();
  if (type === 'white') type = 'noise';
  if (['sine', 'square', 'sawtooth', 'triangle', 'noise'].indexOf(type) < 0) {
    throw new Error('audio.synth: unsupported oscillator type "' + type + '"');
  }
  var frequency = type === 'noise'
    ? 0
    : __jsrAudioNumber(opts, 'frequency', 0, 1, 20000, 'frequency');
  if (type !== 'noise' && frequency <= 0) {
    throw new Error('audio.synth: frequency is required for ' + type);
  }
  var frequencyEnd = opts.frequencyEnd === undefined || opts.frequencyEnd === null
    ? 0
    : __jsrAudioNumber(opts, 'frequencyEnd', 0, 1, 20000, 'frequencyEnd');
  var noiseColor = null;
  if (type === 'noise') {
    noiseColor = String(opts.noiseColor || 'white').toLowerCase();
    if (['white', 'pink', 'brown'].indexOf(noiseColor) < 0) {
      throw new Error(
        'audio.synth: unsupported noiseColor "' + noiseColor + '"');
    }
  } else if (opts.noiseColor !== undefined && opts.noiseColor !== null) {
    throw new Error('audio.synth: noiseColor is only valid for type "noise"');
  }
  this.events.push({
    type: type,
    frequency: frequency,
    frequencyEnd: frequencyEnd,
    detune: __jsrAudioNumber(opts, 'detune', 0, -4800, 4800, 'detune'),
    start: __jsrAudioNumber(
      opts, 'start', 0, 0, __jsrAudioMaxDuration, 'start'),
    duration: __jsrAudioNumber(
      opts, 'duration', 0.25, 0.001, __jsrAudioMaxDuration, 'duration'),
    gain: __jsrAudioNumber(opts, 'gain', 0.8, 0, 1, 'gain'),
    attack: __jsrAudioNumber(opts, 'attack', 0.005, 0, 10, 'attack'),
    decay: __jsrAudioNumber(opts, 'decay', 0.02, 0, 10, 'decay'),
    sustain: __jsrAudioNumber(opts, 'sustain', 0.7, 0, 1, 'sustain'),
    release: __jsrAudioNumber(opts, 'release', 0.05, 0, 10, 'release'),
    pan: __jsrAudioNumber(opts, 'pan', 0, -1, 1, 'pan'),
    noiseColor: noiseColor,
    filter: __jsrAudioFilter(opts.filter),
    vibrato: __jsrAudioLfo(opts.vibrato, 'vibrato', 5, 20, 480),
    tremolo: __jsrAudioLfo(opts.tremolo, 'tremolo', 5, 0.5, 1),
    drive: __jsrAudioNumber(opts, 'drive', 0, 0, 20, 'drive'),
    driveMix: __jsrAudioNumber(opts, 'driveMix', 1, 0, 1, 'driveMix'),
    fm: __jsrAudioFm(opts.fm),
  });
  return this;
};

__JsAudioSynth.prototype.note = function(note, opts){
  opts = opts || {};
  var copy = {};
  for (var k in opts) copy[k] = opts[k];
  if (copy.frequency === undefined) copy.frequency = __jsrAudioNoteFrequency(note);
  return this.osc(copy);
};

__JsAudioSynth.prototype.render = function(){
  var self = this;
  return new Promise(function(resolve, reject){
    var sampleRate = self.sampleRate;
    var channels = self.channels;
    var totalSeconds = self.duration;
    var events = self.events;
    if (events.length === 0) {
      reject(new Error('audio.synth: track has no osc/note events'));
      return;
    }
    if (totalSeconds === null) {
      totalSeconds = 0;
      for (var e = 0; e < events.length; e++) {
        var end = events[e].start + events[e].duration + events[e].release;
        if (end > totalSeconds) totalSeconds = end;
      }
      totalSeconds += __jsrAudioEffectTailSeconds(self.effects);
      if (totalSeconds <= 0 || totalSeconds > __jsrAudioMaxDuration) {
        reject(new Error('audio.synth: rendered duration must be 0..' +
          __jsrAudioMaxDuration + ' seconds'));
        return;
      }
    }
    var frames = Math.ceil(totalSeconds * sampleRate);
    var totalSamples = frames * channels;
    if (totalSamples > __jsrAudioMaxSamples) {
      reject(new Error('audio.synth: rendered PCM exceeds the 64 MiB limit'));
      return;
    }

    var pcm = new Float32Array(totalSamples);
    var pi2 = Math.PI * 2;
    for (var n = 0; n < events.length; n++) {
      var ev = events[n];
      var start = Math.floor(ev.start * sampleRate);
      if (start >= frames) continue;
      var end = Math.min(
        frames,
        Math.ceil((ev.start + ev.duration + ev.release) * sampleRate));
      if (end <= start) continue;

      var attack = ev.attack * sampleRate;
      var decay = ev.decay * sampleRate;
      var hold = ev.duration * sampleRate;
      var release = ev.release * sampleRate;
      var attackDecay = attack + decay;
      var sustain = ev.sustain;
      var detuneMul = Math.pow(2, ev.detune / 1200);
      var frequency = ev.frequency * detuneMul;
      var frequencyEnd = ev.frequencyEnd * detuneMul;
      var phase = 0;
      var filter = ev.filter;
      var filterState = filter
        ? { x1: 0, x2: 0, y1: 0, y2: 0 }
        : null;
      var filterCoeff = filter ? {} : null;
      var filterFrequency = filter ? filter.frequency : 0;
      var filterEnd = filter && filter.frequencyEnd !== null
        ? filter.frequencyEnd
        : 0;
      if (filter) {
        __jsrAudioBiquad(
          filterCoeff, filter.type, filterFrequency, filter.q, sampleRate);
      }
      var vibrato = ev.vibrato;
      var vibratoDepth = vibrato ? vibrato.depth : 0;
      var vibratoPhase = 0;
      var vibratoStep = vibrato ? vibrato.rate / sampleRate : 0;
      var tremolo = ev.tremolo;
      var tremoloDepth = tremolo ? tremolo.depth : 0;
      var tremoloPhase = 0;
      var tremoloStep = tremolo ? tremolo.rate / sampleRate : 0;
      var fm = ev.fm;
      var fmRatio = fm ? fm.ratio : 1;
      var fmIndex = fm ? fm.index : 0;
      var fmPhase = 0;
      var pinkB0 = 0;
      var pinkB1 = 0;
      var pinkB2 = 0;
      var pinkB3 = 0;
      var pinkB4 = 0;
      var pinkB5 = 0;
      var pinkB6 = 0;
      var brown = 0;
      var panAngle = (Math.max(-1, Math.min(1, ev.pan)) + 1) * Math.PI / 4;
      var leftGain = channels === 1 ? 1 : Math.cos(panAngle);
      var rightGain = channels === 1 ? 0 : Math.sin(panAngle);

      for (var i = start; i < end; i++) {
        var x = i - start;
        var env;
        if (x < attack) env = attack > 0 ? x / attack : 1;
        else if (x < attackDecay) env = 1 - (1 - sustain) * ((x - attack) / decay);
        else env = sustain;
        if (x > hold) {
          env = release > 0 ? sustain * (1 - (x - hold) / release) : 0;
        }
        if (env <= 0) continue;
        var sweepT = hold > 0 ? Math.min(1, x / hold) : 1;
        var frequencyNow = frequencyEnd > 0 && ev.type !== 'noise'
          ? frequency * Math.pow(frequencyEnd / frequency, sweepT)
          : frequency;
        if (vibratoDepth > 0 && ev.type !== 'noise') {
          frequencyNow *= Math.pow(2,
            vibratoDepth * Math.sin(vibratoPhase * pi2) / 1200);
          vibratoPhase += vibratoStep;
          if (vibratoPhase >= 1) {
            vibratoPhase -= Math.floor(vibratoPhase);
          }
        }
        var oscPhase = phase;
        if (fmIndex > 0 && ev.type !== 'noise') {
          oscPhase += fmIndex * Math.sin(fmPhase * pi2);
          fmPhase += frequencyNow * fmRatio / sampleRate;
          if (fmPhase >= 1) fmPhase -= Math.floor(fmPhase);
        }
        var v;
        if (ev.type === 'noise') {
          var white = Math.random() * 2 - 1;
          if (ev.noiseColor === 'pink') {
            pinkB0 = 0.99886 * pinkB0 + white * 0.0990460;
            pinkB1 = 0.2935 * pinkB1 - white * 0.2965164;
            pinkB2 = -1.0527 * pinkB2 - white * 0.0522123;
            pinkB3 = 0.0734 * pinkB3 - white * 0.016875;
            pinkB4 = 0.2974 * pinkB4 + white * 0.0919425;
            pinkB5 = 0.2927 * pinkB5 - white * 0.0034354;
            pinkB6 = white * 0.5362;
            v = (pinkB0 + pinkB1 + pinkB2 + pinkB3 + pinkB4 +
                pinkB5 + pinkB6 + pinkB6) * 0.11;
          } else if (ev.noiseColor === 'brown') {
            brown = (brown + 0.02 * white) / 1.02;
            if (brown > 1) brown = 1;
            else if (brown < -1) brown = -1;
            v = brown * 0.8;
          } else {
            v = white;
          }
        } else if (ev.type === 'square') {
          v = oscPhase < 0.5 ? 1 : -1;
        } else if (ev.type === 'sawtooth') {
          v = oscPhase * 2 - 1;
        } else if (ev.type === 'triangle') {
          v = 1 - 4 * Math.abs(oscPhase - 0.5);
        } else {
          v = Math.sin(oscPhase * pi2);
        }
        if (filter) {
          var cutoff = filterEnd > 0
            ? filterFrequency * Math.pow(filterEnd / filterFrequency, sweepT)
            : filterFrequency;
          __jsrAudioBiquad(
            filterCoeff, filter.type, cutoff, filter.q, sampleRate);
          var input = v;
          var output = filterCoeff.b0 * input +
            filterCoeff.b1 * filterState.x1 +
            filterCoeff.b2 * filterState.x2 -
            filterCoeff.a1 * filterState.y1 -
            filterCoeff.a2 * filterState.y2;
          filterState.x2 = filterState.x1;
          filterState.x1 = input;
          filterState.y2 = filterState.y1;
          filterState.y1 = output;
          v = output;
        }
        if (ev.drive > 0) {
          // Bounded soft clip, normalized so unity drive leaves full scale.
          var amount = 1 + ev.drive;
          var driven = v * amount;
          var shaped = driven / (1 + Math.abs(driven));
          shaped *= (1 + amount) / amount;
          v = shaped * ev.driveMix + v * (1 - ev.driveMix);
        }
        var g = ev.gain * env;
        if (tremoloDepth > 0) {
          var trem = Math.sin(tremoloPhase * pi2);
          g *= 1 - tremoloDepth * (1 - trem) / 2;
          tremoloPhase += tremoloStep;
          if (tremoloPhase >= 1) {
            tremoloPhase -= Math.floor(tremoloPhase);
          }
        }
        var base = i * channels;
        if (channels === 1) {
          pcm[base] += v * g;
        } else {
          pcm[base] += v * g * leftGain;
          pcm[base + 1] += v * g * rightGain;
        }
        if (ev.type !== 'noise') {
          phase += frequencyNow / sampleRate;
          if (phase >= 1) phase -= Math.floor(phase);
        }
      }
    }
    __jsrAudioApplyTrackEffects(pcm, sampleRate, channels, self.effects);
    for (var s = 0; s < pcm.length; s++) {
      if (pcm[s] > 1) pcm[s] = 1;
      else if (pcm[s] < -1) pcm[s] = -1;
    }

    var id = __nid();
    __cbs[id] = function(r){
      if (r && r.__error) reject(new Error(r.__error));
      else resolve(r);
    };
    try {
      jsr.hostCallBinary('audio.synth', __jsrAudioEnvelope(
        id, self.name, sampleRate, channels, frames, pcm));
    } catch (err) {
      delete __cbs[id];
      reject(err);
    }
  });
};

// Binary 'JSRA' envelope: 4-byte magic, u32 version, u32 raw JSON header
// length, NUL-padded JSON header, then raw little-endian Float32 PCM. The
// header stays tiny even for minutes of audio; on QuickJS the whole typed
// array crosses by pointer/length with no base64 expansion.
function __jsrAudioEnvelope(id, name, sampleRate, channels, frames, pcm){
  var header = '{"id":"' + id + '","name":"' + name +
    '","sampleRate":' + sampleRate + ',"channels":' + channels +
    ',"frames":' + frames + '}';
  var rawLen = header.length;
  var pad = (4 - rawLen % 4) % 4;
  var body = new Uint8Array(pcm.buffer, pcm.byteOffset || 0, pcm.byteLength);
  var out = new Uint8Array(12 + rawLen + pad + body.length);
  var dv = new DataView(out.buffer);
  dv.setUint32(0, 0x4152524a, true); // 'JSRA'
  dv.setUint32(4, 1, true);
  dv.setUint32(8, rawLen, true);
  for (var h = 0; h < rawLen; h++) out[12 + h] = header.charCodeAt(h);
  for (var b = 0; b < body.length; b++) out[12 + rawLen + pad + b] = body[b];
  return out;
}

// Canonical easing-name aliases: the same curves under the long names the
// Motion-Canvas port standardized on. Old short names stay forever.
jsr.ease.easeOutBack = jsr.ease.backOut;
jsr.ease.easeOutBounce = jsr.ease.bounce;
jsr.ease.easeOutElastic = jsr.ease.elastic;

// Fire-and-forget host-originated events (keyboard, scene3d tap picking).
// The Dart engine calls this global; it never crosses the bridge channels.
var __jsrHostEvent = function(target, payload) {
  try {
    if (target === 'key') {
      if (jsr._keyHandler) jsr._keyHandler(payload);
      if (jsr.three && typeof jsr.three._hostEvent === 'function') {
        jsr.three._hostEvent('key', payload);
      }
    } else if (target === 'viewport') {
      jsr._viewport = payload;
      if (jsr._viewportHandler) jsr._viewportHandler(payload);
      if (jsr.three && typeof jsr.three._hostEvent === 'function') {
        jsr.three._hostEvent('viewport', payload);
      }
    } else if (target === 'three.blur') {
      if (jsr.three && typeof jsr.three._hostEvent === 'function') {
        jsr.three._hostEvent('blur', payload);
      }
    } else if (target.indexOf('three.input:') === 0) {
      if (jsr.three && typeof jsr.three._hostEvent === 'function') {
        jsr.three._hostEvent(target.substring(6), payload);
      }
    } else if (target.indexOf('scene3d.tap:') === 0) {
      var h = jsr.scene3d._tapHandlers[target.substring('scene3d.tap:'.length)];
      if (h) h(payload);
    } else if (target.indexOf('gesture:') === 0) {
      // High-frequency gesture streams (drag/scroll look): invoke the event
      // handler WITHOUT the event_done round trip — the serialized callEvent
      // queue lags behind the finger at 60-120 events/sec and the widget
      // keeps "catching up" after release. Message order is still preserved
      // (single worker queue); errors are logged, not surfaced.
      var gh = jsr._handler || (typeof handleEvent === 'function' ? handleEvent : null);
      if (gh) {
        var gr = gh(target.substring(8), payload);
        if (gr && typeof gr.catch === 'function') gr.catch(function(){});
      }
    }
  } catch (e) {
    console.error('jsr host event error: ' + (e && e.message ? e.message : String(e)));
  }
};
''';
