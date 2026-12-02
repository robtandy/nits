(() => {
  if (window.__NITS_OVERLAY_MOUNTED__) return;
  window.__NITS_OVERLAY_MOUNTED__ = true;

  const SVG_NS = 'http://www.w3.org/2000/svg';
  const AUDIO_MIMES = [
    'audio/webm;codecs=opus',
    'audio/webm',
    'audio/mp4',
    'audio/ogg;codecs=opus',
  ];

  // ---------- Utilities ----------

  function clamp(value, min, max) {
    return Math.min(Math.max(value, min), max);
  }

  function nextFrame() {
    return new Promise((resolve) => requestAnimationFrame(() => resolve()));
  }

  function formatSeconds(sec) {
    const total = Math.max(0, Math.floor(sec));
    const m = Math.floor(total / 60);
    const s = total % 60;
    return `${m}:${String(s).padStart(2, '0')}`;
  }

  function isEditableEvent(event) {
    const path = typeof event.composedPath === 'function' ? event.composedPath() : [event.target];
    for (const node of path) {
      if (!node || node.nodeType !== 1) continue;
      const tag = node.tagName;
      if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT') return true;
      if (node.isContentEditable) return true;
    }
    return false;
  }

  function pathFor(points) {
    return points
      .map((p, i) => `${i === 0 ? 'M' : 'L'}${p.x.toFixed(1)} ${p.y.toFixed(1)}`)
      .join(' ');
  }

  function badgeAnchor(region) {
    // Anchor numbered pill near the top-most point (or first point) of the lasso
    let best = region.points[0];
    for (const p of region.points) {
      if (p.y < best.y || (p.y === best.y && p.x < best.x)) {
        best = p;
      }
    }
    return {
      x: clamp(best.x, 16, Math.max(16, window.innerWidth - 16)),
      y: clamp(best.y, 16, Math.max(16, window.innerHeight - 16)),
    };
  }

  // ---------- Audio: MediaRecorder -> 16 kHz mono 16-bit PCM WAV ----------

  function preferredAudioMime() {
    if (typeof MediaRecorder === 'undefined' || !MediaRecorder.isTypeSupported) return '';
    return AUDIO_MIMES.find((type) => MediaRecorder.isTypeSupported(type)) || '';
  }

  function encodeWav16BitMono(samples, sampleRate) {
    const numSamples = samples.length;
    const buffer = new ArrayBuffer(44 + numSamples * 2);
    const view = new DataView(buffer);

    function writeStr(offset, str) {
      for (let i = 0; i < str.length; i += 1) {
        view.setUint8(offset + i, str.charCodeAt(i));
      }
    }

    writeStr(0, 'RIFF');
    view.setUint32(4, 36 + numSamples * 2, true);
    writeStr(8, 'WAVE');
    writeStr(12, 'fmt ');
    view.setUint32(16, 16, true); // PCM fmt chunk size
    view.setUint16(20, 1, true); // AudioFormat = PCM
    view.setUint16(22, 1, true); // NumChannels = 1
    view.setUint32(24, sampleRate, true);
    view.setUint32(28, sampleRate * 2, true); // ByteRate
    view.setUint16(32, 2, true); // BlockAlign
    view.setUint16(34, 16, true); // BitsPerSample
    writeStr(36, 'data');
    view.setUint32(40, numSamples * 2, true);

    let offset = 44;
    for (let i = 0; i < numSamples; i += 1) {
      const s = Math.max(-1, Math.min(1, samples[i]));
      view.setInt16(offset, s < 0 ? s * 0x8000 : s * 0x7fff, true);
      offset += 2;
    }

    return new Blob([buffer], { type: 'audio/wav' });
  }

  async function convertBlobToWav16k(blob) {
    const AudioCtx = window.AudioContext || window.webkitAudioContext;
    const OfflineCtx = window.OfflineAudioContext || window.webkitOfflineAudioContext;
    if (!AudioCtx || !OfflineCtx) {
      return { blob, mime: blob.type || 'audio/webm', durationSec: 0 };
    }
    const ctx = new AudioCtx();
    try {
      const arrayBuffer = await blob.arrayBuffer();
      const decoded = await ctx.decodeAudioData(arrayBuffer.slice(0));
      const targetRate = 16000;
      const frameCount = Math.max(1, Math.ceil(decoded.duration * targetRate));
      const offline = new OfflineCtx(1, frameCount, targetRate);
      const source = offline.createBufferSource();
      source.buffer = decoded;
      source.connect(offline.destination);
      source.start(0);
      const rendered = await offline.startRendering();
      const wavBlob = encodeWav16BitMono(rendered.getChannelData(0), targetRate);
      return { blob: wavBlob, mime: 'audio/wav', durationSec: decoded.duration };
    } catch {
      return { blob, mime: blob.type || 'audio/webm', durationSec: 0 };
    } finally {
      ctx.close().catch(() => {});
    }
  }

  // ---------- DOM Context Sampling for Coding Agents ----------

  function describeElement(el) {
    const tag = el.tagName.toLowerCase();
    const id = el.id ? `#${el.id}` : '';
    let classes = [];
    if (typeof el.className === 'string' && el.className.trim()) {
      classes = el.className.trim().split(/\s+/).slice(0, 4);
    } else if (el.classList && el.classList.length) {
      classes = Array.from(el.classList).slice(0, 4);
    }
    const classPart = classes.map((c) => `.${c}`).join('');
    let selector = `${tag}${id}${classPart}`;
    if (!id && el.parentElement && el.parentElement.tagName) {
      const p = el.parentElement;
      const pTag = p.tagName.toLowerCase();
      if (pTag !== 'html' && pTag !== 'body') {
        const pId = p.id ? `#${p.id}` : '';
        const pCls = p.classList && p.classList.length ? `.${p.classList[0]}` : '';
        selector = `${pTag}${pId}${pCls} > ${selector}`;
      }
    }
    const rawText = (el.innerText || el.textContent || el.getAttribute('aria-label') || el.getAttribute('alt') || '').replace(/\s+/g, ' ').trim();
    const text = rawText.length > 120 ? `${rawText.slice(0, 117)}...` : rawText;
    const rect = el.getBoundingClientRect();
    return {
      selector,
      tag,
      id: el.id || null,
      classes,
      text,
      rect: {
        x: Math.round(rect.x),
        y: Math.round(rect.y),
        width: Math.round(rect.width),
        height: Math.round(rect.height),
      },
    };
  }

  function sampleDomElements(region) {
    const { minX, minY, maxX, maxY } = region;
    const samplePoints = [
      { x: (minX + maxX) / 2, y: (minY + maxY) / 2 },
    ];
    for (const fx of [0.2, 0.5, 0.8]) {
      for (const fy of [0.2, 0.5, 0.8]) {
        samplePoints.push({
          x: minX + (maxX - minX) * fx,
          y: minY + (maxY - minY) * fy,
        });
      }
    }
    const step = Math.max(1, Math.floor(region.points.length / 6));
    for (let i = 0; i < region.points.length; i += step) {
      samplePoints.push(region.points[i]);
    }

    const seen = new Set();
    const results = [];
    for (const pt of samplePoints) {
      const x = clamp(pt.x, 0, Math.max(0, window.innerWidth - 1));
      const y = clamp(pt.y, 0, Math.max(0, window.innerHeight - 1));
      const stack = document.elementsFromPoint(x, y);
      for (const el of stack) {
        if (!el || el.id === '__nits_root__' || el.closest('#__nits_root__')) continue;
        const tag = el.tagName.toLowerCase();
        if (tag === 'html' || tag === 'body') continue;
        if (seen.has(el)) continue;
        seen.add(el);
        results.push(describeElement(el));
        break; // Take the top-most real element at each sample point
      }
      if (results.length >= 6) break;
    }
    return results;
  }

  // ---------- Screenshot Capture (vendored html2canvas) ----------

  let html2canvasPromise = null;
  function ensureHtml2Canvas() {
    if (typeof window.html2canvas === 'function') return Promise.resolve(window.html2canvas);
    if (!html2canvasPromise) {
      html2canvasPromise = new Promise((resolve, reject) => {
        const script = document.createElement('script');
        script.src = '/__nits__/html2canvas.min.js';
        script.onload = () => {
          if (typeof window.html2canvas === 'function') resolve(window.html2canvas);
          else reject(new Error('html2canvas loaded without global export.'));
        };
        script.onerror = () => reject(new Error('Could not load html2canvas.'));
        document.head.appendChild(script);
      });
    }
    return html2canvasPromise;
  }

  function fallbackCanvas() {
    const canvas = document.createElement('canvas');
    const scale = Math.min(2, Math.max(1, window.devicePixelRatio || 1));
    canvas.width = Math.round(window.innerWidth * scale);
    canvas.height = Math.round(window.innerHeight * scale);
    const ctx = canvas.getContext('2d');
    if (ctx) {
      ctx.scale(scale, scale);
      ctx.fillStyle = '#111827';
      ctx.fillRect(0, 0, window.innerWidth, window.innerHeight);
      ctx.fillStyle = '#e5e7eb';
      ctx.font = '16px system-ui, sans-serif';
      ctx.fillText('Screenshot unavailable (html2canvas fallback)', 24, 44);
    }
    return canvas;
  }

  function drawRegionsOnCanvas(canvas, regions) {
    const ctx = canvas.getContext('2d');
    if (!ctx || !regions.length) return;
    const scaleX = canvas.width / window.innerWidth;
    const scaleY = canvas.height / window.innerHeight;
    ctx.save();
    ctx.scale(scaleX, scaleY);
    ctx.lineCap = 'round';
    ctx.lineJoin = 'round';

    regions.forEach((region, idx) => {
      const number = idx + 1;
      ctx.beginPath();
      region.points.forEach((pt, i) => {
        if (i === 0) ctx.moveTo(pt.x, pt.y);
        else ctx.lineTo(pt.x, pt.y);
      });
      ctx.strokeStyle = 'rgba(255, 55, 72, 0.28)';
      ctx.lineWidth = 18;
      ctx.stroke();

      ctx.strokeStyle = '#ff4054';
      ctx.lineWidth = 2.5;
      ctx.stroke();

      const anchor = badgeAnchor(region);
      ctx.beginPath();
      ctx.arc(anchor.x, anchor.y, 12, 0, Math.PI * 2);
      ctx.fillStyle = '#ff4054';
      ctx.fill();
      ctx.lineWidth = 2;
      ctx.strokeStyle = '#ffffff';
      ctx.stroke();

      ctx.fillStyle = '#ffffff';
      ctx.font = '700 12px -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif';
      ctx.textAlign = 'center';
      ctx.textBaseline = 'middle';
      ctx.fillText(String(number), anchor.x, anchor.y + 0.5);
    });

    ctx.restore();
  }

  // ---------- Styles ----------

  const STYLES = `
    :host {
      all: initial;
      position: fixed;
      inset: 0;
      z-index: 2147483647;
      pointer-events: none;
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif;
      color: #f4f4f6;
      -webkit-font-smoothing: antialiased;
    }
    * { box-sizing: border-box; }
    .hidden { display: none !important; }

    .nits-intro {
      position: fixed;
      right: 16px;
      bottom: 16px;
      padding: 8px 12px;
      border-radius: 8px;
      border: 1px solid rgba(255, 255, 255, 0.14);
      background: rgba(17, 19, 24, 0.9);
      color: #e4e6eb;
      font-size: 12px;
      line-height: 1.3;
      box-shadow: 0 8px 24px rgba(0, 0, 0, 0.28);
      pointer-events: none;
      opacity: 1;
      transition: opacity 0.4s ease;
    }
    .nits-intro kbd {
      display: inline-block;
      padding: 1px 6px;
      margin: 0 2px;
      border-radius: 4px;
      border: 1px solid rgba(255, 255, 255, 0.22);
      background: rgba(255, 255, 255, 0.1);
      font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
      font-size: 11px;
      font-weight: 700;
      color: #fff;
    }
    .nits-intro.fade { opacity: 0; }

    .nits-overlay {
      position: fixed;
      inset: 0;
      pointer-events: none;
    }
    .nits-shade {
      position: fixed;
      inset: 0;
      background: rgba(10, 12, 18, 0.12);
      pointer-events: none;
    }
    .nits-svg {
      position: fixed;
      inset: 0;
      width: 100%;
      height: 100%;
      pointer-events: auto;
      touch-action: none;
      cursor: crosshair;
    }
    .nits-badge { cursor: pointer; }
    .nits-badge:hover circle.badge-bg { fill: #e11d48; }

    .nits-topbar {
      position: fixed;
      top: 12px;
      left: 12px;
      right: 12px;
      z-index: 4;
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 10px;
      pointer-events: none;
    }
    .nits-bar-group {
      display: flex;
      align-items: center;
      gap: 8px;
      pointer-events: auto;
    }
    .nits-pill {
      display: inline-flex;
      align-items: center;
      gap: 7px;
      height: 34px;
      padding: 0 12px;
      border-radius: 999px;
      border: 1px solid rgba(255, 64, 84, 0.45);
      background: rgba(18, 19, 26, 0.92);
      backdrop-filter: blur(8px);
      color: #ffd5db;
      font-size: 12px;
      font-weight: 700;
      letter-spacing: 0.4px;
      box-shadow: 0 4px 16px rgba(0, 0, 0, 0.28);
    }
    .nits-dot {
      width: 8px;
      height: 8px;
      border-radius: 50%;
      background: #ff4054;
      box-shadow: 0 0 8px rgba(255, 64, 84, 0.8);
    }
    .nits-status-pill {
      display: inline-flex;
      align-items: center;
      height: 34px;
      padding: 0 11px;
      border-radius: 999px;
      border: 1px solid rgba(255, 255, 255, 0.14);
      background: rgba(18, 19, 26, 0.88);
      backdrop-filter: blur(8px);
      color: #c5cad6;
      font-size: 12px;
      font-weight: 500;
      box-shadow: 0 4px 16px rgba(0, 0, 0, 0.22);
    }
    .nits-btn {
      display: inline-flex;
      align-items: center;
      justify-content: center;
      gap: 6px;
      height: 34px;
      padding: 0 12px;
      border-radius: 8px;
      border: 1px solid rgba(255, 255, 255, 0.18);
      background: rgba(20, 22, 30, 0.92);
      backdrop-filter: blur(8px);
      color: #f4f4f6;
      font-size: 12px;
      font-weight: 600;
      cursor: pointer;
      box-shadow: 0 4px 14px rgba(0, 0, 0, 0.24);
      transition: background 0.12s ease, border-color 0.12s ease, transform 0.08s ease;
    }
    .nits-btn:hover:not(:disabled) {
      background: rgba(36, 40, 54, 0.96);
      border-color: rgba(255, 255, 255, 0.34);
    }
    .nits-btn:disabled { opacity: 0.45; cursor: not-allowed; }
    .nits-btn.has-note {
      border-color: rgba(52, 211, 153, 0.6);
      color: #a7f3d0;
    }
    .nits-btn.danger {
      border-color: rgba(255, 64, 84, 0.45);
      color: #ff9eaa;
    }
    .nits-btn.primary {
      border-color: #f59e0b;
      background: #f59e0b;
      color: #141218;
      font-weight: 700;
    }
    .nits-btn.primary:hover:not(:disabled) {
      background: #fbbf24;
      border-color: #fbbf24;
    }
    .nits-btn.recording {
      border-color: #ff4054;
      background: #ff4054;
      color: #fff;
      animation: nitsPulse 1.2s ease-in-out infinite;
    }
    @keyframes nitsPulse {
      0%, 100% { box-shadow: 0 0 0 0 rgba(255, 64, 84, 0.65); }
      50% { box-shadow: 0 0 0 8px rgba(255, 64, 84, 0); }
    }

    .nits-hint {
      position: fixed;
      top: 56px;
      left: 50%;
      transform: translateX(-50%);
      z-index: 4;
      max-width: calc(100vw - 24px);
      padding: 6px 12px;
      border-radius: 999px;
      background: rgba(16, 18, 24, 0.8);
      color: #d6dbe6;
      font-size: 12px;
      white-space: nowrap;
      overflow: hidden;
      text-overflow: ellipsis;
      pointer-events: none;
    }

    .nits-popover {
      position: fixed;
      z-index: 6;
      display: flex;
      align-items: center;
      gap: 6px;
      padding: 5px;
      border-radius: 10px;
      border: 1px solid rgba(255, 64, 84, 0.55);
      background: rgba(18, 19, 26, 0.96);
      box-shadow: 0 8px 24px rgba(0, 0, 0, 0.4);
      pointer-events: auto;
    }
    .nits-popover .nits-btn {
      height: 30px;
      padding: 0 10px;
      font-size: 12px;
      box-shadow: none;
    }

    .nits-submit {
      position: fixed;
      z-index: 7;
      transform: translate(-50%, -50%);
      height: 44px;
      padding: 0 18px;
      border-radius: 999px;
      border: 2px solid #fcd34d;
      background: #f59e0b;
      color: #141218;
      font-size: 13px;
      font-weight: 800;
      letter-spacing: 0.4px;
      white-space: nowrap;
      box-shadow: 0 10px 28px rgba(0, 0, 0, 0.36);
      cursor: grab;
      touch-action: none;
      pointer-events: auto;
      user-select: none;
    }
    .nits-submit:active { cursor: grabbing; }
    .nits-submit:disabled { opacity: 0.75; cursor: wait; }

    .nits-toast {
      position: fixed;
      top: 94px;
      left: 50%;
      transform: translateX(-50%);
      z-index: 12;
      max-width: min(560px, calc(100vw - 24px));
      padding: 10px 14px;
      border-radius: 10px;
      border: 1px solid rgba(52, 211, 153, 0.55);
      background: rgba(14, 34, 24, 0.96);
      color: #d1fae5;
      font-size: 13px;
      line-height: 1.35;
      text-align: center;
      box-shadow: 0 10px 28px rgba(0, 0, 0, 0.38);
      pointer-events: none;
    }
    .nits-toast.error {
      border-color: rgba(255, 64, 84, 0.65);
      background: rgba(46, 15, 22, 0.96);
      color: #ffd0d7;
    }

    .nits-backdrop {
      position: fixed;
      inset: 0;
      z-index: 10;
      display: grid;
      place-items: center;
      padding: 18px;
      background: rgba(8, 10, 16, 0.58);
      backdrop-filter: blur(3px);
      pointer-events: auto;
    }
    .nits-modal {
      width: min(460px, 100%);
      max-height: calc(100dvh - 36px);
      overflow-y: auto;
      padding: 18px;
      border-radius: 14px;
      border: 1px solid rgba(255, 255, 255, 0.16);
      background: #151720;
      box-shadow: 0 20px 50px rgba(0, 0, 0, 0.55);
    }
    .nits-modal-head {
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 12px;
      margin-bottom: 14px;
    }
    .nits-modal-title {
      font-size: 15px;
      font-weight: 700;
      color: #fff;
    }
    .nits-modal-sub {
      font-size: 12px;
      color: #9ca3af;
      margin-top: 2px;
    }
    .nits-close-x {
      width: 30px;
      height: 30px;
      border-radius: 8px;
      border: 1px solid rgba(255, 255, 255, 0.16);
      background: rgba(255, 255, 255, 0.06);
      color: #e5e7eb;
      font-size: 18px;
      line-height: 1;
      cursor: pointer;
    }
    .nits-close-x:hover:not(:disabled) { background: rgba(255, 255, 255, 0.14); }
    .nits-section-label {
      font-size: 11px;
      font-weight: 700;
      letter-spacing: 0.6px;
      text-transform: uppercase;
      color: #9ca3af;
      margin: 12px 0 6px;
    }
    .nits-voice-row {
      display: flex;
      align-items: center;
      flex-wrap: wrap;
      gap: 8px;
    }
    .nits-audio {
      display: block;
      width: 100%;
      height: 38px;
      margin-top: 10px;
    }
    .nits-rec-status {
      font-size: 12px;
      color: #ff7b8a;
      font-weight: 600;
      font-variant-numeric: tabular-nums;
    }
    .nits-modal-error {
      margin-top: 8px;
      padding: 8px 10px;
      border-radius: 8px;
      background: rgba(255, 64, 84, 0.14);
      border: 1px solid rgba(255, 64, 84, 0.4);
      color: #ffb8c1;
      font-size: 12px;
    }
    .nits-textarea {
      width: 100%;
      min-height: 82px;
      padding: 10px 12px;
      border-radius: 8px;
      border: 1px solid rgba(255, 255, 255, 0.16);
      background: #0e1017;
      color: #f4f4f6;
      font-family: inherit;
      font-size: 13px;
      line-height: 1.45;
      resize: vertical;
      outline: none;
    }
    .nits-textarea:focus {
      border-color: #f59e0b;
    }
    .nits-modal-foot {
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 8px;
      margin-top: 14px;
    }
    .nits-shortcut-hint {
      font-size: 11px;
      color: #7c8496;
    }
  `;

  // ---------- State ----------

  let regionSeq = 0;
  const state = {
    open: false,
    regions: [], // { id, points, minX, minY, maxX, maxY, textNote, audio: { blob, url, mime, durationSec } | null }
    draft: null,
    selectedId: null,
    modalTarget: null, // null | 'overall' | regionId
    overall: { textNote: '', audio: null },
    recording: false,
    recordingStartedAt: 0,
    recordingError: null,
    submitting: false,
    toast: null, // { message, isError }
    buttonPos: { x: window.innerWidth / 2, y: window.innerHeight - 54 },
    health: null,
  };

  let recorder = null;
  let mediaStream = null;
  let audioChunks = [];
  let recordingTimerId = null;
  let stopPromiseResolve = null;
  let toastTimerId = null;
  let dragState = null;
  let savedBodyOverflow = null;

  // ---------- Mount Shadow DOM ----------

  const host = document.createElement('div');
  host.id = '__nits_root__';
  host.setAttribute('data-html2canvas-ignore', 'true');
  const shadow = host.attachShadow({ mode: 'open' });

  const styleEl = document.createElement('style');
  styleEl.textContent = STYLES;
  shadow.appendChild(styleEl);

  const introEl = document.createElement('div');
  introEl.className = 'nits-intro';
  introEl.innerHTML = 'nits active · press <kbd>-</kbd> to annotate';
  shadow.appendChild(introEl);

  const overlayEl = document.createElement('div');
  overlayEl.className = 'nits-overlay hidden';
  overlayEl.innerHTML = `
    <div class="nits-shade"></div>
    <svg class="nits-svg" preserveAspectRatio="none"></svg>
    <div class="nits-topbar">
      <div class="nits-bar-group">
        <div class="nits-pill"><span class="nits-dot"></span><span>NITS · DEBUG MODE</span></div>
        <div class="nits-status-pill" id="nits-status-pill">Ready</div>
      </div>
      <div class="nits-bar-group">
        <button type="button" class="nits-btn" id="nits-overall-btn">Overall Note</button>
        <button type="button" class="nits-btn danger" id="nits-clear-btn">Clear</button>
        <button type="button" class="nits-btn" id="nits-close-btn">Hide (-)</button>
      </div>
    </div>
    <div class="nits-hint">Draw to lasso · Click a lasso or number badge to record voice or type a note · Drag Submit anywhere</div>
    <div class="nits-popover hidden" id="nits-popover">
      <button type="button" class="nits-btn primary" id="nits-pop-note">Voice / Text Note</button>
      <button type="button" class="nits-btn danger" id="nits-pop-delete">Delete</button>
    </div>
    <button type="button" class="nits-submit" id="nits-submit-btn">SUBMIT ISSUE</button>
    <div class="nits-backdrop hidden" id="nits-backdrop">
      <div class="nits-modal" id="nits-modal">
        <div class="nits-modal-head">
          <div>
            <div class="nits-modal-title" id="nits-modal-title">Note</div>
            <div class="nits-modal-sub" id="nits-modal-sub">Record a voice note (transcribed locally) and/or type text.</div>
          </div>
          <button type="button" class="nits-close-x" id="nits-modal-close" aria-label="Close">×</button>
        </div>
        <div class="nits-section-label">Voice Note</div>
        <div class="nits-voice-row">
          <button type="button" class="nits-btn primary" id="nits-rec-btn">● Record</button>
          <button type="button" class="nits-btn danger hidden" id="nits-del-audio-btn">Delete Audio</button>
          <span class="nits-rec-status hidden" id="nits-rec-status">● 0:00</span>
        </div>
        <audio class="nits-audio hidden" id="nits-audio-player" controls></audio>
        <div class="nits-modal-error hidden" id="nits-modal-error"></div>
        <div class="nits-section-label">Typed Note (Optional)</div>
        <textarea class="nits-textarea" id="nits-textarea" placeholder="Type any extra details, selectors, or exact wording..."></textarea>
        <div class="nits-modal-foot">
          <span class="nits-shortcut-hint">Cmd/Ctrl+Enter to finish</span>
          <button type="button" class="nits-btn primary" id="nits-modal-done">Done</button>
        </div>
      </div>
    </div>
  `;
  shadow.appendChild(overlayEl);

  const toastEl = document.createElement('div');
  toastEl.className = 'nits-toast hidden';
  shadow.appendChild(toastEl);

  document.documentElement.appendChild(host);

  setTimeout(() => introEl.classList.add('fade'), 2600);
  setTimeout(() => introEl.remove(), 3100);

  // Refs inside Shadow DOM
  const svgEl = shadow.querySelector('.nits-svg');
  const statusPillEl = shadow.getElementById('nits-status-pill');
  const overallBtn = shadow.getElementById('nits-overall-btn');
  const clearBtn = shadow.getElementById('nits-clear-btn');
  const closeBtn = shadow.getElementById('nits-close-btn');
  const popoverEl = shadow.getElementById('nits-popover');
  const popNoteBtn = shadow.getElementById('nits-pop-note');
  const popDeleteBtn = shadow.getElementById('nits-pop-delete');
  const submitBtn = shadow.getElementById('nits-submit-btn');
  const backdropEl = shadow.getElementById('nits-backdrop');
  const modalTitleEl = shadow.getElementById('nits-modal-title');
  const modalCloseBtn = shadow.getElementById('nits-modal-close');
  const recBtn = shadow.getElementById('nits-rec-btn');
  const delAudioBtn = shadow.getElementById('nits-del-audio-btn');
  const recStatusEl = shadow.getElementById('nits-rec-status');
  const audioPlayerEl = shadow.getElementById('nits-audio-player');
  const modalErrorEl = shadow.getElementById('nits-modal-error');
  const textareaEl = shadow.getElementById('nits-textarea');
  const modalDoneBtn = shadow.getElementById('nits-modal-done');

  // ---------- Health Polling ----------

  async function refreshHealth() {
    try {
      const res = await fetch('/__nits__/health');
      if (res.ok) {
        state.health = await res.json();
        renderStatusPill();
      }
    } catch {
      // ignore transient errors
    }
  }

  refreshHealth();

  // ---------- Toast ----------

  function showToast(message, isError = false, durationMs = 3000) {
    if (toastTimerId) clearTimeout(toastTimerId);
    state.toast = { message, isError };
    toastEl.textContent = message;
    toastEl.className = isError ? 'nits-toast error' : 'nits-toast';
    if (durationMs > 0) {
      toastTimerId = setTimeout(() => {
        state.toast = null;
        toastEl.classList.add('hidden');
      }, durationMs);
    }
  }

  function hideToast() {
    if (toastTimerId) clearTimeout(toastTimerId);
    state.toast = null;
    toastEl.classList.add('hidden');
  }

  // ---------- Modal Target Helpers ----------

  function getActiveNoteTarget() {
    if (state.modalTarget === 'overall') return state.overall;
    if (!state.modalTarget) return null;
    return state.regions.find((r) => r.id === state.modalTarget) || null;
  }

  function getRegionIndex(id) {
    return state.regions.findIndex((r) => r.id === id);
  }

  // ---------- Recording ----------

  function cleanupRecorderStreams() {
    if (recordingTimerId) {
      clearInterval(recordingTimerId);
      recordingTimerId = null;
    }
    if (mediaStream) {
      mediaStream.getTracks().forEach((t) => t.stop());
      mediaStream = null;
    }
    recorder = null;
    state.recording = false;
  }

  async function startRecording() {
    const target = getActiveNoteTarget();
    if (!target || state.recording) return;
    state.recordingError = null;
    renderModal();

    try {
      if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia || typeof MediaRecorder === 'undefined') {
        throw new Error('Microphone recording is not supported in this browser context.');
      }
      const stream = await navigator.mediaDevices.getUserMedia({ audio: true });
      mediaStream = stream;
      const mime = preferredAudioMime();
      const rec = new MediaRecorder(stream, mime ? { mimeType: mime } : undefined);
      const capturedTarget = state.modalTarget;
      audioChunks = [];

      rec.ondataavailable = (ev) => {
        if (ev.data && ev.data.size > 0) audioChunks.push(ev.data);
      };

      rec.onstop = async () => {
        const rawBlob = new Blob(audioChunks, { type: rec.mimeType || mime || 'audio/webm' });
        audioChunks = [];
        cleanupRecorderStreams();

        if (rawBlob.size > 0) {
          const converted = await convertBlobToWav16k(rawBlob);
          const dest = capturedTarget === 'overall'
            ? state.overall
            : state.regions.find((r) => r.id === capturedTarget);
          if (dest) {
            if (dest.audio && dest.audio.url) URL.revokeObjectURL(dest.audio.url);
            dest.audio = {
              blob: converted.blob,
              url: URL.createObjectURL(converted.blob),
              mime: converted.mime,
              durationSec: converted.durationSec,
            };
          }
        }
        render();
        if (stopPromiseResolve) {
          const resolve = stopPromiseResolve;
          stopPromiseResolve = null;
          resolve();
        }
      };

      rec.start();
      recorder = rec;
      state.recording = true;
      state.recordingStartedAt = Date.now();
      recordingTimerId = setInterval(() => {
        if (state.recording) {
          recStatusEl.textContent = `● Recording ${formatSeconds((Date.now() - state.recordingStartedAt) / 1000)}`;
        }
      }, 200);
      renderModal();
    } catch (err) {
      state.recordingError = err instanceof Error ? err.message : 'Could not access microphone.';
      cleanupRecorderStreams();
      renderModal();
    }
  }

  function stopRecording(discard = false) {
    if (!recorder || recorder.state === 'inactive') {
      cleanupRecorderStreams();
      renderModal();
      return Promise.resolve();
    }
    if (discard) {
      recorder.onstop = null;
      recorder.stop();
      cleanupRecorderStreams();
      renderModal();
      return Promise.resolve();
    }
    return new Promise((resolve) => {
      stopPromiseResolve = resolve;
      recorder.stop();
    });
  }

  function deleteActiveAudio() {
    const target = getActiveNoteTarget();
    if (!target) return;
    if (state.recording) stopRecording(true);
    if (target.audio && target.audio.url) URL.revokeObjectURL(target.audio.url);
    target.audio = null;
    state.recordingError = null;
    render();
  }

  async function openNoteModal(targetKey) {
    state.selectedId = null;
    state.modalTarget = targetKey;
    state.recordingError = null;
    render();
    const target = getActiveNoteTarget();
    if (target) {
      textareaEl.value = target.textNote || '';
    }
  }

  async function closeNoteModal() {
    if (state.recording) {
      await stopRecording(false);
    }
    state.modalTarget = null;
    state.recordingError = null;
    render();
  }

  // ---------- Region Management ----------

  function deleteRegion(id) {
    const idx = getRegionIndex(id);
    if (idx === -1) return;
    const region = state.regions[idx];
    if (region.audio && region.audio.url) URL.revokeObjectURL(region.audio.url);
    state.regions.splice(idx, 1);
    if (state.selectedId === id) state.selectedId = null;
    if (state.modalTarget === id) state.modalTarget = null;
    render();
  }

  function clearAllAnnotations() {
    if (state.recording) stopRecording(true);
    for (const r of state.regions) {
      if (r.audio && r.audio.url) URL.revokeObjectURL(r.audio.url);
    }
    if (state.overall.audio && state.overall.audio.url) {
      URL.revokeObjectURL(state.overall.audio.url);
    }
    state.regions = [];
    state.draft = null;
    state.selectedId = null;
    state.modalTarget = null;
    state.overall = { textNote: '', audio: null };
    state.recordingError = null;
    render();
  }

  function lockScroll(lock) {
    if (!document.body) return;
    if (lock) {
      if (savedBodyOverflow === null) {
        savedBodyOverflow = document.body.style.overflow;
        document.body.style.overflow = 'hidden';
      }
    } else if (savedBodyOverflow !== null) {
      document.body.style.overflow = savedBodyOverflow;
      savedBodyOverflow = null;
    }
  }

  function setOpen(nextOpen) {
    if (state.submitting) return;
    if (!nextOpen && state.recording) {
      stopRecording(false);
    }
    state.open = nextOpen;
    lockScroll(nextOpen);
    if (nextOpen) {
      state.buttonPos = {
        x: clamp(state.buttonPos.x, 96, Math.max(96, window.innerWidth - 96)),
        y: clamp(state.buttonPos.y, 44, Math.max(44, window.innerHeight - 36)),
      };
      refreshHealth();
    } else {
      state.selectedId = null;
      state.modalTarget = null;
      state.draft = null;
    }
    render();
  }

  // ---------- Submission ----------

  async function submitIssue() {
    if (state.submitting) return;
    if (state.recording) {
      await stopRecording(false);
    }
    state.submitting = true;
    state.selectedId = null;
    state.modalTarget = null;
    render();
    showToast('Capturing screenshot…', false, 0);

    try {
      // Hide overlay completely for clean screenshot & DOM sampling
      host.style.visibility = 'hidden';
      await nextFrame();
      await nextFrame();

      const domHintsByRegion = state.regions.map((region) => sampleDomElements(region));

      let canvas;
      try {
        const html2canvas = await ensureHtml2Canvas();
        canvas = await html2canvas(document.body, {
          backgroundColor: getComputedStyle(document.body).backgroundColor || '#ffffff',
          scale: Math.min(2, Math.max(1, window.devicePixelRatio || 1)),
          width: window.innerWidth,
          height: window.innerHeight,
          windowWidth: window.innerWidth,
          windowHeight: window.innerHeight,
          x: window.scrollX,
          y: window.scrollY,
          scrollX: 0,
          scrollY: 0,
          useCORS: true,
          logging: false,
        });
      } catch {
        canvas = fallbackCanvas();
      } finally {
        host.style.visibility = '';
      }

      drawRegionsOnCanvas(canvas, state.regions);

      const screenshotBlob = await new Promise((resolve, reject) => {
        canvas.toBlob(
          (blob) => (blob ? resolve(blob) : reject(new Error('Could not encode PNG screenshot.'))),
          'image/png',
        );
      });

      const hasAudio = Boolean(state.overall.audio) || state.regions.some((r) => Boolean(r.audio));
      showToast(hasAudio ? 'Uploading & transcribing with whisper.cpp…' : 'Saving issue…', false, 0);

      const form = new FormData();
      form.append('screenshot', screenshotBlob, 'screenshot.png');

      const scrollX = window.scrollX;
      const scrollY = window.scrollY;
      const metadata = {
        url: window.location.href,
        pathname: window.location.pathname,
        title: document.title || '',
        userAgent: navigator.userAgent,
        viewport: {
          width: window.innerWidth,
          height: window.innerHeight,
          devicePixelRatio: window.devicePixelRatio || 1,
        },
        scroll: { x: Math.round(scrollX), y: Math.round(scrollY) },
        overall: {
          textNote: (state.overall.textNote || '').trim(),
        },
        regions: state.regions.map((region, idx) => ({
          id: region.id,
          number: idx + 1,
          textNote: (region.textNote || '').trim(),
          bounds: {
            minX: Math.round(region.minX),
            minY: Math.round(region.minY),
            maxX: Math.round(region.maxX),
            maxY: Math.round(region.maxY),
          },
          pageBounds: {
            minX: Math.round(region.minX + scrollX),
            minY: Math.round(region.minY + scrollY),
            maxX: Math.round(region.maxX + scrollX),
            maxY: Math.round(region.maxY + scrollY),
          },
          points: region.points.map((p) => ({
            x: Math.round(p.x * 10) / 10,
            y: Math.round(p.y * 10) / 10,
          })),
          elements: domHintsByRegion[idx] || [],
        })),
      };

      form.append('metadata', JSON.stringify(metadata));

      if (state.overall.audio) {
        const ext = state.overall.audio.mime.includes('wav') ? 'wav' : 'webm';
        form.append('audio_overall', state.overall.audio.blob, `audio-overall.${ext}`);
      }
      state.regions.forEach((region, idx) => {
        if (region.audio) {
          const ext = region.audio.mime.includes('wav') ? 'wav' : 'webm';
          form.append(`audio_region_${region.id}`, region.audio.blob, `audio-region-${idx + 1}.${ext}`);
        }
      });

      const response = await fetch('/__nits__/issues', { method: 'POST', body: form });
      const result = await response.json().catch(() => ({}));
      if (!response.ok) {
        throw new Error(result.error || `Upload failed (${response.status})`);
      }

      const transcripts = Array.isArray(result.transcripts) ? result.transcripts : [];
      const firstText = transcripts.map((t) => (t.text || '').trim()).find(Boolean);
      const preview = firstText ? ` · "${firstText.slice(0, 72)}${firstText.length > 72 ? '…' : ''}"` : '';

      state.submitting = false;
      clearAllAnnotations();
      state.open = false;
      lockScroll(false);
      render();
      refreshHealth();
      showToast(`Saved ${result.dirName || 'nits-found'}/${result.id}${preview}`, false, 3600);
    } catch (err) {
      host.style.visibility = '';
      state.submitting = false;
      render();
      showToast(err instanceof Error ? err.message : 'Failed to save issue.', true, 4500);
    }
  }

  // ---------- Rendering ----------

  function renderStatusPill() {
    if (!state.health) {
      statusPillEl.textContent = 'Connected';
      return;
    }
    const count = state.health.issueCount || 0;
    const stt = state.health.stt || {};
    let sttText = 'STT off';
    if (stt.enabled) {
      if (stt.status === 'ready') sttText = `Whisper ${stt.model} ready`;
      else if (stt.status === 'loading') sttText = `Loading ${stt.model}…`;
      else if (stt.status === 'error') sttText = 'Whisper error';
      else sttText = `Whisper ${stt.model}`;
    }
    statusPillEl.textContent = `${count} saved · ${sttText}`;
  }

  function renderSvg() {
    svgEl.setAttribute('viewBox', `0 0 ${window.innerWidth} ${window.innerHeight}`);
    svgEl.innerHTML = '';

    state.regions.forEach((region, idx) => {
      const number = idx + 1;
      const g = document.createElementNS(SVG_NS, 'g');
      const d = pathFor(region.points);

      const hit = document.createElementNS(SVG_NS, 'path');
      hit.setAttribute('d', d);
      hit.setAttribute('fill', 'none');
      hit.setAttribute('stroke', 'transparent');
      hit.setAttribute('stroke-width', '28');
      hit.setAttribute('stroke-linecap', 'round');
      hit.setAttribute('stroke-linejoin', 'round');
      hit.setAttribute('pointer-events', 'stroke');
      hit.style.cursor = 'pointer';
      hit.addEventListener('pointerdown', (ev) => {
        ev.stopPropagation();
        state.selectedId = region.id;
        render();
      });

      const glow = document.createElementNS(SVG_NS, 'path');
      glow.setAttribute('d', d);
      glow.setAttribute('fill', 'none');
      glow.setAttribute('stroke', state.selectedId === region.id ? 'rgba(255, 55, 72, 0.44)' : 'rgba(255, 55, 72, 0.28)');
      glow.setAttribute('stroke-width', '18');
      glow.setAttribute('stroke-linecap', 'round');
      glow.setAttribute('stroke-linejoin', 'round');
      glow.setAttribute('pointer-events', 'none');

      const line = document.createElementNS(SVG_NS, 'path');
      line.setAttribute('d', d);
      line.setAttribute('fill', 'none');
      line.setAttribute('stroke', '#ff4054');
      line.setAttribute('stroke-width', '2.5');
      line.setAttribute('stroke-linecap', 'round');
      line.setAttribute('stroke-linejoin', 'round');
      line.setAttribute('pointer-events', 'none');

      g.appendChild(hit);
      g.appendChild(glow);
      g.appendChild(line);

      // Numbered badge (clicking opens note modal directly)
      const anchor = badgeAnchor(region);
      const badgeGroup = document.createElementNS(SVG_NS, 'g');
      badgeGroup.setAttribute('class', 'nits-badge');
      badgeGroup.addEventListener('pointerdown', (ev) => {
        ev.stopPropagation();
        openNoteModal(region.id);
      });

      const circle = document.createElementNS(SVG_NS, 'circle');
      circle.setAttribute('class', 'badge-bg');
      circle.setAttribute('cx', String(anchor.x));
      circle.setAttribute('cy', String(anchor.y));
      circle.setAttribute('r', '12');
      circle.setAttribute('fill', '#ff4054');
      circle.setAttribute('stroke', '#ffffff');
      circle.setAttribute('stroke-width', '2');

      const label = document.createElementNS(SVG_NS, 'text');
      label.setAttribute('x', String(anchor.x));
      label.setAttribute('y', String(anchor.y + 4));
      label.setAttribute('text-anchor', 'middle');
      label.setAttribute('fill', '#ffffff');
      label.setAttribute('font-size', '12');
      label.setAttribute('font-weight', '700');
      label.setAttribute('pointer-events', 'none');
      label.textContent = String(number);

      badgeGroup.appendChild(circle);
      badgeGroup.appendChild(label);

      // Small green dot if region has an audio or text note attached
      const hasNote = Boolean(region.audio) || Boolean((region.textNote || '').trim());
      if (hasNote) {
        const ind = document.createElementNS(SVG_NS, 'circle');
        ind.setAttribute('cx', String(anchor.x + 10));
        ind.setAttribute('cy', String(anchor.y - 10));
        ind.setAttribute('r', '4.5');
        ind.setAttribute('fill', '#34d399');
        ind.setAttribute('stroke', '#111318');
        ind.setAttribute('stroke-width', '1.5');
        ind.setAttribute('pointer-events', 'none');
        badgeGroup.appendChild(ind);
      }

      g.appendChild(badgeGroup);
      svgEl.appendChild(g);
    });

    if (state.draft && state.draft.length > 0) {
      const draftPath = document.createElementNS(SVG_NS, 'path');
      draftPath.setAttribute('d', pathFor(state.draft));
      draftPath.setAttribute('fill', 'none');
      draftPath.setAttribute('stroke', '#ff4054');
      draftPath.setAttribute('stroke-width', '2.5');
      draftPath.setAttribute('stroke-linecap', 'round');
      draftPath.setAttribute('stroke-linejoin', 'round');
      svgEl.appendChild(draftPath);
    }
  }

  function renderPopover() {
    const selected = state.selectedId ? state.regions.find((r) => r.id === state.selectedId) : null;
    if (!selected || state.modalTarget) {
      popoverEl.classList.add('hidden');
      return;
    }
    const idx = getRegionIndex(selected.id);
    const hasNote = Boolean(selected.audio) || Boolean((selected.textNote || '').trim());
    popNoteBtn.textContent = hasNote ? `Edit #${idx + 1} Note` : `Add #${idx + 1} Note`;

    const x = clamp((selected.minX + selected.maxX) / 2, 110, Math.max(110, window.innerWidth - 110));
    const below = selected.minY < 110;
    const y = below
      ? Math.min(window.innerHeight - 60, selected.maxY + 12)
      : Math.max(60, selected.minY - 12);

    popoverEl.style.left = `${x}px`;
    popoverEl.style.top = `${y}px`;
    popoverEl.style.transform = below ? 'translate(-50%, 0)' : 'translate(-50%, -100%)';
    popoverEl.classList.remove('hidden');
  }

  function renderModal() {
    const target = getActiveNoteTarget();
    if (!target) {
      backdropEl.classList.add('hidden');
      return;
    }
    backdropEl.classList.remove('hidden');

    if (state.modalTarget === 'overall') {
      modalTitleEl.textContent = 'Overall Issue Note';
    } else {
      const num = getRegionIndex(state.modalTarget) + 1;
      modalTitleEl.textContent = `Region #${num} Note`;
    }

    if (state.recording) {
      recBtn.textContent = '■ Stop Recording';
      recBtn.className = 'nits-btn recording';
      recStatusEl.classList.remove('hidden');
      recStatusEl.textContent = `● Recording ${formatSeconds((Date.now() - state.recordingStartedAt) / 1000)}`;
      delAudioBtn.classList.add('hidden');
      modalCloseBtn.disabled = true;
    } else {
      recBtn.textContent = target.audio ? '● Record Again' : '● Record Voice';
      recBtn.className = 'nits-btn primary';
      recStatusEl.classList.add('hidden');
      modalCloseBtn.disabled = false;
      if (target.audio) {
        delAudioBtn.classList.remove('hidden');
      } else {
        delAudioBtn.classList.add('hidden');
      }
    }

    if (target.audio && !state.recording) {
      if (audioPlayerEl.src !== target.audio.url) {
        audioPlayerEl.src = target.audio.url;
      }
      audioPlayerEl.classList.remove('hidden');
    } else {
      audioPlayerEl.classList.add('hidden');
    }

    if (state.recordingError) {
      modalErrorEl.textContent = state.recordingError;
      modalErrorEl.classList.remove('hidden');
    } else {
      modalErrorEl.classList.add('hidden');
    }
  }

  function render() {
    if (!state.open) {
      overlayEl.classList.add('hidden');
      return;
    }
    overlayEl.classList.remove('hidden');
    renderStatusPill();
    renderSvg();
    renderPopover();
    renderModal();

    const overallHas = Boolean(state.overall.audio) || Boolean((state.overall.textNote || '').trim());
    overallBtn.className = overallHas ? 'nits-btn has-note' : 'nits-btn';
    overallBtn.textContent = overallHas ? 'Overall Note ✓' : 'Overall Note';

    const anyContent = state.regions.length > 0 || overallHas;
    clearBtn.disabled = !anyContent || state.submitting;
    closeBtn.disabled = state.submitting;

    submitBtn.style.left = `${state.buttonPos.x}px`;
    submitBtn.style.top = `${state.buttonPos.y}px`;
    submitBtn.disabled = state.submitting;
    if (state.submitting) {
      submitBtn.textContent = 'SUBMITTING…';
    } else if (state.regions.length > 0) {
      submitBtn.textContent = `SUBMIT ISSUE (${state.regions.length})`;
    } else {
      submitBtn.textContent = 'SUBMIT ISSUE';
    }
  }

  // ---------- Event Wiring ----------

  window.addEventListener('keydown', (event) => {
    if (event.key === '-' && !event.ctrlKey && !event.metaKey && !event.altKey) {
      if (isEditableEvent(event)) return;
      event.preventDefault();
      setOpen(!state.open);
      return;
    }
    if (event.key === 'Escape' && state.open) {
      if (state.modalTarget) {
        event.preventDefault();
        closeNoteModal();
      } else if (state.selectedId) {
        event.preventDefault();
        state.selectedId = null;
        render();
      } else if (!state.submitting) {
        event.preventDefault();
        setOpen(false);
      }
    }
  });

  window.addEventListener('resize', () => {
    state.buttonPos = {
      x: clamp(state.buttonPos.x, 96, Math.max(96, window.innerWidth - 96)),
      y: clamp(state.buttonPos.y, 44, Math.max(44, window.innerHeight - 36)),
    };
    if (state.open) render();
  });

  // Drawing lassos on SVG
  svgEl.addEventListener('pointerdown', (event) => {
    if (event.pointerType === 'mouse' && event.button !== 0) return;
    if (state.modalTarget || state.submitting) return;
    state.selectedId = null;
    state.draft = [{ x: event.clientX, y: event.clientY }];
    svgEl.setPointerCapture(event.pointerId);
    render();
  });

  svgEl.addEventListener('pointermove', (event) => {
    if (!state.draft) return;
    const pt = { x: event.clientX, y: event.clientY };
    const last = state.draft[state.draft.length - 1];
    if (Math.hypot(pt.x - last.x, pt.y - last.y) < 2) return;
    state.draft.push(pt);
    renderSvg();
  });

  function finishDraft() {
    const pts = state.draft;
    state.draft = null;
    if (!pts || pts.length < 2) {
      render();
      return;
    }
    const xs = pts.map((p) => p.x);
    const ys = pts.map((p) => p.y);
    regionSeq += 1;
    const id = `r${Date.now().toString(36)}-${regionSeq}`;
    state.regions.push({
      id,
      points: pts,
      minX: Math.min(...xs),
      minY: Math.min(...ys),
      maxX: Math.max(...xs),
      maxY: Math.max(...ys),
      textNote: '',
      audio: null,
    });
    state.selectedId = id;
    render();
  }

  svgEl.addEventListener('pointerup', finishDraft);
  svgEl.addEventListener('pointercancel', () => {
    state.draft = null;
    render();
  });

  // Top bar buttons
  overallBtn.addEventListener('click', () => openNoteModal('overall'));
  clearBtn.addEventListener('click', () => clearAllAnnotations());
  closeBtn.addEventListener('click', () => setOpen(false));

  // Popover buttons
  popNoteBtn.addEventListener('click', () => {
    if (state.selectedId) openNoteModal(state.selectedId);
  });
  popDeleteBtn.addEventListener('click', () => {
    if (state.selectedId) deleteRegion(state.selectedId);
  });

  // Draggable Submit button
  submitBtn.addEventListener('pointerdown', (event) => {
    if (state.submitting) return;
    event.stopPropagation();
    submitBtn.setPointerCapture(event.pointerId);
    dragState = {
      startX: event.clientX,
      startY: event.clientY,
      originX: state.buttonPos.x,
      originY: state.buttonPos.y,
      moved: false,
    };
  });

  submitBtn.addEventListener('pointermove', (event) => {
    if (!dragState) return;
    const dx = event.clientX - dragState.startX;
    const dy = event.clientY - dragState.startY;
    if (Math.hypot(dx, dy) > 4) dragState.moved = true;
    state.buttonPos = {
      x: clamp(dragState.originX + dx, 96, Math.max(96, window.innerWidth - 96)),
      y: clamp(dragState.originY + dy, 44, Math.max(44, window.innerHeight - 36)),
    };
    submitBtn.style.left = `${state.buttonPos.x}px`;
    submitBtn.style.top = `${state.buttonPos.y}px`;
  });

  submitBtn.addEventListener('pointerup', (event) => {
    const drag = dragState;
    dragState = null;
    if (!drag || drag.moved) return;
    event.preventDefault();
    submitIssue();
  });

  submitBtn.addEventListener('pointercancel', () => {
    dragState = null;
  });

  // Note Modal controls
  backdropEl.addEventListener('pointerdown', (event) => {
    if (event.target === backdropEl && !state.recording) {
      closeNoteModal();
    }
  });
  modalCloseBtn.addEventListener('click', () => closeNoteModal());
  modalDoneBtn.addEventListener('click', () => closeNoteModal());
  recBtn.addEventListener('click', () => {
    if (state.recording) stopRecording(false);
    else startRecording();
  });
  delAudioBtn.addEventListener('click', () => deleteActiveAudio());

  textareaEl.addEventListener('input', () => {
    const target = getActiveNoteTarget();
    if (target) target.textNote = textareaEl.value;
  });
  textareaEl.addEventListener('keydown', (event) => {
    if (event.key === 'Enter' && (event.metaKey || event.ctrlKey)) {
      event.preventDefault();
      closeNoteModal();
    }
  });
})();
