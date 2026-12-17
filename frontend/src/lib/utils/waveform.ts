// The waveform of audio posts and voice messages: loudness measured from the
// sound itself, drawn as rounded bars around a middle line.

export interface Peaks {
  /** 0 to 1, against the loudest slice. */
  levels: number[];
  /** Seconds. */
  duration: number;
}

// Source resolution baked from the decoded clip; the number of bars drawn
// follows from the canvas width.
const BIN_COUNT = 400;

const cache = new Map<string, Promise<Peaks | null>>();

/**
 * Measures the sound at `url`. Null when it can't be fetched or decoded
 * (CORS, unsupported codec), or is larger than `maxBytes`.
 */
export function loadPeaks(url: string, maxBytes = Infinity): Promise<Peaks | null> {
  const known = cache.get(url);
  if (known) return known;
  const loading = measure(url, maxBytes).catch(() => null);
  cache.set(url, loading);
  // A failure may be a lost connection: ask again next time.
  void loading.then((p) => {
    if (!p) cache.delete(url);
  });
  return loading;
}

async function measure(url: string, maxBytes: number): Promise<Peaks | null> {
  const stop = new AbortController();
  const res = await fetch(url, { credentials: 'omit', signal: stop.signal });
  if (!res.ok || Number(res.headers.get('content-length') ?? 0) > maxBytes) {
    stop.abort();
    return null;
  }
  // Offline: needs no click first, and browsers allow only a few live ones.
  const audio = await new OfflineAudioContext(1, 1, 44100).decodeAudioData(await res.arrayBuffer());
  const samples = audio.getChannelData(0);
  const step = Math.floor(samples.length / BIN_COUNT) || 1;
  const bins: number[] = new Array(BIN_COUNT);
  for (let i = 0; i < BIN_COUNT; i++) {
    let sum = 0;
    const start = i * step;
    const end = Math.min(start + step, samples.length);
    for (let j = start; j < end; j++) sum += Math.abs(samples[j]);
    bins[i] = sum / Math.max(1, end - start);
  }
  const max = Math.max(...bins, 0.001);
  // A tiny floor, so silent gaps still read as small dashes.
  return { levels: bins.map((v) => Math.max(0.02, v / max)), duration: audio.duration };
}

/** The mean of the values that fall in bar `i` of `count`. */
export function barLevel(values: ArrayLike<number>, i: number, count: number): number {
  const a = Math.floor((i / count) * values.length);
  const b = Math.min(values.length, Math.max(a + 1, Math.ceil(((i + 1) / count) * values.length)));
  let sum = 0;
  for (let j = a; j < b; j++) sum += values[j];
  return sum / (b - a);
}

/** Gently compresses loudness, as iOS does, so quiet speech stays visible. */
export const soften = (level: number) => Math.pow(level, 0.72);

export interface Bar {
  /** 0 to 1 of the canvas height. */
  height: number;
  /** "r, g, b" */
  rgb: string;
  alpha: number;
}

const BAR_W = 2;
const GAP = 2;

/** Draws the whole canvas again, asking `bar` for each one. */
export function drawBars(canvas: HTMLCanvasElement, bar: (i: number, count: number) => Bar) {
  const dpr = window.devicePixelRatio || 1;
  const { width: w, height: h } = canvas.getBoundingClientRect();
  if (w === 0 || h === 0) return;
  canvas.width = w * dpr;
  canvas.height = h * dpr;
  const ctx = canvas.getContext('2d');
  if (!ctx) return;
  ctx.scale(dpr, dpr);
  ctx.clearRect(0, 0, w, h);

  const slot = BAR_W + GAP;
  const count = Math.max(1, Math.floor((w + GAP) / slot));
  for (let i = 0; i < count; i++) {
    const { height, rgb, alpha } = bar(i, count);
    fadeBar(ctx, i * slot, h / 2, Math.max(1, height * (h / 2 - 1)), rgb, alpha);
  }

  // Fade the whole row out at the left and right ends so it doesn't butt
  // hard against the container edges. One destination-in pass masks the
  // already-drawn bars by a horizontal alpha ramp.
  ctx.globalCompositeOperation = 'destination-in';
  const edge = 0.12;
  const mask = ctx.createLinearGradient(0, 0, w, 0);
  mask.addColorStop(0, 'rgba(0, 0, 0, 0)');
  mask.addColorStop(edge, 'rgba(0, 0, 0, 1)');
  mask.addColorStop(1 - edge, 'rgba(0, 0, 0, 1)');
  mask.addColorStop(1, 'rgba(0, 0, 0, 0)');
  ctx.fillStyle = mask;
  ctx.fillRect(0, 0, w, h);
  ctx.globalCompositeOperation = 'source-over';
}

// One rounded bar filled with a vertical gradient that's solid at the centre
// line and fades out toward the tips: a soft, glowing look instead of hard edges.
function fadeBar(ctx: CanvasRenderingContext2D, x: number, midY: number, half: number, rgb: string, alpha: number) {
  const top = midY - half;
  const g = ctx.createLinearGradient(0, top, 0, midY + half);
  g.addColorStop(0, `rgba(${rgb}, ${alpha * 0.05})`);
  g.addColorStop(0.5, `rgba(${rgb}, ${alpha})`);
  g.addColorStop(1, `rgba(${rgb}, ${alpha * 0.05})`);
  ctx.fillStyle = g;
  if (typeof ctx.roundRect === 'function') {
    ctx.beginPath();
    ctx.roundRect(x, top, BAR_W, half * 2, Math.min(BAR_W / 2, half));
    ctx.fill();
  } else {
    ctx.fillRect(x, top, BAR_W, half * 2);
  }
}

/** The element's text colour as "r, g, b", for bars on any background. */
export function textRgb(el: HTMLElement): string {
  return getComputedStyle(el).color.match(/^rgba?\((\d+), ?(\d+), ?(\d+)/)?.slice(1).join(', ') ?? '127, 127, 127';
}
