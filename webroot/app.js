/* HiFi SRC Bypass - WebUI front-end  (universal)
 *
 * Talks to bin/hifi through the KernelSU / APatch root bridge.
 * Every command is a plain shell line, so it also works from a terminal.
 *
 * ---------------------------------------------------------------------------
 * Universal version.  Everything that used to be pinned to a single model is
 * now discovered on the device:
 *
 *   - module id is hifi_src_bypass (the controller resolves its own dir)
 *   - the audio policy file(s) to patch are found at runtime, so the policy
 *     box shows one or more real paths instead of one hard-coded OnePlus path
 *   - the patcher auto-detects the QTI vs AOSP dialect, so the same module
 *     works on OnePlus / Redmi / Xiaomi / Samsung / Pixel ...
 *
 * The root bridge contract is unchanged and is the one KernelSU documents:
 *
 *       ksu.exec(command, optionsAsJsonString, callbackNameAsString)
 *
 * i.e. the callback is the *NAME* of a function registered on `window`, and
 * the options argument is a JSON *string* -- that is literally what the
 * official `kernelsu` npm library does:
 *
 *       ksu.exec(command, JSON.stringify(options), callbackFuncName)
 *
 * We probe every plausible signature, remember the one that actually calls
 * back, and show the negotiation result in the on-page self test.
 * ---------------------------------------------------------------------------
 */
(function () {
  'use strict';

  var MOD_ID = 'hifi_src_bypass';
  var CANDIDATES = [
    '/data/adb/modules/' + MOD_ID,
    '/data/adb/modules_update/' + MOD_ID
  ];

  /* ---------------------------------------------------------------- i18n
     One language on screen at a time, switched by a button. The Chinese text
     stays in the HTML as the fallback, so a missing key or a failed load
     degrades to Chinese instead of to blank space. Strings arrive from the
     module's own catalog file, the same one the shell side uses, which is why
     there is no second copy of the text in the page.

     Lookup is a plain object built once; switching languages only re-applies
     the DOM pass, it does not reload the page or re-run the bridge
     negotiation. */
  var I18N = { lang: 'zh', table: {}, fallback: {} };

  /* Built-in Chinese fallback for critical offline / no-root-bridge messages,
     so even before catalogs load (or when no root bridge exists to read them)
     the page never leaks raw `web.lXXXX` keys to the user. */
  var OFFLINE_ZH = {
    'web.l5514': '未连接',
    'web.l5515': '读取失败：',
    'web.u007': '当前环境没有 KernelSU / APatch 的 Root 桥接。请用终端执行：',
    'web.u016': '连接与生效总览',
    'web.u017': 'Root 桥接与模块路径详情',
    'web.u018': '最近一次命令原始返回（排障用）',
    'web.u019': '✅ Root 权限已连接，模块运行正常',
    'web.u020': '⚠️ 已连接 Root，但模块当前未生效（请点击「应用并生效」）',
    'web.u021': '❌ 未连接到 Root 桥接，请通过 KernelSU / APatch 打开 WebUI',
    'web.u022': '当前参数：混音 %1 · 直通上限 %2 · 位深 %3bit',
    'web.u023': '点击展开查看桥接名称、调用方式与模块目录',
    'web.u024': '点击展开查看最近执行的命令与返回值'
  };

  /** Look up a key with substitution. Mirrors t() in lib/i18n.sh. */
  function T(key, a1, a2, a3, a4, a5) {
    var txt = I18N.table[key];
    if (txt == null || txt === '') txt = I18N.fallback[key];
    if (txt == null || txt === '') txt = OFFLINE_ZH[key];
    if (txt == null || txt === '') return key;
    if (a1 === undefined) return txt;
    var args = [a1, a2, a3, a4, a5];
    return txt.replace(/%([1-5])/g, function (m, d) {
      var v = args[Number(d) - 1];
      return v === undefined ? m : String(v);
    });
  }

  /** Parse a `<key>\t<text>` catalog into an object. */
  function parseCatalog(raw) {
    var out = {};
    var lines = String(raw || '').split('\n');
    for (var i = 0; i < lines.length; i++) {
      var ln = lines[i];
      if (!ln || ln.charAt(0) === '#') continue;
      var tab = ln.indexOf('\t');
      if (tab < 0) continue;
      var v = ln.slice(tab + 1);
      /* \n is stored escaped so a catalog stays one line per key */
      out[ln.slice(0, tab)] = v.replace(/\\\\n/g, '\n');
    }
    return out;
  }

  /** Replace every data-i18n node with the current language. */
  function applyStaticI18n() {
    var nodes = document.querySelectorAll('[data-i18n]');
    for (var i = 0; i < nodes.length; i++) {
      var el = nodes[i];
      var txt = T(el.getAttribute('data-i18n'));
      if (txt && el.textContent !== txt) el.textContent = txt;
    }
    var attrs = ['title', 'placeholder', 'aria-label', 'alt'];
    for (var a = 0; a < attrs.length; a++) {
      var name = attrs[a];
      var marked = document.querySelectorAll('[data-i18n-' + name + ']');
      for (var j = 0; j < marked.length; j++) {
        var v = T(marked[j].getAttribute('data-i18n-' + name));
        if (v) marked[j].setAttribute(name, v);
      }
    }
    var ttl = document.querySelector('title[data-i18n-title]');
    if (ttl) document.title = T(ttl.getAttribute('data-i18n-title'));
  }

  /* how long to wait for a callback before declaring a call form dead */
  var PROBE_GRACE = 1500;    /* negotiation - a working form answers at once  */
  var CMD_GRACE = 120000;    /* real command - apply/restore restart audio    */
  /* Two-phase apply.  The bridge promise does not resolve until the shell
     command exits, so a synchronous `apply` froze the page for the whole
     mount+restart chain (measured 5s of fixed sleeps alone).  The submit now
     returns immediately and a poller watches the on-device verdict file. */
  var BG_POLL_MS = 400;        /* verdict poll interval                       */
  var BG_MAX_MS  = 180000;     /* hard ceiling: stop polling, never spin on    */

  /* the ceilings bin/hifi accepts.  192 kHz is deliberately first-class:
     it is the universal 96 kHz compatibility step. */
  var RATES = [
    [96000, '96 kHz'],
    [176400, '176.4 kHz'],
    [192000, '192 kHz'],
    [352800, '352.8 kHz'],
    [384000, '384 kHz']
  ];

  /* global mixer work rate.  AudioPolicyManager picks the MAXIMUM of a mixed
     output's rate list, so the module rewrites the mixer mixPort to hold this
     rate ALONE -- that is why these are the only choices offered.
     Labels store i18n keys (resolved at render time, never at script load time,
     so language switching repaints every pill cleanly). */
  var MIXERS = [
    [44100, '44.1 kHz', 'web.l5319'],
    [48000, '48 kHz', 'web.l5320'],
    [192000, '192 kHz', 'web.l5321'],
    [384000, '384 kHz', 'web.l5322']
  ];

  /* The vendor HiFi port ("hifi_playback") is the one USB audio ACTUALLY plays
     through on Qualcomm / OnePlus style ROMs -- deep_buffer just sits in standby.
     It ships [dynamic], so the policy pins it to the DAC maximum and resamples
     everything up.  Pinning it to the rate YOUR library uses makes that content
     played back with no resampling; everything else is resampled UP (lossless band-limited
     interpolation), never DOWN (which would discard the ultrasonic band). */
  var HIFIS = [
    ['auto', 'auto', 'web.l5323'],
    [44100, '44.1 kHz', 'web.l5324'],
    [48000, '48 kHz', 'web.l5325'],
    [96000, '96 kHz', 'web.l5326'],
    [176400, '176.4 kHz', null, '176.4k'],
    [192000, '192 kHz', 'web.l5327'],
    [352800, '352.8 kHz', null, '352.8k'],
    [384000, '384 kHz', 'web.l5328']
  ];

  var PRESETS = {
    /* 自动识别：不预设任何参数，交给设备端读小尾巴上报的能力后自己决定 */
    'auto': { auto: true, labelKey: 'web.l5329' },
    '384k': { mixer: 48000, max: 384000, bits: 32, labelKey: 'web.l5330' },
    '192k': { mixer: 48000, max: 192000, bits: 24, labelKey: 'web.l5331' },
    '96k':  { mixer: 48000, max: 96000,  bits: 24, labelKey: 'web.l5332' },
    '44k':  { mixer: 44100, max: 384000, bits: 32, labelKey: 'web.l5333' },
    '192mix': { mixer: 192000, max: 384000, bits: 32, labelKey: 'web.l5334' },
    '384mix': { mixer: 384000, max: 384000, bits: 32, labelKey: 'web.l5335' }
  };

  /* bit-depth ceiling.  16-bit is always kept as the baseline, so these are
     ceilings, not exclusive choices: 24 => 16+24, 32 => 16+24+32. */
  var BITS = [
    [16, '16-bit', 'web.l5336'],
    [24, '24-bit', null, '16 + 24bit'],
    [32, '32-bit', 'web.l5337']
  ];

  /* 扬声器/听筒端口采样率档位。auto = 原厂不动；数字 = 钉死为该值。
     独立于全局混音率：混音器归 MIXERS 管，扬声器归这里管。 */
  var SPK_RATES = [
    ['auto', 'auto', 'web.l5338'],
    [44100, '44.1 kHz', 'web.l5339'],
    [48000, '48 kHz', 'web.l5340'],
    [96000, '96 kHz', 'web.l5341'],
    [192000, '192 kHz', 'web.l5342'],
    [384000, '384 kHz', 'web.l5343']
  ];
  var SPK_DSP = [
    [16, null, 'web.l5345', 'web.l5344'],
    [24, '24-bit', 'web.l5346'],
    [32, '32-bit', 'web.l5347']
  ];
  var SPK_BITS = [
    [16, '16-bit', 'web.l5348'],
    [24, '24-bit', null, '16 + 24bit'],
    [32, '32-bit', null, '16 + 24 + 32bit']
  ];

  /* Smart PA loudspeaker gain tiers (tinymix control 23 on TFA9874-class
     devices).  0 = G_DEFAULT (factory, recommended); 1..6 = explicit +dB
     tiers that RAISE SPEAKER DRIVE POWER -- every click runs a two-step
     confirm on the device side as well (bin/hifi prints the warning). */
  var PA_GAINS = [
    [0, null, 'web.l5349'],
    [1, '+1dB'], [2, '+2dB'], [3, '+3dB'],
    [4, '+4dB'], [5, '+5dB'], [6, '+6dB']
  ];

  var state = {
    mod: null, mixer: 48000, max: 384000, bits: 32, hifi: 'auto',
    spk: 'auto', spkBits: 16, spkDsp: 16,
    paGain: null, paBoost: null,       /* smart PA knobs from `hifi json` */
    paConfirm: null,                   /* first click of the two-step confirm */
    paLastNonZero: 1,                  /* remembered non-zero tier for A/B audition */
    restart: true, applied: false, enabled: 1,
    bridge: null,          /* which window object answered                   */
    form: null,            /* which call signature that object speaks        */
    last: null,            /* last raw result, for the self test             */
    tier: 'full',          /* 'low' when the GPU/CPU probe says so (see probeTier) */
    tierWhy: '',           /* the evidence behind that verdict, shown in diag  */
    bg: { slots: [], active: 0, opacity: 1 }
  };

  /* Decide the render tier BEFORE anything paints, so the cheap path never
     costs a reflow.  This is the very first thing that touches <html>. */
  probeTier();

  /* ------------------------------------------------- background image system
   * Six slots: three builtin presets (webroot/bg/bgN.jpg, shipped assets) and
   * three user slots whose dataURL bodies live in localStorage keys
   * hifi.bg.uc1..3 (one key per slot, each under the per-key quota).  Slot
   * metadata (names, active slot, opacity) lives in hifi.bg.meta.  active:-1
   * means the background is off.  opacity is the FOREGROUND PANEL opacity in
   * percent (0..100, default 50): it drives --fg-alpha, so with a background
   * active the cards/pills go translucent while text stays opaque.  Quality
   * policy: NO downsampling and no lossy transcoding by default -- the crop
   * is exported exactly as drawn (PNG lossless, or the original JPEG format
   * at quality 0.92); only when the export exceeds the storage budget do we
   * (1) retry as PNG, then (2) downscale once, and the user is told about
   * any scaling. */
  var BG_BUILTIN = [
    { key: 'bg1', nameKey: 'web.l5350' },
    { key: 'bg2', nameKey: 'web.l5351' },
    { key: 'bg3', nameKey: 'web.l5352' }
  ];
  var BG_CUSTOM = ['uc1', 'uc2', 'uc3'];
  var BG_META_KEY = 'hifi.bg.meta';
  var BG_BUDGET = 2.5 * 1024 * 1024;   /* max dataURL chars per custom slot */
  var BG_JPEG_QUALITY = 0.92;

  function bgStore() {
    try { return window.localStorage; } catch (e) { return null; }
  }

  function bgLoadMeta() {
    var st = bgStore();
    if (!st) return null;
    try {
      var v = JSON.parse(st.getItem(BG_META_KEY) || 'null');
      return (v && typeof v === 'object') ? v : null;
    } catch (e) { return null; }
  }

  function bgSaveMeta() {
    var st = bgStore();
    if (!st) return;
    var names = {};
    state.bg.slots.forEach(function (s) { names[s.key] = s.name; });
    try {
      st.setItem(BG_META_KEY, JSON.stringify({
        active: state.bg.active, opacity: state.bg.opacity, names: names
      }));
    } catch (e) { /* quota hit on a tiny key: nothing sensible to do */ }
  }

  function bgLoadCustom(key) {
    var st = bgStore();
    if (!st) return null;
    try { return st.getItem('hifi.bg.' + key) || null; } catch (e) { return null; }
  }

  function bgSlotUrl(slot) {
    if (state.bg.active < 0) return null;
    var s = state.bg.slots[state.bg.active];
    if (!s) return null;
    return s.custom ? bgLoadCustom(s.key) : ('bg/' + s.key + '.jpg');
  }

  /* apply the current slot to the body css variables (fixed ::before layer).
     When the background is on, --fg-alpha carries the panel opacity percent
     from the slider (cards mix var(--panel) at that % over the image); off
     means full opacity, but the slider value itself is kept in meta. */
  function bgApply() {
    var b = document.body;
    if (!b) return;
    var root = document.documentElement;
    var url = bgSlotUrl();
    if (!url) {
      b.style.setProperty('--bg-img', 'none');
      b.style.setProperty('--fg-alpha', '100');
      b.classList.remove('has-bg');
      root.classList.remove('has-bg');
    } else {
      b.style.setProperty('--bg-img', 'url("' + url + '")');
      b.classList.add('has-bg');
      /* html keeps the class too: its var(--bg) background would otherwise
         paint over the fixed layer, and :has() is not safe on older WebViews */
      root.classList.add('has-bg');
      b.style.setProperty('--fg-alpha', String(state.bg.opacity));
    }
  }

  function bgInit() {
    state.bg.slots = [];
    BG_BUILTIN.forEach(function (b) {
      state.bg.slots.push({ name: '', nameKey: b.nameKey, custom: false, key: b.key });
    });
    BG_CUSTOM.forEach(function (k) {
      state.bg.slots.push({ name: '', custom: true, key: k });
    });
    var meta = bgLoadMeta();
    if (meta) {
      state.bg.active = Number(meta.active) | 0;
      if (state.bg.active < -1 || state.bg.active >= state.bg.slots.length) state.bg.active = 0;
      /* opacity is the PANEL percent 0..100 (default 50).  Older drafts of
         this feature stored a background opacity 0..1 -- map 0/1 to 100 so
         those users do not end up with an invisible panel. */
      var op = Number(meta.opacity);
      if (isNaN(op)) op = 50;
      if (op === 0 || op === 1) op = 100;
      state.bg.opacity = Math.min(100, Math.max(0, Math.round(op)));
      var names = meta.names || {};
      state.bg.slots.forEach(function (s) {
        if (typeof names[s.key] === 'string' && names[s.key]) s.name = names[s.key];
      });
    } else {
      state.bg.active = 0;
      state.bg.opacity = 50;
    }
    bgApply();
    bgRender();
  }

  function bgSlotLabel(s, i) {
    if (s.custom) {
      var has = !!bgLoadCustom(s.key);
      return has ? (s.name || (T("web.l5353") + (i - 2))) : (T("web.l5354") + (i - 2));
    }
    return s.name || (s.nameKey ? T(s.nameKey) : s.key);
  }

  function bgRender() {
    var host = $('pillBg');
    if (!host) return;
    host.innerHTML = '';
    var st = bgStore();
    state.bg.slots.forEach(function (s, i) {
      var el = document.createElement('button');
      var has = s.custom ? !!bgLoadCustom(s.key) : true;
      var label = bgSlotLabel(s, i);
      el.className = 'pill' + (state.bg.active === i ? ' sel' : '');
      el.textContent = label;
      var em = document.createElement('em');
      em.textContent = s.custom
        ? (has ? (T("web.l5355") + Math.round(bgLoadCustom(s.key).length / 1024) + 'KB') : T("web.l5356"))
        : T("web.l5357");
      el.appendChild(em);
      el.dataset.slot = String(i);
      host.appendChild(el);
    });
    var ed = document.createElement('button');
    ed.className = 'pill';
    ed.textContent = T("web.l5358");
    var edm = document.createElement('em');
    edm.textContent = T("web.l5359");
    ed.appendChild(edm);
    ed.dataset.slot = 'edit';
    host.appendChild(ed);
    var cur = state.bg.active >= 0 ? state.bg.slots[state.bg.active] : null;
    var curLabel = cur ? bgSlotLabel(cur, state.bg.active) : '';
    var line = $('bgState');
    if (line) {
      if (!cur) {
        line.textContent = T("web.l5360");
      } else if (!cur.custom) {
        line.textContent = T("web.l5361") + curLabel + T("web.l5362");
      } else {
        var has = bgLoadCustom(cur.key);
        line.textContent = has
          ? T("web.l5363") + (cur.name || cur.key) + T("web.l5364") + Math.round(has.length / 1024) + 'KB）'
          : T("web.l5365") + cur.key + T("web.l5366");
      }
    }
    /* keep the editor name input in sync with the selected slot */
    var inp = $('bgName');
    if (inp && cur) inp.value = curLabel;
    var ov = $('bgOpacityVal');
    if (ov) ov.textContent = state.bg.opacity + '%';
    var os = $('bgOpacity');
    if (os) os.value = String(state.bg.opacity);
    if (st === null && line) {
      line.textContent += T("web.l5367");
    }
  }

  /* like bgRender, but deferred: the pill host is re-rendered from inside a
     click on one of its own pills.  The document-level pill delegate runs
     LATER in the same bubble and reads el.parentNode -- replacing the host
     children synchronously detaches that pill and makes the delegate throw. */
  function bgRenderSoon() { setTimeout(bgRender, 0); }

  function bgSelect(i) {
    state.bg.active = i;
    bgApply();
    bgSaveMeta();
    bgRenderSoon();
  }

  /* ------------------------------------------------ crop editor (canvas 2D) */
  var BG_RATIOS = [
    ['9:19.5', 'web.l5368', 9 / 19.5],
    ['9:16', 'web.l5369', 9 / 16],
    ['3:4', null, 3 / 4, '3:4'],
    ['1:1', null, 1, '1:1'],
    ['fit', 'web.l5370', 0]                  /* 0 = measured from viewport */
  ];
  var BG_MAX_ZOOM = 5;
  var bgEdit = {
    img: null, jpeg: false, ratio: '9:19.5',
    fw: 0, fh: 0, fx: 0, fy: 0,
    k: 1,
    dx: 0, dy: 0,
    lastX: 0, lastY: 0, pinch: 0, dpr: 1
  };

  function bgRatioValue() {
    for (var i = 0; i < BG_RATIOS.length; i++) {
      if (BG_RATIOS[i][0] === bgEdit.ratio) {
        return BG_RATIOS[i][2] || (window.innerWidth / Math.max(1, window.innerHeight));
      }
    }
    return 9 / 19.5;
  }

  function bgCanvasSize() {
    var c = $('bgCanvas');
    var cw = (c.parentNode.clientWidth || c.clientWidth || 320) - 2;
    var m = Math.max(6, Math.round(cw * 0.03));
    var fw = Math.max(120, cw - m * 2);
    var fh = Math.max(120, Math.round(fw / bgRatioValue()));
    var dpr = Math.min(3, Math.max(1, window.devicePixelRatio || 1));
    c.style.height = (fh + m * 2) + 'px';
    c.width = Math.round((fw + m * 2) * dpr);
    c.height = Math.round((fh + m * 2) * dpr);
    bgEdit.fw = fw; bgEdit.fh = fh; bgEdit.fx = m; bgEdit.fy = m;
    bgEdit.dpr = dpr;
    return { w: fw + m * 2, h: fh + m * 2 };
  }

  function bgMinScale() {
    var img = bgEdit.img;
    if (!img) return 0.01;
    return Math.max(bgEdit.fw / img.width, bgEdit.fh / img.height);
  }

  function bgClamp() {
    var kmin = bgMinScale();
    bgEdit.k = Math.min(kmin * BG_MAX_ZOOM, Math.max(kmin, bgEdit.k));
    function axis(d, f, span, size) {
      var lo = Math.min(f, f + span - size), hi = Math.max(f, f + span - size);
      return Math.min(hi, Math.max(lo, d));
    }
    bgEdit.dx = axis(bgEdit.dx, bgEdit.fx, bgEdit.fw, bgEdit.img.width * bgEdit.k);
    bgEdit.dy = axis(bgEdit.dy, bgEdit.fy, bgEdit.fh, bgEdit.img.height * bgEdit.k);
  }

  function bgCanvasOpen(file) {
    var reader = new FileReader();
    reader.onload = function () {
      var img = new Image();
      img.onload = function () {
        bgCanvasSize();
        bgEdit.img = img;
        bgEdit.jpeg = /image\/jpe?g/i.test(String(file.type || ''));
        bgEdit.k = bgMinScale();
        bgEdit.dx = bgEdit.fx + (bgEdit.fw - img.width * bgEdit.k) / 2;
        bgEdit.dy = bgEdit.fy + (bgEdit.fh - img.height * bgEdit.k) / 2;
        bgCanvasDraw();
        $('bgEditor').hidden = false;
        bgMsg(T("web.l5371") + img.width + '×' + img.height + T("web.l5372"));
      };
      img.onerror = function () { bgMsg(T("web.l5373")); };
      img.src = reader.result;
    };
    reader.readAsDataURL(file);
  }

  function bgCanvasDraw() {
    var c = $('bgCanvas');
    var ctx = c.getContext('2d');
    var d = bgEdit.dpr || 1;
    ctx.setTransform(d, 0, 0, d, 0, 0);
    ctx.clearRect(0, 0, c.width / d, c.height / d);
    if (!bgEdit.img) return;
    bgClamp();
    var lw = c.width / d, lh = c.height / d;
    ctx.fillStyle = 'rgba(0,0,0,.45)';
    ctx.fillRect(0, 0, lw, lh);
    ctx.drawImage(bgEdit.img, bgEdit.dx, bgEdit.dy,
                  bgEdit.img.width * bgEdit.k, bgEdit.img.height * bgEdit.k);
    ctx.fillStyle = 'rgba(0,0,0,.5)';
    ctx.fillRect(0, 0, lw, bgEdit.fy);
    ctx.fillRect(0, bgEdit.fy + bgEdit.fh, lw, lh - bgEdit.fy - bgEdit.fh);
    ctx.fillRect(0, bgEdit.fy, bgEdit.fx, bgEdit.fh);
    ctx.fillRect(bgEdit.fx + bgEdit.fw, bgEdit.fy, lw - bgEdit.fx - bgEdit.fw, bgEdit.fh);
    ctx.strokeStyle = 'rgba(255,255,255,.9)';
    ctx.lineWidth = 2;
    ctx.strokeRect(bgEdit.fx + 1, bgEdit.fy + 1, bgEdit.fw - 2, bgEdit.fh - 2);
  }

  function bgScaleAt(factor, px, py) {
    if (!bgEdit.img) return;
    var k0 = bgEdit.k;
    var kmin = bgMinScale();
    var k1 = Math.min(kmin * BG_MAX_ZOOM, Math.max(kmin, k0 * factor));
    if (k1 === k0) return;
    px = (px === undefined) ? bgEdit.fx + bgEdit.fw / 2 : px;
    py = (py === undefined) ? bgEdit.fy + bgEdit.fh / 2 : py;
    bgEdit.dx = px - (px - bgEdit.dx) * (k1 / k0);
    bgEdit.dy = py - (py - bgEdit.dy) * (k1 / k0);
    bgEdit.k = k1;
    bgClamp();
    bgCanvasDraw();
  }

  function bgSetRatio(key) {
    bgEdit.ratio = key;
    setTimeout(bgRenderRatio, 0);
    if (bgEdit.img) {
      bgCanvasSize();
      bgEdit.k = bgMinScale();
      bgEdit.dx = bgEdit.fx + (bgEdit.fw - bgEdit.img.width * bgEdit.k) / 2;
      bgEdit.dy = bgEdit.fy + (bgEdit.fh - bgEdit.img.height * bgEdit.k) / 2;
      bgCanvasDraw();
    }
  }

  function bgRenderRatio() {
    var host = $('bgRatio');
    if (!host) return;
    host.innerHTML = '';
    BG_RATIOS.forEach(function (r) {
      var el = document.createElement('button');
      el.className = 'pill' + (bgEdit.ratio === r[0] ? ' sel' : '');
      el.textContent = r[1] ? T(r[1]) : (r[3] || r[0]);
      el.dataset.ratio = r[0];
      host.appendChild(el);
    });
  }

  function bgExport() {
    var img = bgEdit.img;
    var d = bgEdit.dpr || 1;
    var off = document.createElement('canvas');
    off.width = Math.round(bgEdit.fw * d);
    off.height = Math.round(bgEdit.fh * d);
    var octx = off.getContext('2d');
    octx.scale(d, d);
    octx.drawImage(img, bgEdit.dx - bgEdit.fx, bgEdit.dy - bgEdit.fy,
                   img.width * bgEdit.k, img.height * bgEdit.k);
    return bgEdit.jpeg ? off.toDataURL('image/jpeg', BG_JPEG_QUALITY)
                       : off.toDataURL('image/png');
  }

  function bgExportScaled(w, h) {
    var img = bgEdit.img;
    var d = bgEdit.dpr || 1;
    var off = document.createElement('canvas');
    off.width = w; off.height = h;
    off.getContext('2d').drawImage(img, (bgEdit.dx - bgEdit.fx) * (w / (bgEdit.fw * d)),
                                   (bgEdit.dy - bgEdit.fy) * (h / (bgEdit.fh * d)),
                                   img.width * bgEdit.k * (w / (bgEdit.fw * d)),
                                   img.height * bgEdit.k * (h / (bgEdit.fh * d)));
    return bgEdit.jpeg ? off.toDataURL('image/jpeg', BG_JPEG_QUALITY)
                       : off.toDataURL('image/png');
  }

  function bgSave() {
    if (!bgEdit.img) { bgMsg(T("web.l5374")); return; }
    var slotIdx = bgPickTarget();
    if (slotIdx < 0) { bgMsg(T("web.l5375")); return; }
    var slot = state.bg.slots[slotIdx];
    var data = bgExport();
    var over = data.length - BG_BUDGET;
    if (over > 0) {
      if (bgEdit.jpeg) {
        var d = bgEdit.dpr || 1;
        data = bgExportScaled(Math.round(bgEdit.fw * d), Math.round(bgEdit.fh * d));
      }
      if (data.length > BG_BUDGET) {
        var d2 = bgEdit.dpr || 1;
        var k = Math.sqrt(BG_BUDGET / data.length) * 0.98;
        var w = Math.max(1, Math.round(bgEdit.fw * d2 * k));
        var h = Math.max(1, Math.round(bgEdit.fh * d2 * k));
        data = bgExportScaled(w, h);
        if (data.length > BG_BUDGET) {
          bgMsg(T("web.l5376") + bgKb(data.length) + T("web.l5377") +
                bgKb(data.length - BG_BUDGET) + T("web.l5378") + w + '×' + h +
                T("web.l5379"));
          return;
        }
        bgMsg(T("web.l5380") + w + '×' + h + T("web.l5381") +
              Math.round((1 - k) * 100) + T("web.l5382"));
      }
    }
    var st = bgStore();
    if (!st) { bgMsg(T("web.l5383")); return; }
    var total = 0;
    BG_CUSTOM.forEach(function (k2) { total += (bgLoadCustom(k2) || '').length; });
    if ((bgLoadCustom(slot.key) || '').length > 0) {
      if (!window.confirm(T("web.l5384") + (slot.name || slot.key) + T("web.l5385") +
          bgKb(total) + T("web.l5386"))) return;
    }
    try {
      st.setItem('hifi.bg.' + slot.key, data);
    } catch (e) {
      bgMsg(T("web.l5387") + bgKb(data.length) +
            T("web.l5388"));
      return;
    }
    if (!slot.name) slot.name = T("web.l5389") + (slotIdx - 2);
    bgSaveMeta();
    bgRender();
    bgMsg(T("web.l5390") + slot.name + '」（' + bgKb(data.length) + 'KB）。');
  }

  function bgPickTarget() {
    var cur = state.bg.active >= 0 ? state.bg.slots[state.bg.active] : null;
    if (cur && cur.custom) return state.bg.active;
    for (var i = 3; i < 6; i++) {
      if (!bgLoadCustom(state.bg.slots[i].key)) return i;
    }
    return state.bg.active >= 3 ? state.bg.active : 3;
  }

  function bgClear() {
    var cur = state.bg.active >= 0 ? state.bg.slots[state.bg.active] : null;
    if (!cur || !cur.custom) { bgMsg(T("web.l5391")); return; }
    var st = bgStore();
    if (st) {
      try { st.removeItem('hifi.bg.' + cur.key); } catch (e) { /* ignore */ }
    }
    cur.name = '';
    bgSaveMeta();
    bgRender();
    bgMsg(T("web.l5392") + cur.key + '。');
  }

  function bgRename() {
    if (state.bg.active < 0) { bgMsg(T("web.l5393")); return; }
    var slot = state.bg.slots[state.bg.active];
    var inp = $('bgName');
    var name = String(inp.value || '').trim();
    if (!name) { bgMsg(T("web.l5394")); return; }
    slot.name = name;
    bgSaveMeta();
    bgRender();
    bgMsg(T("web.l5395") + name + '」。');
  }

  function bgKb(n) { return Math.round(n / 1024); }

  function bgMsg(t) {
    var ed = $('bgEditor');
    if (ed && !ed.hidden) {
      var line = $('bgState');
      if (line) line.textContent = t;
    } else {
      toast(t);
    }
  }

  function bgBind() {
    var host = $('pillBg');
    if (!host) return;
    host.addEventListener('click', function (ev) {
      var el = ev.target.closest ? ev.target.closest('.pill') : null;
      if (!el) return;
      if (el.dataset.slot === 'edit') {
        var ed = $('bgEditor');
        ed.hidden = !ed.hidden;
        if (!ed.hidden) {
          bgRenderRatio();
          var c = $('bgCanvas');
          if (!bgEdit.img) { bgCanvasSize(); bgCanvasDraw(); }
          else { bgCanvasSize(); bgCanvasDraw(); }
        }
        bgRenderSoon();
        return;
      }
      bgSelect(Number(el.dataset.slot));
    });
    $('btnBgOff').addEventListener('click', function () {
      state.bg.active = -1;
      bgApply();
      bgSaveMeta();
      bgRenderSoon();
    });
    $('btnBgPick').addEventListener('click', function () { $('bgFile').click(); });
    $('bgFile').addEventListener('change', function () {
      var f = this.files && this.files[0];
      this.value = '';
      if (f) bgCanvasOpen(f);
    });
    $('btnBgSave').addEventListener('click', bgSave);
    $('btnBgClear').addEventListener('click', bgClear);
    $('btnBgRename').addEventListener('click', bgRename);
    $('bgName').addEventListener('keydown', function (e) {
      if (e.key === 'Enter') { e.preventDefault(); bgRename(); }
    });
    $('bgOpacity').addEventListener('input', function () {
      state.bg.opacity = Math.min(100, Math.max(0, Math.round(Number(this.value) || 0)));
      var ov = $('bgOpacityVal');
      if (ov) ov.textContent = state.bg.opacity + '%';
      if (state.bg.active >= 0) {
        document.body.style.setProperty('--fg-alpha', String(state.bg.opacity));
      }
    });
    $('bgOpacity').addEventListener('change', function () {
      state.bg.opacity = Math.min(100, Math.max(0, Math.round(Number(this.value) || 0)));
      bgSaveMeta();
      bgApply();
    });

    var c = $('bgCanvas');
    var rhost = $('bgRatio');
    if (rhost) {
      rhost.addEventListener('click', function (ev) {
        var el = ev.target.closest ? ev.target.closest('.pill') : null;
        if (!el || !el.dataset.ratio) return;
        bgSetRatio(el.dataset.ratio);
      });
    }
    function bgPt(e) {
      var r = c.getBoundingClientRect();
      return {
        x: (e.clientX - r.left) * (c.width / (r.width * (bgEdit.dpr || 1))) - 0,
        y: (e.clientY - r.top) * (c.height / (r.height * (bgEdit.dpr || 1))) - 0
      };
    }
    c.addEventListener('touchstart', function (e) {
      if (e.touches.length === 1) {
        var p = bgPt(e.touches[0]);
        bgEdit.lastX = p.x; bgEdit.lastY = p.y;
      } else if (e.touches.length === 2) {
        var p0 = bgPt(e.touches[0]), p1 = bgPt(e.touches[1]);
        bgEdit.pinch = Math.hypot(p0.x - p1.x, p0.y - p1.y);
        bgEdit.pinchX = (p0.x + p1.x) / 2; bgEdit.pinchY = (p0.y + p1.y) / 2;
      }
      e.preventDefault();
    }, { passive: false });
    c.addEventListener('touchmove', function (e) {
      if (e.touches.length === 1 && bgEdit.img) {
        var p = bgPt(e.touches[0]);
        bgEdit.dx += p.x - bgEdit.lastX;
        bgEdit.dy += p.y - bgEdit.lastY;
        bgEdit.lastX = p.x; bgEdit.lastY = p.y;
        bgCanvasDraw();
      } else if (e.touches.length === 2 && bgEdit.pinch > 0 && bgEdit.img) {
        var p0 = bgPt(e.touches[0]), p1 = bgPt(e.touches[1]);
        var d = Math.hypot(p0.x - p1.x, p0.y - p1.y);
        bgScaleAt(d / bgEdit.pinch, bgEdit.pinchX, bgEdit.pinchY);
        bgEdit.pinch = d;
        bgEdit.pinchX = (p0.x + p1.x) / 2; bgEdit.pinchY = (p0.y + p1.y) / 2;
      }
      e.preventDefault();
    }, { passive: false });
    c.addEventListener('touchend', function (e) {
      bgEdit.pinch = 0;
      if (e.touches.length === 1) {
        var p = bgPt(e.touches[0]);
        bgEdit.lastX = p.x; bgEdit.lastY = p.y;
      }
    });
    c.addEventListener('mousedown', function (e) {
      var p = bgPt(e);
      bgEdit.lastX = p.x; bgEdit.lastY = p.y;
      bgEdit.drag = true;
      e.preventDefault();
    });
    window.addEventListener('mousemove', function (e) {
      if (!bgEdit.drag || !bgEdit.img) return;
      var p = bgPt(e);
      bgEdit.dx += p.x - bgEdit.lastX;
      bgEdit.dy += p.y - bgEdit.lastY;
      bgEdit.lastX = p.x; bgEdit.lastY = p.y;
      bgCanvasDraw();
    });
    window.addEventListener('mouseup', function () { bgEdit.drag = false; });
    c.addEventListener('wheel', function (e) {
      if (!bgEdit.img) return;
      e.preventDefault();
      var p = bgPt(e);
      bgScaleAt(e.deltaY < 0 ? 1.1 : 1 / 1.1, p.x, p.y);
    }, { passive: false });
  }

  var $ = function (id) { return document.getElementById(id); };

  /* ------------------------------------------------------- device tier probe
     A phone WebView renders backdrop-filter by re-blurring the backdrop every
     frame.  With four blurred layers that is the single most expensive thing on
     this page, and on a low-end GPU it is the difference between 60fps and
     visible stutter.  The visual difference when the blur is replaced by a
     near-opaque panel is small, so the trade is worth making -- but only where
     the hardware actually needs it.

     The probe is deliberately conservative and runs ONCE, before the first
     paint, so the downgrade never causes a reflow mid-render:
       * hardwareConcurrency  <= 4  -- few cores imply a weak GPU on Android
       * deviceMemory         <= 4  -- Chromium-only, ignored where absent
       * prefers-reduced-motion     -- the user asked for less work already
     Anything the WebView does not expose counts as "unknown", not "low": the
     default must stay the good-looking one. */
  function probeTier() {
    try {
      var cores = navigator.hardwareConcurrency;
      var mem = navigator.deviceMemory;
      var low = false;
      var why = [];
      if (typeof cores === 'number' && cores > 0 && cores <= 4) {
        low = true; why.push('cores=' + cores);
      }
      if (typeof mem === 'number' && mem > 0 && mem <= 4) {
        low = true; why.push('mem=' + mem);
      }
      if (window.matchMedia &&
          window.matchMedia('(prefers-reduced-motion: reduce)').matches) {
        low = true; why.push('reduced-motion');
      }
      if (low) {
        document.documentElement.classList.add('low-end');
        state.tier = 'low';
        state.tierWhy = why.join(',');
      } else {
        state.tier = 'full';
        state.tierWhy = 'cores=' + (cores || '?') + ',mem=' + (mem || '?');
      }
    } catch (e) {
      /* a probe must never be able to stop the page from rendering */
      state.tier = 'full';
      state.tierWhy = 'probe failed';
    }
  }

  /* ------------------------------------------------------------ root bridge */
  var BRIDGES = ['ksu', 'kernelsu', 'KernelSU', 'KsuWebUI',
                 'apatch', 'APatch', 'APatchWebUI'];

  function bridge() {
    for (var i = 0; i < BRIDGES.length; i++) {
      var b = window[BRIDGES[i]];
      if (b && typeof b.exec === 'function') { state.bridge = BRIDGES[i]; return b; }
    }
    return null;
  }

  var FORMS = ['name3-json', 'fn3-json', 'fn2', 'obj3', 'sync1'];
  var cbSeq = 0;

  function tryForm(b, form, cmd, grace) {
    return new Promise(function (resolve) {
      var settled = false;
      var cbName = 'hifisrc_cb_' + (++cbSeq);
      var timer = null;

      function finish(v) {
        if (settled) return;
        settled = true;
        if (timer) clearTimeout(timer);
        try { delete window[cbName]; } catch (e) { /* ignore */ }
        resolve(v);
      }
      window[cbName] = function (errno, out, err) {
        finish({
          errno: Number(errno) || 0,
          stdout: out == null ? '' : String(out),
          stderr: err == null ? '' : String(err)
        });
      };
      function done(errno, out, err) { window[cbName](errno, out, err); }

      var r;
      try {
        if (form === 'name3-json')      r = b.exec(cmd, '{"cwd":"/"}', cbName);
        else if (form === 'fn3-json')   r = b.exec(cmd, '{"cwd":"/"}', done);
        else if (form === 'fn2')        r = b.exec(cmd, done);
        else if (form === 'obj3')       r = b.exec(cmd, { cwd: '/' }, done);
        else                            r = b.exec(cmd);
      } catch (e) {
        finish(null);
        return;
      }

      if (r && typeof r.then === 'function') {
        r.then(function (v) {
          if (typeof v === 'string') done(0, v, '');
          else done(v && v.errno, v && v.stdout, v && v.stderr);
        })['catch'](function (e) { done(-1, '', String(e)); });
        return;
      }
      if (typeof r === 'string') { done(0, r, ''); return; }
      if (r && typeof r === 'object' && 'errno' in r) { done(r.errno, r.stdout, r.stderr); return; }

      timer = setTimeout(function () { finish(null); }, grace);
    });
  }

  var negotiation = null;

  function negotiate(b) {
    if (negotiation) return negotiation;
    negotiation = (function () {
      var i = 0;
      function next() {
        if (i >= FORMS.length) throw new Error('ROOT_BRIDGE_NO_RESULT');
        var f = FORMS[i++];
        return tryForm(b, f, 'id -u', PROBE_GRACE).then(function (r) {
          if (!r) return next();
          state.form = f;
          state.probe = r;
          return f;
        });
      }
      return Promise.resolve().then(next);
    })();
    negotiation['catch'](function () { negotiation = null; });
    return negotiation;
  }

  function sh(cmd, depth) {
    depth = depth || 0;
    var b = bridge();
    if (!b) return Promise.reject(new Error('ROOT_BRIDGE_MISSING'));
    return Promise.resolve(state.form || negotiate(b))
      .then(function (form) { return tryForm(b, form, cmd, CMD_GRACE); })
      .then(function (r) {
        if (!r) {
          state.form = null;
          negotiation = null;
          if (depth === 0) return sh(cmd, 1);
          throw new Error('ROOT_BRIDGE_NO_RESULT');
        }
        state.last = { cmd: cmd, form: state.form, errno: r.errno,
                       stdout: r.stdout, stderr: r.stderr };
        return r;
      });
  }

  function q(p) { return "'" + String(p).replace(/'/g, "'\\''") + "'"; }

  /* ------------------------------------------------------- language loading
     The catalogs live in the module directory, so they are read through the
     same root bridge as everything else. Two reads per language switch is
     cheap; caching them means a switch does not touch the bridge at all after
     the first load. */
  var LANG_CACHE = {};

  function loadCatalog(lang) {
    if (LANG_CACHE[lang]) return Promise.resolve(LANG_CACHE[lang]);
    return resolveModule().then(function (md) {
      return sh('cat ' + q(md + '/lang/' + lang + '.cat') + ' 2>/dev/null');
    }).then(function (r) {
      var tbl = parseCatalog(r.stdout || '');
      if (Object.keys(tbl).length) {
        LANG_CACHE[lang] = tbl;
        return tbl;
      }
      throw new Error('EMPTY_CATALOG');
    })['catch'](function () {
      if (typeof fetch === 'function') {
        return fetch('../lang/' + lang + '.cat').then(function (res) {
          return res.ok ? res.text() : '';
        }).then(function (txt) {
          var tbl = parseCatalog(txt);
          if (Object.keys(tbl).length) LANG_CACHE[lang] = tbl;
          return tbl;
        })['catch'](function () { return {}; });
      }
      return {};
    });
  }

  /** Switch language, re-render the static DOM, and re-run the current sources. */
  function setLang(lang, persist) {
    lang = (lang === 'en') ? 'en' : 'zh';
    var other = lang === 'zh' ? 'en' : 'zh';
    return Promise.all([loadCatalog(lang), loadCatalog(other)]).then(function (both) {
      I18N.lang = lang;
      I18N.table = both[0] || {};
      /* The Chinese catalog is the last-resort fallback: if the active one is
         missing a key the page still shows readable Chinese rather than a raw
         key name. */
      I18N.fallback = (lang === 'zh') ? {} : (both[1] || {});
      try { localStorage.setItem('hifi.lang', lang); } catch (e) { /* private mode */ }
      try { document.documentElement.lang = (lang === 'en') ? 'en' : 'zh-CN'; } catch (e) {}
      var btn = $('btnLang');
      if (btn) {
        btn.textContent = other.toUpperCase();
        btn.setAttribute('data-lang', lang);
      }
      applyStaticI18n();
      /* Re-render every dynamic pane so switching languages leaves zero stale
         strings anywhere on the page. */
      try {
        if (LAST_STATUS) {
          renderStatus(LAST_STATUS);
        } else {
          renderPills();
          renderBits();
          renderSpk();
          renderSpkBits();
          renderSpkDsp();
          renderPa();
        }
      } catch (e) {}
      try { bgRender(); } catch (e) {}
      try { bgRenderRatio(); } catch (e) {}
      try { renderDb(dbState); } catch (e) {}
      try { renderDiag(); } catch (e) {}
      try {
        var dbx = $('doctorBox');
        if (dbx && dbx.dataset.raw && dbx.dataset.raw !== '—') {
          renderTerminal(dbx, dbx.dataset.raw, true);
        }
      } catch (e) {}
      if (persist) {
        hifi('set lang ' + lang)['catch'](function () { /* a read-only FS must not break the UI */ });
      }
      return lang;
    });
  }

  function initLang() {
    var saved = null;
    try { saved = localStorage.getItem('hifi.lang'); } catch (e) { /* ignore */ }
    return setLang(saved || 'zh', false);
  }

  /* ------------------------------------------------------------------- ui */
  function toast(msg, ms) {
    var t = document.querySelector('.toast');
    if (!t) {
      t = document.createElement('div');
      t.className = 'toast';
      document.body.appendChild(t);
    }
    t.textContent = msg;
    t.classList.add('show');
    clearTimeout(toast._t);
    toast._t = setTimeout(function () { t.classList.remove('show'); }, ms || 2200);
  }

  function banner(msg, isErr) {
    var el = $('banner');
    if (!el) return;
    if (!msg) { el.classList.add('hidden'); return; }
    el.textContent = msg;
    el.classList.toggle('err', !!isErr);
    el.classList.remove('hidden');
  }

  function fmtHz(v) {
    if (!v) return '—';
    var n = Number(v);
    if (!isFinite(n) || n <= 0) return '—';
    return (n % 1000 === 0 ? n / 1000 : (n / 1000).toFixed(1)) + ' kHz';
  }

  function esc(t) {
    return String(t).replace(/[&<>"]/g, function (c) {
      return ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' })[c];
    });
  }

  function clip(s, n) {
    s = String(s == null ? '' : s);
    return s.length > n ? s.slice(0, n) + ' …(+' + (s.length - n) + 'B)' : s;
  }

  /* Enhanced terminal renderer: preserves exact plain-text in el.textContent
     while wrapping lines for pure-CSS line numbers and collapsible sections */
  /* ------------------------------------------------------------ doctor nav
   * 深度校验一次输出 [1]..[7] 七段、几千字。以前要来回滑好几次才找到
   * 「到底生效没有」，这里给每一段一个可点的定位条：
   *   - 结论段永远排第一（那是绝大多数人真正想看的）
   *   - 点一下 = 滚到该段 + 自动展开（同时收起其它段，避免又被淹没）
   *   - 滚动时高亮当前所在段，知道自己在哪
   */
  function getDoctorLabels() {
    return {
      'verdict': { t: T('web.u008'), d: T('web.u009'), pri: 1 },
      'path':    { t: T('web.u010'), d: T('web.u011'), pri: 2 },
      'dac':     { t: T('web.u012'), d: T('web.u013'), pri: 3 },
      'policy':  { t: T('web.u014'), d: T('web.u015'), pri: 4 },
      '1':       { t: T('web.l5396'), d: T('web.l5397'), pri: 2 },
      '1b':      { t: T('web.l5398'), d: T('web.l5399'), pri: 3 },
      '2':       { t: T('web.l5400'), d: T('web.l5401'), pri: 4 },
      '3':       { t: T('web.l5402'), d: T('web.l5403'), pri: 5 },
      '4':       { t: T('web.l5404'), d: T('web.l5405'), pri: 6 },
      '5':       { t: T('web.l5406'), d: T('web.l5407'), pri: 7 },
      '6':       { t: T('web.l5408'), d: T('web.l5409'), pri: 8 },
      '7':       { t: T('web.l5410'), d: T('web.l5411'), pri: 1 },
      '8':       { t: T('web.l5412'), d: T('web.l5413'), pri: 9 },
      '9':       { t: 'DSP', d: T('web.l5414'), pri: 10 }
    };
  }

  /** 从段标题里抽出段号，如 "[5] 此刻真正..." -> "5" */
  function secKeyOf(text) {
    var m = String(text).match(/^\s*\[([0-9]+[a-z]?)\]/i);
    return m ? m[1].toLowerCase() : null;
  }

  function buildDoctorNav(box) {
    var nav = document.getElementById(box.id + 'Nav');
    if (!nav) return;
    var secs = box.querySelectorAll('.log-sec');
    if (!secs.length) { nav.innerHTML = ''; nav.hidden = true; return; }
    var labels = getDoctorLabels();

    var items = [];
    for (var i = 0; i < secs.length; i++) {
      var sec = secs[i];
      var key = sec.dataset.secKey;
      if (!key) {
        var hd = sec.querySelector('.log-sec-hd');
        if (!hd) continue;
        key = secKeyOf(hd.textContent);
        if (!key) continue;
        sec.dataset.secKey = key;
      }
      var meta = labels[key] || { t: '[' + key + ']', d: '', pri: 50 };
      sec.dataset.secIdx = String(i);
      items.push({ key: key, meta: meta, sec: sec });
    }
    if (!items.length) { nav.innerHTML = ''; nav.hidden = true; return; }

    items.sort(function (a, b) { return (a.meta.pri || 50) - (b.meta.pri || 50); });

    var html = [];
    for (var j = 0; j < items.length; j++) {
      var it = items[j];
      var isVerdict = it.meta.pri === 1;
      html.push('<button type="button" class="doc-chip' + (isVerdict ? ' verdict active' : '') +
        '" data-sec="' + esc(it.key) + '" title="' + esc(it.meta.d) + '">' +
        esc(it.meta.t) + '</button>');
    }
    nav.innerHTML = html.join('');
    nav.hidden = false;
  }

  /** Format lines of a doctor detail section with status highlights */
  function renderLinesHtml(lines) {
    var out = [];
    for (var i = 0; i < lines.length; i++) {
      var l = lines[i];
      if (/^-{20,}$/.test(l.trim())) continue;
      var isItem = /^\s*[①②③④⑤⑥⑦⑧]/.test(l);
      var cls = 'log-line';
      if (isItem) cls += ' hl-item';
      else if (/✅|已生效|已挂载|RUNNING|PCM_24|PCM_32|Active|Working/.test(l)) cls += ' hl-ok';
      else if (/⚠|❌|失败|未生效|被拒|不支持|降采样|Downsampled|Inactive|Warning/.test(l)) cls += ' hl-warn';
      var nl = i < lines.length - 1 ? '\n' : '';
      out.push('<span class="' + cls + '">' + esc(l) + nl + '</span>');
    }
    return out.join('');
  }

  /** Build a clean collapsible accordion section */
  function makeAccSec(key, title, subtitle, bodyHtml, collapsed, badge) {
    var cls = 'log-sec acc-sec' + (collapsed ? ' collapsed' : '');
    var head = '<div class="log-sec-hd acc-hd" role="button" tabindex="0">' +
      '<div class="acc-hd-main">' +
        '<span class="acc-title">' + (badge ? '<span class="acc-badge">' + esc(badge) + '</span>' : '') + esc(title) + '</span>' +
        (subtitle ? '<span class="acc-sub">' + esc(subtitle) + '</span>' : '') +
      '</div>' +
      '<span class="acc-chev" aria-hidden="true"></span>' +
    '</div>';
    return '<div class="' + cls + '" data-sec-key="' + esc(key) + '">' +
      head + '<div class="log-sec-body acc-body">' + bodyHtml + '</div></div>';
  }

  /** Group doctor [1]..[7] sections into 4 clean, user-friendly collapsible parts:
      1. Verdict ([7] summary) -- expanded by default at the top
      2. Live Audio Path ([5] + [6]) -- collapsed by default
      3. DAC Capability ([4]) -- collapsed by default
      4. Patch & System Details ([1] + [1b] + [2] + [3]) -- collapsed by default */
  function tryRenderGroupedDoctor(el, lines) {
    var buckets = {};
    var cur = null;
    for (var i = 0; i < lines.length; i++) {
      var l = lines[i];
      var k = secKeyOf(l);
      if (k) {
        cur = k;
        if (!buckets[cur]) buckets[cur] = [];
        buckets[cur].push(l);
      } else if (cur) {
        buckets[cur].push(l);
      }
    }
    if (!buckets['7'] || (!buckets['1'] && !buckets['4'] && !buckets['5'])) return false;

    /* Extract concise verdict block from [7] (the === ... === summary) and keep
       any trailing troubleshooting details inside the Live Path section so the
       top card stays crisp and easy to read in 2 seconds. */
    var sec7 = buckets['7'] || [];
    var verdictLines = [];
    var extra7 = [];
    var eqCount = 0;
    for (var s = 0; s < sec7.length; s++) {
      var ln = sec7[s];
      if (/^={10,}$/.test(ln.trim())) { eqCount++; continue; }
      if (eqCount === 1) {
        verdictLines.push(ln);
      } else if (eqCount >= 2) {
        extra7.push(ln);
      }
    }
    if (!verdictLines.length) verdictLines = sec7;

    var vText = verdictLines.join('\n');
    var vBadge = /❌/.test(vText) ? '❌' : (/⚠/.test(vText) ? '⚠️' : (/✅/.test(vText) ? '✅' : 'ℹ️'));

    var pathLines = [].concat(buckets['5'] || [], buckets['6'] || [], extra7);
    var dacLines = buckets['4'] || [];
    var policyLines = [].concat(buckets['1'] || [], buckets['1b'] || [], buckets['2'] || [], buckets['3'] || []);

    var html = [];
    html.push(makeAccSec('verdict', T('web.u008'), T('web.u009'), renderLinesHtml(verdictLines), false, vBadge));
    if (pathLines.length) {
      html.push(makeAccSec('path', T('web.u010'), T('web.u011'), renderLinesHtml(pathLines), true, ''));
    }
    if (dacLines.length) {
      html.push(makeAccSec('dac', T('web.u012'), T('web.u013'), renderLinesHtml(dacLines), true, ''));
    }
    if (policyLines.length) {
      html.push(makeAccSec('policy', T('web.u014'), T('web.u015'), renderLinesHtml(policyLines), true, ''));
    }

    el.innerHTML = html.join('');
    buildDoctorNav(el);
    return true;
  }

  /** 跳到某一段：展开它、收起其它、滚到可见位置并短暂高亮 */
  function jumpToDoctorSection(boxId, key) {
    var box = $(boxId);
    if (!box) return;
    var secs = box.querySelectorAll('.log-sec');
    var target = null;
    for (var i = 0; i < secs.length; i++) {
      if (secs[i].dataset.secKey === key) { target = secs[i]; break; }
    }
    if (!target) return;

    for (var j = 0; j < secs.length; j++) {
      secs[j].classList.toggle('collapsed', secs[j] !== target);
    }

    box.classList.add('has-jump');
    var nav = document.getElementById(boxId + 'Nav');
    if (nav) {
      var chips = nav.querySelectorAll('.doc-chip');
      for (var k = 0; k < chips.length; k++) {
        chips[k].classList.toggle('active', chips[k].dataset.sec === key);
      }
    }

    var anchorEl = (nav && !nav.hidden) ? nav : target;
    var top = anchorEl.getBoundingClientRect().top + (window.scrollY || window.pageYOffset || 0);
    var y = Math.max(0, top - 12);
    if (window.HiFiMotion && window.HiFiMotion.settle) {
      var startY = window.scrollY || window.pageYOffset || 0;
      window.HiFiMotion.tween({
        from: startY,
        to: y,
        omega: 14,
        onFrame: function (v) { window.scrollTo(0, v); }
      });
    } else {
      window.scrollTo({ top: y, behavior: 'smooth' });
    }

    target.classList.remove('flash');
    void target.offsetWidth;
    target.classList.add('flash');
    setTimeout(function () { target.classList.remove('flash'); }, 1300);
  }

  function renderTerminal(el, rawText, allowFold) {
    if (!el) return;
    var txt = String(rawText == null ? '—' : rawText);
    el.dataset.raw = txt;
    var lines = txt.split('\n');
    if (lines.length <= 1 && (txt === '—' || !txt)) {
      el.textContent = txt || '—';
      return;
    }
    if (allowFold && el.id === 'doctorBox' && tryRenderGroupedDoctor(el, lines)) {
      return;
    }
    var html = [];
    var inSec = false;
    for (var i = 0; i < lines.length; i++) {
      var l = lines[i];
      var isSecHd = allowFold && /^\s*\[[0-9]+[a-z]?\]/i.test(l);
      var isItem = allowFold && /^\s*[①②③④⑤⑥⑦⑧]/.test(l);
      var cls = 'log-line';
      if (isSecHd) cls += ' hl-sec log-sec-hd';
      else if (isItem) cls += ' hl-item';
      else if (/✅|已生效|已挂载|RUNNING|PCM_24|PCM_32|Active|Working/.test(l)) cls += ' hl-ok';
      else if (/⚠|❌|失败|未生效|被拒|不支持|Downsampled|Inactive/.test(l)) cls += ' hl-warn';

      var nl = i < lines.length - 1 ? '\n' : '';
      if (isSecHd) {
        if (inSec) html.push('</div></div>');
        html.push('<div class="log-sec collapsed"><span class="' + cls + '">' + esc(l) + nl + '</span><div class="log-sec-body">');
        inSec = true;
      } else {
        html.push('<span class="' + cls + '">' + esc(l) + nl + '</span>');
      }
    }
    if (inSec) html.push('</div></div>');
    el.innerHTML = html.join('');
    if (allowFold) buildDoctorNav(el);
  }

  function copyTerminal(boxId, btnEl) {
    var el = $(boxId);
    if (!el) return;
    var text = el.dataset.raw || el.textContent || '';
    if (!text || text === '—') {
      toast(T("web.l5415"));
      return;
    }
    function ok() {
      toast(T("web.l5416") + text.length + T("web.l5417"));
      if (btnEl) {
        var orig = btnEl.textContent;
        btnEl.textContent = T("web.l5418");
        setTimeout(function () { btnEl.textContent = orig; }, 1400);
      }
    }
    if (navigator.clipboard && navigator.clipboard.writeText) {
      navigator.clipboard.writeText(text).then(ok)['catch'](function () { fallbackCopy(text, ok); });
    } else {
      fallbackCopy(text, ok);
    }
  }

  function fallbackCopy(text, onOk) {
    try {
      var ta = document.createElement('textarea');
      ta.value = text;
      ta.style.position = 'fixed';
      ta.style.opacity = '0';
      document.body.appendChild(ta);
      ta.select();
      document.execCommand('copy');
      document.body.removeChild(ta);
      onOk();
    } catch (e) {
      toast(T("web.l5419"));
    }
  }

  function toggleFoldTerminal(boxId, btnEl) {
    var el = $(boxId);
    if (!el) return;
    var secs = el.querySelectorAll('.log-sec');
    if (!secs.length) {
      toast(T("web.l5420"));
      return;
    }
    var anyOpen = false;
    for (var i = 0; i < secs.length; i++) {
      if (!secs[i].classList.contains('collapsed')) { anyOpen = true; break; }
    }
    for (var j = 0; j < secs.length; j++) {
      secs[j].classList.toggle('collapsed', anyOpen);
    }
    if (!anyOpen) el.classList.remove('has-jump');
    if (btnEl) btnEl.textContent = anyOpen ? T("web.l5421") : T("web.l5422");
  }

  function currentPreset() {
    if (Number(state.max) === 384000 && Number(state.mixer) === 384000) return '384mix';
    if (Number(state.max) === 384000 && Number(state.mixer) === 192000) return '192mix';
    if (Number(state.max) === 384000 && Number(state.mixer) === 44100) return '44k';
    if (Number(state.max) === 384000 && Number(state.mixer) === 48000) return '384k';
    if (Number(state.max) === 192000 && Number(state.mixer) === 48000) return '192k';
    if (Number(state.max) === 96000 && Number(state.mixer) === 48000) return '96k';
    return null;
  }

  function renderPills() {
    var host = $('pillMax');
    host.innerHTML = '';
    RATES.forEach(function (r) {
      var b = document.createElement('button');
      b.className = 'pill' + (Number(state.max) === r[0] ? ' sel' : '');
      b.dataset.v = r[0];
      b.textContent = r[1];
      if (r[0] === 96000) b.title = T("web.l5423");
      if (r[0] === 384000) b.title = T("web.l5424");
      host.appendChild(b);
    });
    var mh = $('pillMixer');
    if (mh) {
      mh.innerHTML = '';
      MIXERS.forEach(function (m) {
        var el = document.createElement('button');
        el.className = 'pill' + (Number(state.mixer) === m[0] ? ' sel' : '');
        el.dataset.v = m[0];
        el.textContent = m[1];
        var em = document.createElement('em');
        em.textContent = m[2] ? T(m[2]) : '';
        el.appendChild(em);
        mh.appendChild(el);
      });
    }
    var ph = $('pillHifi');
    if (ph) {
      ph.innerHTML = '';
      HIFIS.forEach(function (m) {
        var el = document.createElement('button');
        el.className = 'pill' + (String(state.hifi) === String(m[0]) ? ' sel' : '');
        el.dataset.h = m[0];
        el.textContent = m[1];
        var em = document.createElement('em');
        em.textContent = m[2] ? T(m[2]) : (m[3] || '');
        el.appendChild(em);
        ph.appendChild(el);
      });
    }
    var cur = currentPreset();
    Array.prototype.forEach.call($('pillPreset').children, function (b) {
      b.classList.toggle('sel', b.dataset.p === cur);
    });
    $('btnRestart').setAttribute('aria-checked', state.restart ? 'true' : 'false');
  }

  function renderBits() {
    var host = $('pillBits');
    if (!host) return;
    host.innerHTML = '';
    BITS.forEach(function (b) {
      var el = document.createElement('button');
      el.className = 'pill' + (Number(state.bits) === b[0] ? ' sel' : '');
      el.dataset.b = b[0];
      el.textContent = b[1];
      el.title = b[2] ? T(b[2]) : (b[3] || '');
      host.appendChild(el);
    });
  }

  function renderSpk() {
    var host = $('pillSpk');
    if (!host) return;
    host.innerHTML = '';
    SPK_RATES.forEach(function (r) {
      var el = document.createElement('button');
      el.className = 'pill' + (String(state.spk) === String(r[0]) ? ' sel' : '');
      el.dataset.v = r[0];
      el.textContent = r[1];
      var em = document.createElement('em');
      em.textContent = r[2] ? T(r[2]) : '';
      el.appendChild(em);
      host.appendChild(el);
    });
  }

  function renderSpkDsp() {
    var host = $('pillSpkDsp');
    if (!host) return;
    host.innerHTML = '';
    SPK_DSP.forEach(function (b) {
      var el = document.createElement('button');
      el.className = 'pill' + (Number(state.spkDsp) === b[0] ? ' sel' : '');
      el.dataset.d = b[0];
      el.textContent = b[1] ? b[1] : T(b[3]);
      el.title = b[2] ? T(b[2]) : '';
      host.appendChild(el);
    });
  }

  function renderSpkBits() {
    var host = $('pillSpkBits');
    if (!host) return;
    host.innerHTML = '';
    SPK_BITS.forEach(function (b) {
      var el = document.createElement('button');
      el.className = 'pill' + (Number(state.spkBits) === b[0] ? ' sel' : '');
      el.dataset.b = b[0];
      el.textContent = b[1];
      el.title = b[2] ? T(b[2]) : (b[3] || '');
      host.appendChild(el);
    });
  }

  /* Update the 7-segment stepped VU meter & A/B button label */
  function syncPaVisuals() {
    var cur = state.paGain === null || state.paGain === undefined ? 0 : Number(state.paGain);
    if (cur > 0) state.paLastNonZero = cur;
    var meter = $('paMeter');
    if (meter) {
      var segs = meter.querySelectorAll('.pa-seg');
      for (var i = 0; i < segs.length; i++) {
        var lv = Number(segs[i].dataset.lv);
        segs[i].classList.toggle('active', lv <= cur);
        segs[i].classList.toggle('armed', state.paConfirm !== null && lv === Number(state.paConfirm));
      }
    }
    var ro = $('paMeterReadout');
    if (ro) {
      if (state.paConfirm !== null) {
        ro.textContent = T("web.l5425") + (state.paConfirm === 0 ? '0 dB' : '+' + state.paConfirm + ' dB');
        ro.className = 'pa-readout mono tabular warn';
      } else if (cur === 0) {
        ro.textContent = '0 dB · SAFE';
        ro.className = 'pa-readout mono tabular';
      } else if (cur <= 2) {
        ro.textContent = '+' + cur + ' dB · MILD BOOST';
        ro.className = 'pa-readout mono tabular warn';
      } else {
        ro.textContent = '+' + cur + ' dB · HIGH POWER';
        ro.className = 'pa-readout mono tabular danger';
      }
    }
    var abLbl = $('paAbLabel');
    if (abLbl) {
      var target = state.paLastNonZero || 1;
      abLbl.textContent = cur === 0
        ? (T("web.l5426") + target + 'dB')
        : (T("web.l5427") + cur + 'dB)');
    }
  }

  /* smart PA pills.  the selected tier comes from state.pa_gain, i.e. from
     the persisted CONFIG (json), never from a tinymix read -- the WebUI must
     not depend on root-only mixer control reads. */
  function renderPa() {
    var host = $('pillPa');
    if (!host) return;
    host.innerHTML = '';
    var cur = state.paGain === null ? 0 : Number(state.paGain);
    PA_GAINS.forEach(function (g) {
      var el = document.createElement('button');
      var armed = state.paConfirm === g[0];
      el.className = 'pill' + (cur === g[0] ? ' sel' : '') + (armed ? ' arm' : '');
      el.dataset.g = g[0];
      el.textContent = g[1] ? g[1] : T(g[2]);
      host.appendChild(el);
    });
    var st = $('paState');
    if (st) {
      if (state.paGain === null || state.paGain === undefined) {
        st.textContent = T("web.l5428");
      } else if (Number(state.paGain) === 0) {
        st.textContent = T("web.l5429");
      } else {
        st.textContent = T("web.l5430") + Number(state.paGain) +
          T("web.l5431");
      }
      if (state.paBoost !== null && state.paBoost !== undefined && Number(state.paBoost) !== 2) {
        st.textContent += '；boost ' + Number(state.paBoost) + T("web.l5432");
      }
    }
    syncPaVisuals();
  }

  /* ---------------------------------------------------- real loudness (dB)
     A SEPARATE lever from the PA power tier, because they do different things:
     the tier writes the amplifier's own gain register, this writes the base
     attenuation (ACF firmware) or the digital input gain.  On every device
     measured so far the tier alone did not change the acoustic output, so the
     two must never be presented as "the same knob, bigger". */
  function renderDb(d) {
    var pathEl = $('dbPath');
    var stateEl = $('dbState');
    var lbl = $('dbToggleLabel');
    if (!pathEl || !stateEl) return;
    d = d || {};
    if (!d.path || d.path === 'none') {
      pathEl.textContent = T("web.l5433");
      pathEl.className = 'db-path off';
      stateEl.textContent = T("web.l5434") +
                            T("web.l5435");
      if (lbl) lbl.textContent = T("web.l5436");
      return;
    }
    if (d.path === 'acf') {
      pathEl.textContent = T("web.l5437");
      pathEl.className = 'db-path' + (d.active ? ' on' : '');
      stateEl.textContent = d.active
        ? (T("web.l5438") + (d.top == null ? '?' : d.top) +
           T("web.l5439") + (d.bot == null ? '?' : d.bot) + T("web.l5440"))
        : (T("web.l5441") + (d.top == null ? '?' : d.top) +
           T("web.l5442") + (d.bot == null ? '?' : d.bot) + T("web.l5443"));
      if (lbl) lbl.textContent = d.active ? T("web.l5444") : T("web.l5445");
      return;
    }
    /* digital path */
    pathEl.textContent = T("web.l5446");
    pathEl.className = 'db-path' + (d.active ? ' on' : '');
    var bits = [];
    if (d.gain != null) bits.push(T("web.l5447") + d.gain + ' dB');
    if (d.balance != null && Number(d.balance) !== 0) bits.push(T("web.l5448") + d.balance + ' dB');
    if (d.margin != null) bits.push(T("web.l5449") + d.margin + ' dB');
    stateEl.textContent = (d.active ? T("web.l5450") : T("web.l5451")) +
      (bits.length ? bits.join(' · ') : T("web.l5452")) +
      (d.muted ? T("web.l5453") : '') + (d.bypassed ? T("web.l5454") : '');
    if (lbl) lbl.textContent = d.active ? T("web.l5455") : T("web.l5456");
  }

  /* Ask the controller for the loudness state.  Kept on its own command
     (`pa db status`) rather than folded into `json`: the probe touches the
     filesystem and a mounted blob, and `json` is polled by everything. */
  function refreshDb() {
    return hifi('pa db status').then(function (r) {
      var txt = String(r.stdout || '');
      var d = { path: 'none' };
      if (/ACF/.test(txt)) {
        d.path = 'acf';
        var m = txt.match(/上扬 scene0\s*:\s*衰减\s*(\d+)/);
        var n = txt.match(/下扬 scene0\s*:\s*衰减\s*(\d+)/);
        if (m) d.top = Number(m[1]);
        if (n) d.bot = Number(n[1]);
        d.active = /已挂载自定义 ACF/.test(txt);
      } else if (/数字域|inputGain/.test(txt)) {
        d.path = 'dyn';
        d.active = /运行中/.test(txt);
        var g = txt.match(/^\s+gain\s+([-\d.]+)/m);
        var b = txt.match(/^\s+balance\s+([-\d.]+)/m);
        var vm = txt.match(/^\s+vcomp_margin\s+([-\d.]+)/m);
        if (g) d.gain = Number(g[1]);
        if (b) d.balance = Number(b[1]);
        if (vm) d.margin = Number(vm[1]);
        d.muted = /静音测试中/.test(txt);
        d.bypassed = /已旁路/.test(txt);
      }
      dbState = d;
      renderDb(d);
      return d;
    })['catch'](function () {
      renderDb({ path: 'none' });
      return { path: 'none' };
    });
  }

  function dbToggle(d) {
    var on = d && d.path === 'acf' ? !d.active : !d.active;
    var cmd = on ? 'pa db on' : 'pa db off';
    busy(true, on ? T("web.l5457") : T("web.l5458"));
    return hifi(cmd).then(function (r) {
      busy(false);
      var txt = ((r.stdout || '') + (r.stderr || '')).trim();
      if (r.errno !== 0) {
        banner(T("web.l5459") + (txt || T("web.l5460")), true);
      } else {
        toast(on ? T("web.l5461") : T("web.l5462"));
        banner('');
      }
      return refreshDb();
    })['catch'](function (e) {
      busy(false); banner(T("web.l5463") + explain(e), true);
    });
  }

  /* self test: concise summary on top + collapsible technical details below so
     ordinary users see at a glance whether the module is connected & active,
     while tapping expands bridge/path/raw command info for troubleshooting. */
  function renderDiag() {
    var el = $('diagBox');
    if (!el) return;
    var raw = [];
    raw.push(T("web.l5464") + (state.bridge || T("web.l5465")));
    raw.push(T("web.l5466") + (state.form || '—') + '   [name3-json = exec(cmd, optsJson, cbName)]');
    raw.push(T("web.l5467") + (state.mod || T("web.l5468")));
    raw.push(T("web.l5469") + fmtHz(state.mixer) + T("web.l5470") + fmtHz(state.max) +
             T("web.l5471") + state.bits + 'bit');
    if (state.last) {
      raw.push(T("web.l5472") + state.last.cmd);
      raw.push('  errno     : ' + state.last.errno);
      raw.push('  stdout    : ' + (clip(state.last.stdout, 700) || T("web.l5473")));
      raw.push('  stderr    : ' + (clip(state.last.stderr, 700) || T("web.l5474")));
    } else {
      raw.push(T("web.l5475"));
    }
    el.dataset.raw = raw.join('\n');

    var connOk = !!(state.bridge && state.mod);
    var sumStatus = !connOk ? T('web.u021') : (state.applied ? T('web.u019') : T('web.u020'));
    var sumBadge = !connOk ? '❌' : (state.applied ? '✅' : '⚠️');
    var sumLines = [
      sumStatus,
      T('web.u022', fmtHz(state.mixer), fmtHz(state.max), state.bits)
    ];
    var envLines = [
      T("web.l5464") + (state.bridge || T("web.l5465")),
      T("web.l5466") + (state.form || '—'),
      T("web.l5467") + (state.mod || T("web.l5468"))
    ];
    var cmdLines = state.last ? [
      T("web.l5472") + state.last.cmd,
      '  errno  : ' + state.last.errno,
      '  stdout : ' + (clip(state.last.stdout, 700) || T("web.l5473")),
      '  stderr : ' + (clip(state.last.stderr, 700) || T("web.l5474"))
    ] : [T("web.l5475")];

    var html = [];
    html.push(makeAccSec('diag-sum', T('web.u016'), '', renderLinesHtml(sumLines), false, sumBadge));
    html.push(makeAccSec('diag-env', T('web.u017'), T('web.u023'), renderLinesHtml(envLines), true, ''));
    html.push(makeAccSec('diag-cmd', T('web.u018'), T('web.u024'), renderLinesHtml(cmdLines), true, ''));
    el.innerHTML = html.join('');
  }

  /* The last status object, so a language switch can repaint every label
     without asking the device again. Cheap (one object) and it keeps the
     switch instant. */
  var LAST_STATUS = null;

  function renderStatus(s) {
    LAST_STATUS = s;
    state.mixer = Number(s.mixer_rate);
    state.max = Number(s.max_rate);
    state.hifi = s.hifi_rate || 'auto';
    state.bits = Number(s.bit_depth) || 32;
    state.spk = s.spk_rate || 'auto';
    state.spkBits = Number(s.spk_bits) || 16;
    state.spkDsp = Number(s.spk_dsp_bits) || 16;
    state.paGain = (s.pa_gain === undefined || s.pa_gain === null) ? null : Number(s.pa_gain);
    state.paBoost = (s.pa_boost === undefined || s.pa_boost === null) ? null : Number(s.pa_boost);
    state.paConfirm = null;
    state.restart = !(s.restart === 0 || s.restart === false);
    state.applied = !!s.applied;
    state.enabled = s.enabled === 0 ? 0 : 1;

    var verTxt = 'v' + (s.version || '?');
    $('badgeVersion').textContent = verTxt;
    var footVer = $('footVersion');
    if (footVer) footVer.textContent = verTxt;
    var badge = $('badgeApplied');
    var led = $('heroLed');
    if (s.enabled === 0) {
      badge.textContent = T("web.l5476");
      badge.className = 'badge off';
      if (led) led.className = 'led-dot off';
    } else if (s.applied) {
      badge.textContent = T("web.l5477");
      badge.className = 'badge on';
      if (led) led.className = 'led-dot on';
    } else {
      badge.textContent = T("web.l5478");
      badge.className = 'badge off';
      if (led) led.className = 'led-dot off';
    }

    $('stApplied').textContent = s.applied ? T("web.l5479") : T("web.l5480");
    $('stMixer').textContent = fmtHz(s.mixer_rate);
    $('stMax').textContent = fmtHz(s.max_rate);
    var stHf = $('stHifi');
    if (stHf) stHf.textContent = (s.hifi_rate || 'auto') === 'auto'
      ? T("web.l5481") : fmtHz(s.hifi_rate) + T("web.l5482");
    var stB = $('stBits');
    if (stB) stB.textContent = s.bit_depth ? (s.bit_depth + '-bit') : '—';
    var stS = $('stSpk');
    if (stS) stS.textContent = (s.spk_rate || 'auto') === 'auto'
      ? T("web.l5483") : fmtHz(s.spk_rate) + T("web.l5484");
    var stSB = $('stSpkBits');
    if (stSB) stSB.textContent = state.spkBits + '-bit';
    var stDsp = $('stSpkDsp');
    if (stDsp) stDsp.textContent = Number(state.spkDsp) === 16
      ? T("web.l5485") : state.spkDsp + T("web.l5486");
    $('stAudio').textContent = s.audioserver || '—';
    var dia = s.dialect && s.dialect !== 'unknown'
      ? ' / ' + (s.dialect === 'qti' ? 'AIDL' : 'HIDL') : '';
    $('stDevice').textContent = (s.device || '—') + ' / SDK ' + (s.sdk || '—') + dia;
    var stF = $('stFiles');
    if (stF) {
      var ok = Number(s.applied_files || 0), all = Number(s.total_files || 0);
      stF.textContent = all ? (ok + ' / ' + all + T("web.l5487")) : '—';
    }
    var hOn = !(s.hal_enabled === 0 || s.hal_enabled === false);
    var hAll = Number(s.hal_files || 0), hOk = Number(s.hal_applied || 0);
    var stH = $('stHal');
    if (stH) {
      if (!hOn) stH.textContent = T("web.l5488");
      else if (!hAll) stH.textContent = T("web.l5489");
      else stH.textContent = hOk + ' / ' + hAll + T("web.l5490");
    }
    $('stTarget').textContent = s.target || T("web.l5491");
    renderTerminal($('logBox'), (s.log_tail || '').replace(/\n$/, '') || '—', false);

    if (s.old_module) {
      banner(T("web.l5492"), true);
    } else if (!state.applied) {
      banner(T("web.l5493"), false);
    } else if (hOn && hAll && !hOk) {
      banner(T("web.l5494") +
             T("web.l5495") +
             T("web.l5496"), true);
    } else if (hOn && !hAll) {
      banner(T("web.l5497"), false);
    } else if (s.dac_max && Number(s.dac_max) < Number(s.max_rate)) {
      banner(T("web.l5498") + fmtHz(s.dac_max) + T("web.l5499") +
             fmtHz(s.max_rate) + T("web.l5500"), true);
    } else if (s.dac_max && Number(s.dac_max) > Number(s.max_rate)) {
      banner(T("web.l5501") + fmtHz(s.dac_max) + T("web.l5502") + fmtHz(s.max_rate) + T("web.l5503"), false);
    } else {
      banner('');
    }

    renderPills();
    renderBits();
    renderSpk();
    renderSpkBits();
    renderSpkDsp();
    renderPa();
    renderDac(s);
    renderDiag();
  }

  function renderDac(s) {
    var box = $('dacBox');
    if (!s.dac_name) {
      box.innerHTML = '<p class="muted">' + esc(T('web.u001')) + '</p>';
      return;
    }
    var html = '<div class="dname">' + esc(s.dac_name) + '</div>';
    html += '<div class="drow">' + esc(T('web.u002')) + '<b>' + fmtHz(s.dac_max) + '</b></div>';
    if (s.dac_formats) {
      html += '<div class="drow">' + esc(T('web.u003')) + '<b>' + esc(s.dac_formats) + '</b>' + esc(T('web.u004')) + '</div>';
    }
    var cap = dacBits(s.dac_formats);
    if (state.max && s.dac_max && Number(state.max) > Number(s.dac_max)) {
      html += '<div class="drow">' + esc(T('web.u005')) + '</div>';
    }
    if (cap && state.bits && Number(state.bits) > cap) {
      html += '<div class="drow">⚠ ' + state.bits + T("web.l5504") + cap +
              T("web.l5505") + cap + 'bit</div>';
    }
    if (Number(s.dac_max) >= 96000) {
      html += '<div class="drow">' + esc(T('web.u006')) + '</div>';
    }
    box.innerHTML = html;
  }

  function dacBits(formats) {
    var f = String(formats || '').toUpperCase();
    var m = 0;
    if (f.indexOf('S16') !== -1) m = Math.max(m, 16);
    if (f.indexOf('S24') !== -1) m = Math.max(m, 24);
    if (f.indexOf('S32') !== -1) m = Math.max(m, 32);
    return m;
  }

  function busy(on, label) {
    ['btnApply', 'btnReset', 'btnDac', 'btnRefresh', 'btnDiag', 'btnDoctor', 'btnAdapt',
     'btnSpkFlat', 'btnSpkAuto', 'btnPaAB', 'btnPaSafeReset'].forEach(function (id) {
      var el = $(id);
      if (el) el.disabled = !!on;
    });
    Array.prototype.forEach.call($('pillPreset').children, function (b) { b.disabled = !!on; });
    var pbg = $('pillBg');
    if (pbg) Array.prototype.forEach.call(pbg.children, function (b) { b.disabled = !!on; });
    ['btnBgOff', 'btnBgPick', 'btnBgSave', 'btnBgClear', 'btnBgRename'].forEach(function (id) {
      var el = $(id);
      if (el) el.disabled = !!on;
    });
    var pb = $('pillBits');
    if (pb) Array.prototype.forEach.call(pb.children, function (b) { b.disabled = !!on; });
    var ps = $('pillSpk');
    if (ps) Array.prototype.forEach.call(ps.children, function (b) { b.disabled = !!on; });
    var psb = $('pillSpkBits');
    if (psb) Array.prototype.forEach.call(psb.children, function (b) { b.disabled = !!on; });
    var psd = $('pillSpkDsp');
    if (psd) Array.prototype.forEach.call(psd.children, function (b) { b.disabled = !!on; });
    var pp = $('pillPa');
    if (pp) Array.prototype.forEach.call(pp.children, function (b) { b.disabled = !!on; });
    if (on && label) $('btnApply').textContent = label;
    if (!on) $('btnApply').textContent = T("web.l5506");
  }

  /* -------------------------------------------------------------- commands */
  function resolveModule() {
    if (state.mod) return Promise.resolve(state.mod);

    var probes = [
      'ls -1d ' + CANDIDATES.join(' '),
      'for d in /data/adb/modules /data/adb/modules_update; do ' +
        '[ -f "$d/' + MOD_ID + '/module.prop" ] && echo "$d/' + MOD_ID + '"; done',
      'for f in /data/adb/modules/*/module.prop /data/adb/modules_update/*/module.prop; do ' +
        '[ -f "$f" ] || continue; ' +
        'grep -q "^id=' + MOD_ID + '$" "$f" && echo "${f%/module.prop}"; done'
    ];

    var i = 0;
    function attempt() {
      if (i >= probes.length) throw new Error('MODULE_DIR_NOT_FOUND');
      return sh(probes[i++]).then(function (r) {
        var first = String(r.stdout || '').split('\n')
          .map(function (s) { return s.replace(/\s+$/, ''); })
          .filter(function (s) { return s.length > 0; })[0];
        if (!first) return attempt();
        state.mod = first.replace(/\/+$/, '');
        return state.mod;
      });
    }
    return Promise.resolve().then(attempt);
  }

  function hifi(args) {
    return resolveModule().then(function (m) {
      return sh('sh ' + q(m + '/bin/hifi') + ' ' + args);
    });
  }

  function explain(e) {
    var m = String((e && e.message) || e);
    if (m === 'ROOT_BRIDGE_MISSING') {
      return T('web.u007') + 'su -c "' +
             '/data/adb/modules/' + MOD_ID + '/bin/hifi status"';
    }
    if (m === 'ROOT_BRIDGE_NO_RESULT') {
      return T("web.l5507") + (state.bridge || '?') + T("web.l5508") + FORMS.length +
             T("web.l5509");
    }
    if (m === 'MODULE_DIR_NOT_FOUND') {
      return T("web.l5510") + (state.bridge || '?') + T("web.l5511") + (state.form || '?') +
             T("web.l5512") + MOD_ID + '。';
    }
    return m;
  }

  function refresh() {
    busy(true);
    return hifi('json')
      .then(function (r) {
        var txt = String(r.stdout || '').trim();
        var start = txt.indexOf('{');
        if (start < 0) {
          throw new Error(T("web.l5513") +
                          clip(String(r.stderr || '').trim(), 200) + '）');
        }
        renderStatus(JSON.parse(txt.slice(start)));
        busy(false);
        refreshDb();
      })
      ['catch'](function (e) {
        busy(false);
        var m = String((e && e.message) || e);
        if (m === 'ROOT_BRIDGE_MISSING') {
          $('badgeApplied').textContent = T("web.l5514");
          $('badgeApplied').className = 'badge off';
          var led = $('heroLed');
          if (led) led.className = 'led-dot off';
        }
        banner(T("web.l5515") + explain(e), true);
        renderDiag();
      });
  }

  /* --------------------------------------------------- two-phase apply
     `hifi apply --bg` forks the real work and returns at once; the verdict
     lands in a file on the device as "done <rc> <started> <finished>".
     Polling that file is the ONLY thing the page does while work runs, so the
     UI stays responsive and the user sees progress instead of a dead button.

     Three failure modes this has to survive, all of which happen on real
     devices:
       * the bridge dies mid-poll  -> we keep polling, because the WORK is on
         the device and it may well still finish; only BG_MAX_MS gives up.
       * the verdict never appears (child killed, ROM rebooted) -> BG_MAX_MS
         ends the wait with an honest "还在后台跑" instead of a fake success.
       * `busy` locked gesture handling -> body gets touch-action: pan-y for
         the duration, so a scroll is not swallowed by the disabled controls.
  */
  var bgTimer = null;

  function bgStop() {
    if (bgTimer) { clearInterval(bgTimer); bgTimer = null; }
    document.body.classList.remove('bg-busy');
  }

  /* Submit one command in the background and resolve with its exit code.
     `cmd` is a fixed verb from this file (never user text), `arg` is its single
     operand -- both are passed as separate argv slots by the controller. */
  function runBg(cmd, arg, onTick) {
    return new Promise(function (resolve, reject) {
      var started = Date.now();
      bgStop();
      /* The document-level flag is what keeps scrolling alive while every
         control is disabled: without it the WebView treats the whole gesture
         as pending input and drops it. */
      document.body.classList.add('bg-busy');

      hifi('run-status').then(function (r) {
        var txt = String(r.stdout || '').trim();
        if (!txt) return null;                    /* nothing ran yet: fine     */
        return txt;
      })['catch'](function () { return null; }).then(function (cur) {
        /* A live run from a previous tap is not ours to wait on -- the device
           would refuse the submit anyway.  Tell the user rather than queue. */
        if (cur && cur.indexOf('running') === 0) {
          bgStop();
          reject(new Error(T("web.l5516")));
          return;
        }
        return hifi(cmd + ' --bg' + (arg ? ' ' + arg : ''));
      }).then(function (r) {
        if (!r) return;
        var out = String((r.stdout || '') + (r.stderr || '')).trim();
        /* rc=75 is the controller's "busy" answer: a real child is alive.
           Surface it instead of pretending the tap was accepted. */
        if (r.errno === 75 || /^busy\b/.test(out)) {
          bgStop();
          reject(new Error(T("web.l5517")));
          return;
        }
        if (r.errno !== 0 || /failed/i.test(out)) {
          bgStop();
          reject(new Error(out || T("web.l5518")));
          return;
        }
        bgTimer = setInterval(function () {
          hifi('run-status').then(function (rr) {
            var v = String(rr.stdout || '').trim();
            if (!v || v === 'idle') {
              /* no verdict yet -- the child may not have written one at all  */
            } else if (v.indexOf('running') === 0) {
              if (onTick) onTick(Date.now() - started);
              return;
            } else if (v.indexOf('done') === 0) {
              var parts = v.split(/\s+/);
              bgStop();
              resolve({ rc: Number(parts[1]), started: parts[2], finished: parts[3] });
              return;
            }
            if (Date.now() - started > BG_MAX_MS) {
              bgStop();
              reject(new Error(T("web.l5519")));
              return;
            }
            if (onTick) onTick(Date.now() - started);
          })['catch'](function () {
            /* a poll error is NOT a task failure: the work runs on the device  */
            if (Date.now() - started > BG_MAX_MS) {
              bgStop();
              reject(new Error(T("web.l5520")));
            }
          });
        }, BG_POLL_MS);
      })['catch'](function (e) {
        bgStop();
        reject(e);
      });
    });
  }

  function applyLabel(sec) {
    return sec > 30 ? T("web.l5521") + sec + T("web.l5522") : T("web.l5523");
  }

  function applySettings() {
    busy(true, T("web.l5524"));
    /* Batch all nine knob writes into a single root invocation (~0.3s instead
       of 9 sequential ~0.35s shell spawns = ~3s saved), then launch the heavy
       apply asynchronously via runBg(). */
    var setCmd = 'set mixer ' + state.mixer +
                 ' max ' + state.max +
                 ' hifirate ' + state.hifi +
                 ' bitdepth ' + state.bits +
                 ' spk ' + state.spk +
                 ' spkbits ' + state.spkBits +
                 ' spkdsp ' + state.spkDsp +
                 ' restart ' + (state.restart ? 1 : 0) +
                 ' enabled 1';
    return hifi(setCmd)
      .then(function () {
        return runBg('apply', '', function (ms) {
          busy(true, applyLabel(Math.floor(ms / 1000)));
        });
      })
      .then(function (res) {
        busy(false);
        if (res.rc !== 0) {
          banner(T("web.l5525") + res.rc + T("web.l5526"), true);
        } else {
          toast(T("web.l5527") + fmtHz(state.mixer) + T("web.l5528") + fmtHz(state.max) +
                T("web.l5529") + state.hifi + T("web.l5530") + state.bits + 'bit' +
                T("web.l5531") + (state.spk === 'auto' ? 'auto' : fmtHz(state.spk)) + ' / ' + state.spkBits + 'bit' +
                ' / DSP ' + (Number(state.spkDsp) === 16 ? T("web.l5532") : state.spkDsp + 'bit'));
          banner('');
        }
        return refresh();
      })
      ['catch'](function (e) {
        busy(false); banner(T("web.l5533") + explain(e), true); renderDiag();
      });
  }

  function applyPreset(key) {
    var p = PRESETS[key];
    if (!p) return;
    busy(true, T("web.l5534"));

    if (p.auto) {
      /* `preset auto` reads the dongle and then applies, so it is as expensive
         as a plain apply -- same two-phase treatment.  The dongle probe result
         only exists in the RUN LOG, so the success copy is generic here. */
      return hifi('set restart ' + (state.restart ? 1 : 0))
        .then(function () {
          return runBg('preset', 'auto', function (ms) {
            busy(true, applyLabel(Math.floor(ms / 1000)));
          });
        })
        .then(function (res) {
          busy(false);
          if (res.rc !== 0) {
            banner(T("web.l5535"), true);
          } else {
            toast(T("web.l5536"));
            banner('');
          }
          return refresh();
        })
        ['catch'](function (e) { busy(false); banner(T("web.l5537") + explain(e), true); renderDiag(); });
    }

    state.mixer = p.mixer;
    state.max = p.max;
    state.bits = p.bits;
    return hifi('set restart ' + (state.restart ? 1 : 0))
      .then(function () {
        return runBg('preset', key, function (ms) {
          busy(true, applyLabel(Math.floor(ms / 1000)));
        });
      })
      .then(function (res) {
        busy(false);
        if (res.rc !== 0) {
          banner(T("web.l5538") + res.rc + T("web.l5539"), true);
        } else {
          var plbl = p.labelKey ? T(p.labelKey) : key;
          toast(T("web.l5540") + plbl + '」· ' + fmtHz(p.max) + ' / ' + p.bits + 'bit');
          banner('');
        }
        return refresh();
      })
      ['catch'](function (e) { busy(false); banner(T("web.l5541") + explain(e), true); renderDiag(); });
  }

  /* deep verification: run the on-device four-layer probe and show it in the page */
  function runDoctor() {
    var out = $('doctorBox');
    busy(true, T("web.l5542"));
    if (out) renderTerminal(out, T("web.l5543") +
      T("web.l5544"), false);
    return hifi('doctor')
      .then(function (r) {
        busy(false);
        var txt = ((r.stdout || '') + (r.stderr || '')).trim();
        if (out) renderTerminal(out, txt || T("web.l5545"), true);
        toast(T("web.l5546"));
      })
      ['catch'](function (e) {
        busy(false);
        if (out) renderTerminal(out, T("web.l5547") + explain(e), false);
        banner(T("web.l5548") + explain(e), true);
        renderDiag();
      });
  }

  /* device adaptation info: the [8] half, kept in its own pane */
  function runAdapt() {
    var out = $('adaptBox');
    busy(true, T("web.l5549"));
    if (out) renderTerminal(out, T("web.l5550") +
      T("web.l5551"), false);
    return hifi('adapt')
      .then(function (r) {
        busy(false);
        var txt = ((r.stdout || '') + (r.stderr || '')).trim();
        if (out) renderTerminal(out, txt || T("web.l5552"), true);
        toast(T("web.l5553"));
      })
      ['catch'](function (e) {
        busy(false);
        if (out) renderTerminal(out, T("web.l5554") + explain(e), false);
        banner(T("web.l5555") + explain(e), true);
        renderDiag();
      });
  }

  function runSpeaker(tier) {
    busy(true, T("web.l5556"));
    return hifi('speaker ' + tier)
      .then(function (r) {
        busy(false);
        var txt = ((r.stdout || '') + (r.stderr || '')).trim();
        if (r.errno !== 0) {
          banner(T("web.l5557") + (tier === 'auto' ? T("web.l5558") : T("web.l5559")) + T("web.l5560") + (txt || 'unknown'), true);
        } else if (tier === 'loud') {
          toast(T("web.l5561"));
        } else {
          toast(tier === 'auto' ? T("web.l5562") : T("web.l5563"));
        }
        return refresh();
      })
      ['catch'](function (e) {
        busy(false);
        banner(T("web.l5564") + (tier === 'auto' ? T("web.l5565") : T("web.l5566")) + T("web.l5567") + explain(e), true);
        renderDiag();
      });
  }

  function paFailLine(txt) {
    var lines = String(txt || '').split('\n');
    for (var i = 0; i < lines.length; i++) {
      var l = lines[i];
      if (/不支持|未识别|被拒|写入失败|未开放调节|回读不符/.test(l) || /^\s*!!/.test(l)) {
        l = l.replace(/^\s*!!\s*/, '').trim();
        return l.length > 60 ? l.slice(0, 60) + '…' : l;
      }
    }
    return '';
  }

  function runPaGain(n) {
    if (n > 0) state.paLastNonZero = n;
    if (state.paConfirm !== n) {
      state.paConfirm = n;
      var lvl = n === 0 ? T("web.l5568")
                        : T("web.l5569") + n + 'dB';
      banner('⚠ ' + lvl + T("web.l5570") +
             T("web.l5571"), true);
      var host = $('pillPa');
      if (host) {
        Array.prototype.forEach.call(host.children, function (b) {
          var g = Number(b.dataset.g);
          b.className = 'pill' + ((state.paGain === null ? 0 : Number(state.paGain)) === g ? ' sel' : '') +
                        (g === n ? ' arm' : '');
        });
      }
      syncPaVisuals();
      return;
    }
    state.paConfirm = null;
    busy(true, T("web.l5572"));
    var tier = n === 0 ? 'gain reset' : 'gain ' + n;
    return hifi('pa ' + tier)
      .then(function (r) {
        busy(false);
        var txt = ((r.stdout || '') + (r.stderr || '')).trim();
        if (r.errno !== 0 || /不支持|未识别|被拒/.test(txt)) {
          banner(T("web.l5573") + (txt || 'unknown'), true);
          toast('⚠️ ' + (paFailLine(txt) ||
                 T("web.l5574")));
        } else if (n === 0) {
          toast(T("web.l5575"));
          banner(txt, false);
        } else {
          var dbm = txt.match(/≈\s*\+([0-9]+(?:\.[0-9]+)?)\s*dB/);
          var abs = dbm ? (T("web.l5576") + dbm[1] + 'dB') : '';
          toast(T("web.l5577") + n + T("web.l5578") + abs + T("web.l5579"));
          banner(txt, false);
        }
        return refresh();
      })
      ['catch'](function (e) {
        busy(false);
        banner(T("web.l5580") + explain(e), true);
        renderDiag();
      });
  }

  /* one-tap restore: lossless, reversible, settings are kept */
  function restoreFactory() {
    var msg = T("web.l5581") +
              T("web.l5582") +
              T("web.l5583") +
              T("web.l5584");
    if (!window.confirm(msg)) return;
    busy(true, T("web.l5585"));
    runBg('restore', '', function (ms) {
      busy(true, ms > 20000 ? T("web.l5586") + Math.floor(ms / 1000) + 's' : T("web.l5587"));
    }).then(function (res) {
      busy(false);
      if (res.rc !== 0) {
        banner(T("web.l5588") + res.rc + T("web.l5589"), true);
      } else {
        toast(T("web.l5590"));
        banner('');
      }
      return refresh();
    })['catch'](function (e) { busy(false); banner(T("web.l5591") + explain(e), true); renderDiag(); });
  }

  /* ---------------------------------------------------------------- events */
  document.addEventListener('click', function (ev) {
    /* Terminal section header click-to-collapse */
    var secHd = ev.target.closest ? ev.target.closest('.log-sec-hd') : null;
    if (secHd && secHd.parentNode && secHd.parentNode.classList.contains('log-sec')) {
      secHd.parentNode.classList.toggle('collapsed');
      return;
    }
    /* Copy & fold terminal buttons */
    var copyBtn = ev.target.closest ? ev.target.closest('.btn-copy') : null;
    if (copyBtn && copyBtn.dataset.copy) {
      copyTerminal(copyBtn.dataset.copy, copyBtn);
      return;
    }
    var foldBtn = ev.target.closest ? ev.target.closest('.btn-fold') : null;
    if (foldBtn && foldBtn.dataset.fold) {
      toggleFoldTerminal(foldBtn.dataset.fold, foldBtn);
      return;
    }

    /* 深度校验：点章节胶囊直接定位 */
    var chip = ev.target.closest ? ev.target.closest('.doc-chip') : null;
    if (chip && chip.dataset.sec) {
      jumpToDoctorSection('doctorBox', chip.dataset.sec);
      return;
    }

    var el = ev.target.closest ? ev.target.closest('.pill') : null;
    if (!el) return;
    var host = el.parentNode;
    if (!host) return;
    if (host.id === 'pillPreset') { applyPreset(el.dataset.p); return; }
    if (host.id === 'pillMax') state.max = Number(el.dataset.v);
    else if (host.id === 'pillMixer') state.mixer = Number(el.dataset.v);
    else if (host.id === 'pillHifi') state.hifi = el.dataset.h;
    else if (host.id === 'pillBits') { state.bits = Number(el.dataset.b); renderBits(); return; }
    else if (host.id === 'pillSpk') { state.spk = el.dataset.v === 'auto' ? 'auto' : Number(el.dataset.v); renderSpk(); return; }
    else if (host.id === 'pillSpkBits') { state.spkBits = Number(el.dataset.b); renderSpkBits(); return; }
    else if (host.id === 'pillSpkDsp') { state.spkDsp = Number(el.dataset.d); renderSpkDsp(); return; }
    else if (host.id === 'pillPa') { runPaGain(Number(el.dataset.g)); return; }
    else return;
    renderPills();
  });

  /* ---------------------------------------------------- 物理弹簧交互接入
   * 1) 按钮 / 胶囊：按下缩小，松手带速度弹回（ζ=1，不振荡）
   * 2) 页面：滚到顶/底继续拉时走橡皮筋，抬手带速度回弹
   * 两条都只在支持时启用，失败不影响原有功能。
   */
  (function initSpringUI() {
    var M = window.HiFiMotion;
    if (!M) return;

    function wirePress(root) {
      var els = root.querySelectorAll('.pill, .btn, .doc-chip, .switch');
      for (var i = 0; i < els.length; i++) {
        if (els[i].__spring) continue;
        els[i].__spring = true;
        M.attachPressSpring(els[i], { depth: 0.972, omega: 26 });
      }
    }
    wirePress(document);

    /* 胶囊是动态重建的（renderPills 等），重建后补挂一次 */
    var _renderPills = renderPills;
    renderPills = function () {
      _renderPills.apply(null, arguments);
      wirePress(document);
    };

    /* 页面橡皮筋：只在触屏上接管，桌面滚轮不受影响。
       必须 transform `.wrap` 而不是 `document.body`：给 body 加 transform 会让
       body 变成 `position: fixed` 的包含块，导致 `body::before` 自定义壁纸从
       100vh 拉伸到整页高度（下拉/上拉越界时壁纸突然放大，松手回弹恢复）。 */
    var detach = M.attachRubberBand(window, {
      axis: 'y',
      omega: 22,
      content: document.querySelector('.wrap') || document.body
    });
    window.__detachRubber = detach;
  })();

  $('btnRestart').addEventListener('click', function () {
    state.restart = !state.restart;
    renderPills();
  });
  $('btnApply').addEventListener('click', applySettings);
  $('btnReset').addEventListener('click', restoreFactory);
  $('btnRefresh').addEventListener('click', function () { refresh(); toast(T("web.l5592")); });
  $('btnDac').addEventListener('click', function () {
    busy(true);
    hifi('dac').then(function () { return refresh(); }).then(function () {
      busy(false);
      toast(T("web.l5593"));
    })['catch'](function (e) { busy(false); banner(T("web.l5594") + explain(e), true); renderDiag(); });
  });

  /* Smart PA Quick A/B Audition & Instant 0dB Safe Reset */
  var btnPaSafe = $('btnPaSafeReset');
  if (btnPaSafe) {
    btnPaSafe.addEventListener('click', function () {
      state.paConfirm = 0; /* bypass two-step wait on emergency reset */
      runPaGain(0);
    });
  }
  var btnPaAB = $('btnPaAB');
  if (btnPaAB) {
    btnPaAB.addEventListener('click', function () {
      var cur = state.paGain === null ? 0 : Number(state.paGain);
      if (cur > 0) {
        state.paLastNonZero = cur;
        state.paConfirm = 0; /* instant drop to 0dB reference for A/B listening */
        runPaGain(0);
      } else {
        var target = state.paLastNonZero || 1;
        runPaGain(target);
      }
    });
  }

  /* Real-loudness row: toggle / A-B / reset.  Each keeps its own state so a
     failed probe never blocks the PA tier above it. */
  var dbState = { path: 'none' };
  var btnDbToggle = $('btnDbToggle');
  if (btnDbToggle) {
    btnDbToggle.addEventListener('click', function () { dbToggle(dbState); });
  }
  var btnDbAB = $('btnDbAB');
  if (btnDbAB) {
    btnDbAB.addEventListener('click', function () {
      busy(true, T("web.l5595"));
      hifi('pa db ab').then(function (r) {
        busy(false);
        var txt = ((r.stdout || '') + (r.stderr || '')).trim();
        if (r.errno !== 0) banner('A/B：' + (txt || T("web.l5596")), true);
        else { toast(/已旁路/.test(txt) ? T("web.l5597") : T("web.l5598")); banner(''); }
        return refreshDb();
      })['catch'](function (e) { busy(false); banner('A/B：' + explain(e), true); });
    });
  }
  var btnDbReset = $('btnDbReset');
  if (btnDbReset) {
    btnDbReset.addEventListener('click', function () {
      if (!window.confirm(T("web.l5599") +
            T("web.l5600") +
            T("web.l5601"))) return;
      busy(true, T("web.l5602"));
      hifi('pa db reset').then(function (r) {
        busy(false);
        var txt = ((r.stdout || '') + (r.stderr || '')).trim();
        if (r.errno !== 0) banner(T("web.l5603") + (txt || T("web.l5604")), true);
        else { toast(T("web.l5605")); banner(''); }
        return refreshDb();
      })['catch'](function (e) { busy(false); banner(T("web.l5606") + explain(e), true); });
    });
  }

  /* force a full re-probe of the root bridge and of the module directory */
  var btnDiag = $('btnDiag');
  if (btnDiag) {
    btnDiag.addEventListener('click', function () {
      state.mod = null;
      state.form = null;
      negotiation = null;
      state.last = null;
      renderDiag();
      refresh();
      toast(T("web.l5607"));
    });
  }

  var btnDoctor = $('btnDoctor');
  if (btnDoctor) btnDoctor.addEventListener('click', runDoctor);
  var btnAdapt = $('btnAdapt');
  if (btnAdapt) btnAdapt.addEventListener('click', runAdapt);
  var btnSpkLoud = $('btnSpkLoud');
  if (btnSpkLoud) btnSpkLoud.addEventListener('click', function () { runSpeaker('loud'); });
  var btnSpkFlat = $('btnSpkFlat');
  if (btnSpkFlat) btnSpkFlat.addEventListener('click', function () { runSpeaker('flat'); });
  var btnSpkAuto = $('btnSpkAuto');
  if (btnSpkAuto) btnSpkAuto.addEventListener('click', function () { runSpeaker('auto'); });

  /* Language: load the saved choice, then paint the static DOM once. The
     dynamic renderers below run after it, so their text is already in the
     right language on first paint rather than flashing Chinese first. */
  var btnLang = $('btnLang');
  if (btnLang) {
    btnLang.addEventListener('click', function () {
      var next = (I18N.lang === 'zh') ? 'en' : 'zh';
      busy(true);
      setLang(next, true).then(function () {
        busy(false);
        toast(I18N.lang === 'en' ? 'Language: English' : '界面语言：中文');
      })['catch'](function () { busy(false); });
    });
  }

  renderPills();
  renderBits();
  renderSpk();
  renderSpkBits();
  renderSpkDsp();
  renderPa();
  bgInit();
  bgBind();
  renderDiag();
  /* initLang resolves before the first status read, so the panes that refresh()
     fills are built with the saved language already active. */
  initLang().then(function () { refresh(); }, function () { refresh(); });
})();