// The CSS variables of an admin theme, worked out the same way on the server
// (first paint) and in the browser (live changes).

// Maps admin theme keys → the CSS custom properties the app actually
// reads. A single key can write to several properties when the app
// uses multiple aliases (e.g. color_primary_contrast flows into both
// --color-on-primary and --color-text-on-primary).
const PROPERTY_MAP: Record<string, string[]> = {
  color_primary: ['--color-primary'],
  color_primary_hover: ['--color-primary-hover'],
  color_primary_soft: ['--color-primary-soft'],
  color_primary_contrast: ['--color-on-primary', '--color-text-on-primary'],
  color_secondary: ['--color-secondary'],
  color_accent: ['--color-accent'],
  color_success: ['--color-success'],
  color_warning: ['--color-warning'],
  color_danger: ['--color-danger', '--color-error'],
  color_info: ['--color-info'],
  color_bg: ['--color-bg', '--color-background'],
  color_bg_wash: ['--color-bg-wash'],
  color_surface: ['--color-surface'],
  color_border: ['--color-border'],
  color_text: ['--color-text'],
  color_text_secondary: ['--color-text-secondary'],
  color_text_link: ['--color-text-link'],
  gradient_start: ['--gradient-start'],
  gradient_end: ['--gradient-end'],
  gradient_direction: ['--gradient-direction'],
  font_family: ['--font-sans'],
};

// Admin-selectable fonts we self-host are registered under @fontsource's
// "<Name> Variable" family, so a stored plain name ("Inter") must map to it.
// Other choices are passed through and rely on the visitor having the font.
// Arabic keeps the site's own font (see app.css) whatever is chosen.
const SELF_HOSTED_FONTS: Record<string, string> = {
  Inter: "'Inter Variable', Inter, sans-serif",
};

export function resolveFontFamily(name: string): string {
  return `'Arabic', ${SELF_HOSTED_FONTS[name.trim()] ?? name}`;
}

// Hybrid dark model: only the BRAND hues are derived from the light theme
// (set the brand once, both modes track it). Everything else in dark comes
// from the designed [data-theme="dark"] ramp in app.css, unless the admin
// supplies an explicit dark_<key> override (which always wins).
const BRAND_KEYS = new Set(['color_primary', 'color_secondary', 'color_accent']);

// How much to lift a brand colour's lightness for dark so it reads as an
// accent on the violet-ink surfaces (tuned to match the static dark ramp:
// #6c3edd → ~#8b6cf0).
const DARK_BRAND_LIFT = 0.13;

// Parse a #rgb / #rrggbb string into {r,g,b} 0-255. Returns null for
// anything that isn't a valid hex colour.
function parseHex(hex: string): { r: number; g: number; b: number } | null {
  const m = /^#?([0-9a-fA-F]{3}|[0-9a-fA-F]{6})$/.exec(hex.trim());
  if (!m) return null;
  let h = m[1];
  if (h.length === 3) h = h[0] + h[0] + h[1] + h[1] + h[2] + h[2];
  return {
    r: parseInt(h.slice(0, 2), 16),
    g: parseInt(h.slice(2, 4), 16),
    b: parseInt(h.slice(4, 6), 16),
  };
}

// "r, g, b" channels for use inside rgba(var(--color-primary-rgb), <a>).
function hexToRgbChannels(hex: string): string | null {
  const rgb = parseHex(hex);
  return rgb ? `${rgb.r}, ${rgb.g}, ${rgb.b}` : null;
}

function rgbToHsl(r: number, g: number, b: number): [number, number, number] {
  r /= 255;
  g /= 255;
  b /= 255;
  const max = Math.max(r, g, b);
  const min = Math.min(r, g, b);
  const l = (max + min) / 2;
  let h = 0;
  let s = 0;
  if (max !== min) {
    const d = max - min;
    s = l > 0.5 ? d / (2 - max - min) : d / (max + min);
    if (max === r) h = (g - b) / d + (g < b ? 6 : 0);
    else if (max === g) h = (b - r) / d + 2;
    else h = (r - g) / d + 4;
    h /= 6;
  }
  return [h, s, l];
}

function hslToHex(h: number, s: number, l: number): string {
  const hue2rgb = (p: number, q: number, t: number) => {
    if (t < 0) t += 1;
    if (t > 1) t -= 1;
    if (t < 1 / 6) return p + (q - p) * 6 * t;
    if (t < 1 / 2) return q;
    if (t < 2 / 3) return p + (q - p) * (2 / 3 - t) * 6;
    return p;
  };
  let r: number;
  let g: number;
  let b: number;
  if (s === 0) {
    r = g = b = l;
  } else {
    const q = l < 0.5 ? l * (1 + s) : l + s - l * s;
    const p = 2 * l - q;
    r = hue2rgb(p, q, h + 1 / 3);
    g = hue2rgb(p, q, h);
    b = hue2rgb(p, q, h - 1 / 3);
  }
  const to = (x: number) =>
    Math.round(x * 255)
      .toString(16)
      .padStart(2, '0');
  return `#${to(r)}${to(g)}${to(b)}`;
}

// Derive a brand colour's dark-mode variant by lifting its lightness (and
// nudging saturation up a touch so it stays vivid on dark). Falls back to
// the input if it isn't a hex colour.
export function liftForDark(hex: string, deltaL = DARK_BRAND_LIFT): string {
  const rgb = parseHex(hex);
  if (!rgb) return hex;
  const [h, s, l] = rgbToHsl(rgb.r, rgb.g, rgb.b);
  const nl = Math.min(0.82, Math.max(0, l + deltaL));
  const ns = Math.min(1, s + 0.05);
  return hslToHex(h, ns, nl);
}

// `target` recoloured to `source`'s hue, keeping target's own saturation
// and lightness. Used so Hover/Soft follow Primary while keeping the shade
// they were designed (or chosen) at. A near-grey source has no meaningful
// hue, so the result goes grey too instead of picking up a stray red.
export function withHueOf(target: string, source: string): string {
  const t = parseHex(target);
  const src = parseHex(source);
  if (!t || !src) return target;
  const [, ts, tl] = rgbToHsl(t.r, t.g, t.b);
  const [sh, ss] = rgbToHsl(src.r, src.g, src.b);
  return hslToHex(sh, ss < 0.08 ? ss : ts, tl);
}

// The designed dark primary-hover (app.css); recoloured to the brand below.
const DARK_PRIMARY_HOVER = '#a78bfa';
// The designed dark primary-soft is a 16% tint of the brand violet.
const DARK_PRIMARY_SOFT_ALPHA = 0.16;

export function str(v: unknown): string {
  return typeof v === 'string' ? v : '';
}

/** Every CSS variable a theme can set. */
export const THEME_VARS = [...Object.values(PROPERTY_MAP).flat(), '--color-primary-rgb'];

/** The CSS variables to set for `cfg` in light or dark mode. */
export function themeVars(cfg: Record<string, unknown>, dark: boolean): Record<string, string> {
  const vars: Record<string, string> = {};

  for (const [key, cssVars] of Object.entries(PROPERTY_MAP)) {
    const darkOverride = str(cfg[`dark_${key}`]);
    const lightVal = str(cfg[key]);
    let value = '';

    if (dark) {
      if (darkOverride) value = darkOverride;
      else if (BRAND_KEYS.has(key) && lightVal) value = liftForDark(lightVal);
      // else: leave unset so the designed dark ramp in app.css applies.
    } else if (lightVal) {
      value = lightVal;
    }
    if (value && key === 'font_family') value = resolveFontFamily(value);
    if (value) for (const v of cssVars) vars[v] = value;
  }

  // --color-primary-rgb tracks whichever primary is active in this mode.
  const activePrimary = vars['--color-primary'] ?? '';
  const channels = activePrimary ? hexToRgbChannels(activePrimary) : null;
  if (channels) vars['--color-primary-rgb'] = channels;

  // Dark hover/soft fall back to the designed ramp, which is violet. With a
  // custom primary and no pinned dark override, give them the brand's hue so
  // active items and hovers don't stay purple on a green (etc.) theme.
  if (dark && channels && str(cfg.color_primary)) {
    if (!str(cfg.dark_color_primary_hover))
      vars['--color-primary-hover'] = withHueOf(DARK_PRIMARY_HOVER, activePrimary);
    if (!str(cfg.dark_color_primary_soft))
      vars['--color-primary-soft'] = `rgba(${channels}, ${DARK_PRIMARY_SOFT_ALPHA})`;
  }

  return vars;
}

/** A <style> with the theme's colours, for the server to put in the page. */
export function themeStyle(cfg: Record<string, unknown>): string {
  const block = (dark: boolean) =>
    Object.entries(themeVars(cfg, dark))
      // Admins type these values: nothing that could end the rule or the tag.
      .filter(([, value]) => !/[<>{};\\]/.test(value))
      .map(([name, value]) => `${name}:${value}`)
      .join(';');
  // html:root outranks the designed ramps in app.css, which load after this
  return (
    `<style id="hs-theme">html:root:not([data-theme="dark"]){${block(false)}}` +
    `html:root[data-theme="dark"]{${block(true)}}</style>`
  );
}
