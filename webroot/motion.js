/* HiFi SRC Bypass · WebUI motion engine
 *
 * 目的：把交互从「固定时长的 CSS transition」换成 **物理弹簧**，
 * 与 iOS 的松手手感一致。
 *
 * 关键参数（按需求固定）：
 *   ζ (damping ratio) = 1   → 临界阻尼，绝不回弹振荡，只做单调收敛
 *   ω (natural freq)  = 由 UI 元素尺寸决定；越大的元素越慢
 *   松手速度 v0       → 由指针轨迹实时估计，抬手瞬间注入
 *   边界回弹          → 越界位移按 iOS 橡皮筋公式衰减，抬手用 v0 弹回
 *
 * 临界阻尼解析解（ζ=1）：
 *   x(t) = (x0 + (v0 + ω·x0)·t) · e^(−ω·t)
 * 位移与速度都可解析求值，不需要逐帧欧拉积分，低端机也不抖。
 */
(function () {
  'use strict';

  /* 渲染档位由 app.js 的 probeTier() 决定，它给 <html> 挂 low-end。
     这里只读那个类，不重复探测 —— 两处探测迟早会给出不一致的答案。 */
  var LOW_END = false;
  try {
    LOW_END = !!(document.documentElement &&
                 document.documentElement.classList.contains('low-end'));
  } catch (e) { LOW_END = false; }

  var now = (window.performance && performance.now)
    ? function () { return performance.now(); }
    : function () { return Date.now(); };

  var raf = window.requestAnimationFrame
    ? function (fn) { return requestAnimationFrame(fn); }
    : function (fn) { return setTimeout(function () { fn(now()); }, 16); };

  var caf = window.cancelAnimationFrame
    ? function (id) { cancelAnimationFrame(id); }
    : function (id) { clearTimeout(id); };

  /* ---------------------------------------------------------------- spring */
  /**
   * 临界阻尼弹簧的解析推进器。
   * @param {number} x0 起始位移
   * @param {number} v0 起始速度（px/s，正负号同位移方向）
   * @param {number} omega 自然角频率（rad/s），越大越快
   * @param {number} t 秒
   * @returns {number} 该时刻的位移
   */
  function springAt(x0, v0, omega, t) {
    if (omega <= 0) return 0;
    var e = Math.exp(-omega * t);
    return (x0 + (v0 + omega * x0) * t) * e;
  }

  /**
   * 估算弹簧从 x0/v0 收敛所需时间（秒）。
   * 判据用**相对**残差（起始位移的 0.15%），而不是绝对值：
   * 位移类是几十到几百 px，缩放类只有 0.03 量级，
   * 用同一个绝对阈值会让后者在第一帧就「收敛」，手感发硬。
   */
  function settleTime(x0, v0, omega) {
    var v = Math.abs(omega);
    if (v <= 0) return 0.3;
    var scale = Math.max(Math.abs(x0), 1e-6);
    var eps = Math.max(scale * 0.0015, 1e-4);
    var t = 0.02, step = 0.006;
    while (t < 2.5) {
      if (Math.abs(springAt(x0, v0, v, t)) < eps) return t;
      t += step;
    }
    return 1.2;
  }

  /** 同上，但给调用方一个「至少持续这么久」的下限，避免视觉上一闪而过 */
  function settleDuration(x0, v0, omega, minSec) {
    var d = settleTime(x0, v0, omega);
    var m = minSec == null ? 0.18 : minSec;
    return d < m ? m : d;
  }

  /**
   * 把一个数值从当前位置带着初速度弹回 0，每帧回调。
   * @returns {function} 取消函数
   */
  /**
   * 临界阻尼下，若初速度朝向目标且过大，会先冲过 0 再回来 —— 视觉上就是
   * 一次回弹，违背 ζ=1 的「只收敛不振荡」。
   * 临界阻尼的过零时刻 t = −x0/(v0+ω·x0)；要它 ≤ 0（永不过零），
   * 需 v0 与 x0 反号且 |v0| ≤ ω·|x0|。
   * 所以这里把朝目标的初速度钳到一个不会过冲的上限：
   * 留 0.92 的余量，既保留甩动感，又保证单调收敛。
   */
  function clampVelocityTo(x0, v0, omega) {
    if (!x0) return 0;
    var towardTarget = (x0 > 0) ? (v0 < 0) : (v0 > 0);
    if (!towardTarget) return v0;              /* 背离方向：保留，弹簧会先减速再拉回 */
    var limit = Math.abs(omega * x0) * 0.92;
    if (Math.abs(v0) <= limit) return v0;
    return (v0 > 0 ? 1 : -1) * limit;
  }

  function settle(opts) {
    var x0 = opts.from || 0;
    var omega = opts.omega || 18;
    var v0 = clampVelocityTo(x0, opts.velocity || 0, omega);
    var onFrame = opts.onFrame || function () {};
    var onDone = opts.onDone || function () {};
    var t0 = now();
    var id = 0;
    var total = settleDuration(x0, v0, omega, opts.minDuration);

    function tick() {
      var t = (now() - t0) / 1000;
      if (t >= total) {
        onFrame(0, 0);
        onDone();
        return;
      }
      var x = springAt(x0, v0, omega, t);
      /* 解析导数：v(t) = e^(−ωt)·[v0 − ω(v0 + ω·x0)·t] */
      var v = Math.exp(-omega * t) * (v0 - omega * (v0 + omega * x0) * t);
      onFrame(x, v);
      id = raf(tick);
    }
    id = raf(tick);

    return function cancel() { caf(id); };
  }

  /* ------------------------------------------------------- velocity tracker */
  /**
   * 从指针轨迹估松手速度（px/s）。取样最近 ~100ms，做加权平均，
   * 避免最后一帧抖动把速度算爆。
   */
  function VelocityTracker() {
    this.samples = [];
  }
  VelocityTracker.prototype.push = function (pos) {
    var t = now();
    this.samples.push({ p: pos, t: t });
    while (this.samples.length > 2 && t - this.samples[0].t > 120) {
      this.samples.shift();
    }
  };
  VelocityTracker.prototype.reset = function () {
    this.samples.length = 0;
  };
  /** @returns {number} px/s */
  VelocityTracker.prototype.velocity = function () {
    var s = this.samples;
    if (s.length < 2) return 0;
    var first = s[0], last = s[s.length - 1];
    var dp = last.p - first.p;
    var dt = (last.t - first.t) / 1000;
    /* 同一毫秒内的多个采样（高刷屏 / 合成事件）会让 dt 退化成 0。
       此时按 1 帧 ≈ 8ms 估算，避免把有效手势误判成「没动」，
       也避免除爆成 Infinity。 */
    if (dt < 0.008) dt = 0.008;
    var v = dp / dt;
    /* 上限收一下：手指甩飞时 iOS 也会 clamp，避免动画失真 */
    var MAX = 6000;
    if (v > MAX) v = MAX;
    if (v < -MAX) v = -MAX;
    return v;
  };

  /* ------------------------------------------------------------ rubber band */
  /**
   * iOS 橡皮筋阻尼：越界 d 像素时，实际只位移 f(d) 像素。
   * f(d) = (1 − 1/(d·c/dim + 1)) · dim
   * 手感：前段跟手，后段越来越拉不动。
   */
  function rubberBand(d, dim, c) {
    var k = c == null ? 0.55 : c;
    if (dim <= 0) return d * k;
    return (1 - 1 / ((d * k) / dim + 1)) * dim;
  }

  /* -------------------------------------------------------- scrollable host */
  /**
   * 给一个可滚动元素（或 window）装上「越界橡皮筋 + 松手回弹」。
   * 只在触屏手势里接管，桌面滚轮保持原生行为，避免抢走滚轮。
   */
  function attachRubberBand(el, opts) {
    opts = opts || {};
    var axis = opts.axis || 'y';
    var omega = opts.omega || 22;
    var isWin = el === window || el === document.documentElement;
    var host = opts.host || (isWin ? document.documentElement : el);
    var content = opts.content || (isWin ? document.body : (el.firstElementChild || el));

    var dragging = false;
    var startPos = 0;
    var baseOffset = 0;      /* 越界位移 */
    var cancelSettle = null;
    var vt = new VelocityTracker();
    var active = false;

    function scrollPos() {
      return isWin ? (window.scrollY || window.pageYOffset || 0) : el.scrollTop;
    }
    function maxScroll() {
      if (isWin) {
        return Math.max(0, (document.documentElement.scrollHeight || 0) - window.innerHeight);
      }
      return Math.max(0, el.scrollHeight - el.clientHeight);
    }
    function viewDim() {
      return isWin ? window.innerHeight : el.clientHeight;
    }
    function apply(offset) {
      if (!content) return;
      if (axis === 'y') content.style.transform = offset ? 'translate3d(0,' + offset.toFixed(2) + 'px,0)' : '';
      else content.style.transform = offset ? 'translate3d(' + offset.toFixed(2) + 'px,0,0)' : '';
    }
    function clearTransform() {
      if (!content) return;
      content.style.transform = '';
    }

    function onStart(e) {
      if (e.touches && e.touches.length !== 1) { active = false; return; }
      active = true;
      dragging = true;
      startPos = axis === 'y' ? (e.touches ? e.touches[0].clientY : e.clientY)
                             : (e.touches ? e.touches[0].clientX : e.clientX);
      baseOffset = 0;
      vt.reset();
      vt.push(0);
      if (cancelSettle) { cancelSettle(); cancelSettle = null; }
    }

    function onMove(e) {
      if (!active || !dragging) return;
      var pos = axis === 'y' ? (e.touches ? e.touches[0].clientY : e.clientY)
                            : (e.touches ? e.touches[0].clientX : e.clientX);
      var delta = pos - startPos;

      var sp = scrollPos();
      var mx = maxScroll();
      var atTop = sp <= 0;
      var atBottom = sp >= mx - 0.5;
      var over = 0;

      if (atTop && delta > 0) over = delta;            /* 下拉越界 */
      else if (atBottom && delta < 0) over = delta;    /* 上拉越界 */

      if (over !== 0) {
        /* 越界期间阻止原生滚动，改由我们画位移 */
        if (e.cancelable) e.preventDefault();
        baseOffset = rubberBand(over, viewDim(), 0.55) * (over > 0 ? 1 : 1);
        /* rubberBand 对负值也成立，但符号要保持 */
        baseOffset = (over > 0 ? 1 : -1) * rubberBand(Math.abs(over), viewDim(), 0.55);
        apply(baseOffset);
        vt.push(baseOffset);
      } else {
        baseOffset = 0;
        apply(0);
        vt.reset();
      }
    }

    function onEnd() {
      if (!active) return;
      active = false;
      if (!dragging) return;
      dragging = false;
      if (!baseOffset) { clearTransform(); return; }
      var v0 = vt.velocity();     /* px/s，方向与位移一致 */
      cancelSettle = settle({
        from: baseOffset,
        velocity: v0,
        omega: omega,
        onFrame: function (x) { apply(x); },
        onDone: function () { clearTransform(); cancelSettle = null; }
      });
    }

    host.addEventListener('touchstart', onStart, { passive: true });
    host.addEventListener('touchmove', onMove, { passive: false });
    host.addEventListener('touchend', onEnd, { passive: true });
    host.addEventListener('touchcancel', onEnd, { passive: true });

    return function detach() {
      host.removeEventListener('touchstart', onStart);
      host.removeEventListener('touchmove', onMove);
      host.removeEventListener('touchend', onEnd);
      host.removeEventListener('touchcancel', onEnd);
      if (cancelSettle) cancelSettle();
      clearTransform();
    };
  }

  /* --------------------------------------------------------- press feedback */
  /**
   * 按压 → 松手弹簧：按下缩小，松手带着「手指抬起的瞬时速度」弹回。
   * iOS 的按钮就是这个手感：轻点一下是干脆的小回弹，按住拖出去再松手会带一点速度感。
   */
  function attachPressSpring(el, opts) {
    opts = opts || {};
    var depth = opts.depth == null ? 0.972 : opts.depth;  /* 按到底的缩放 */
    var omega = opts.omega || 26;
    var pressed = false;
    var cancel = null;
    var vt = new VelocityTracker();
    var curScale = 1;

    function setScale(s) {
      curScale = s;
      var d = (1 - s) / (1 - depth || 1);   /* 0..1 按压深度 */
      el.style.transform = 'scale(' + s.toFixed(4) + ')';
      /* 按下越深，阴影越收，模拟离桌面更近。
         低端机跳过：每写一次 box-shadow 都要重新栅格化一层模糊阴影，
         而按压动画正好是每帧一次 —— 这是最容易被忽视的掉帧来源。
         缩放本身仍在合成层上，手感几乎无差别。 */
      if (opts.shadow && !LOW_END) el.style.boxShadow = '0 ' + (6 - 4 * d).toFixed(1) + 'px ' +
        (16 - 8 * d).toFixed(1) + 'px rgba(0,0,0,' + (0.30 - 0.16 * d).toFixed(3) + ')';
    }

    function down(e) {
      pressed = true;
      if (cancel) { cancel(); cancel = null; }
      vt.reset();
      vt.push(0);
      var t0 = now();
      var startScale = curScale;
      /* 按下也走弹簧，但用更硬的 ω，手感干脆 */
      var id = 0;
      function tick() {
        var t = (now() - t0) / 1000;
        var target = depth;
        var x = springAt(startScale - target, 0, omega * 1.6, t);
        var s = target + x;
        setScale(s);
        if (t < 0.35 && Math.abs(s - target) > 0.0008) id = raf(tick);
        else setScale(target);
      }
      id = raf(tick);
      cancel = function () { caf(id); };
    }

    function up() {
      if (!pressed) return;
      pressed = false;
      if (cancel) { cancel(); cancel = null; }
      var from = curScale - 1;          /* 负值：还在缩小状态 */
      var v0 = vt.velocity();           /* 松手速度，px/s → 缩放的近似速度 */
      /* 把位移速度折算成缩放速度：位移 ≈ (1−s)·半径，取半径 ~ 24px 估 */
      var sv = v0 / 24;
      cancel = settle({
        from: from,
        velocity: sv,
        omega: omega,
        minDuration: 0.22,
        onFrame: function (x) { setScale(1 + x); },
        onDone: function () { setScale(1); cancel = null; }
      });
    }

    function track(e) {
      if (!pressed) return;
      var y = e.touches ? e.touches[0].clientY : e.clientY;
      var x = e.touches ? e.touches[0].clientX : e.clientX;
      vt.push((x + y) * 0.5);
    }

    el.addEventListener('pointerdown', function (e) {
      if (e.pointerType === 'mouse' && e.button !== 0) return;
      down(e);
    });
    el.addEventListener('pointermove', track, { passive: true });
    el.addEventListener('pointerup', up);
    el.addEventListener('pointercancel', up);
    el.addEventListener('pointerleave', up);
    /* 触屏兜底（部分老旧 WebView 不给 pointer 事件） */
    el.addEventListener('touchstart', function (e) { track(e); }, { passive: true });
    el.addEventListener('touchend', up, { passive: true });

    return function detach() { setScale(1); };
  }

  /* ---------------------------------------------------------------- exports */
  window.HiFiMotion = {
    springAt: springAt,
    settle: settle,
    settleTime: settleTime,
    settleDuration: settleDuration,
    VelocityTracker: VelocityTracker,
    rubberBand: rubberBand,
    attachRubberBand: attachRubberBand,
    attachPressSpring: attachPressSpring,
    /** 弹簧驱动的一次性补间：把 offset 从 0 推进到目标，带初始速度 */
    tween: function (opts) {
      var from = opts.from || 0;
      var to = opts.to || 0;
      var omega = opts.omega || 20;
      var v0 = clampVelocityTo(to - from, opts.velocity || 0, omega);
      var onFrame = opts.onFrame || function () {};
      var onDone = opts.onDone || function () {};
      var d = to - from;
      var t0 = now();
      var total = settleDuration(d, v0, omega, opts.minDuration);
      var id = 0;
      function tick() {
        var t = (now() - t0) / 1000;
        if (t >= total) { onFrame(to); onDone(); return; }
        var x = springAt(d, v0, omega, t);
        onFrame(from + x);
        id = raf(tick);
      }
      id = raf(tick);
      return function () { caf(id); };
    }
  };
})();
