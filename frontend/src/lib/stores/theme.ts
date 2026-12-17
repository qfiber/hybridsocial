import { writable, get } from 'svelte/store';
import type { ThemeConfig } from '$lib/api/types.js';
import { browser } from '$app/environment';
import { preferencesStore } from './preferences.js';
import { THEME_VARS, str, themeVars } from '$lib/utils/theme-vars.js';

export { liftForDark, resolveFontFamily, withHueOf } from '$lib/utils/theme-vars.js';

export const themeStore = writable<ThemeConfig | null>(null);

export type ThemeMode = 'light' | 'dark' | 'auto';

// The mode actually in effect right now ('auto' resolved against the OS).
// Components subscribe to this to pick mode-specific assets (e.g. a dark
// vs light logo). Updated by applyTheme() and on OS preference changes.
export const resolvedMode = writable<'light' | 'dark'>('light');

// localStorage key the no-FOUC boot script in app.html also reads so the
// resolved mode is set on <html> before first paint on repeat visits.
export const MODE_STORAGE_KEY = 'hs-theme-mode';

// border_radius (sharp/rounded/pill) is a discrete choice, not a color —
// applied as a data attribute so the app's CSS can key off it if it wants.
// Density is set in the root layout, next to the visitor's own choice.
const ATTR_KEYS: Array<keyof ThemeConfig> = ['border_radius'];

let currentConfig: ThemeConfig | null = null;
let mql: MediaQueryList | null = null;

function resolveMode(mode: ThemeMode): 'light' | 'dark' {
  if (mode === 'auto') {
    return browser && window.matchMedia('(prefers-color-scheme: dark)').matches
      ? 'dark'
      : 'light';
  }
  return mode;
}

// The user's explicit theme choice ('auto' | 'light' | 'dark'), or null when
// they haven't picked one — in which case we follow the instance default.
function userThemeMode(): ThemeMode | null {
  const m = get(preferencesStore).theme_mode;
  return m === 'auto' || m === 'light' || m === 'dark' ? m : null;
}

// Precedence: the user's explicit choice wins over the admin-configured
// instance default, which in turn falls back to 'auto' (follow the OS).
function effectiveMode(cfg: Record<string, unknown>): ThemeMode {
  const adminDefault = (str(cfg.mode) as ThemeMode) || 'auto';
  return userThemeMode() ?? adminDefault;
}

export function applyTheme(config: ThemeConfig | null): void {
  themeStore.set(config);
  currentConfig = config;
  if (!browser) return;

  const cfg = (config ?? {}) as Record<string, unknown>;

  // Keep dark/light in sync with the OS while the effective mode is 'auto'.
  if (!mql) mql = window.matchMedia('(prefers-color-scheme: dark)');
  mql.onchange = () => {
    const c = (currentConfig ?? {}) as Record<string, unknown>;
    if (effectiveMode(c) === 'auto') render(c, 'auto');
  };

  render(cfg, effectiveMode(cfg));
}

// Re-apply the theme whenever the user's theme_mode preference changes — when
// they pick a mode in settings, or when it's hydrated from the server on
// login (cross-device). The colours still come from the admin config; only
// the light/dark selection follows the user.
if (browser) {
  // Seed with the current value so the subscription's immediate fire is a
  // no-op — applyTheme() handles the initial render. Only a genuine *change*
  // (user picks a mode, or the server hydrates one on login) re-applies,
  // which avoids a flash racing against the first applyTheme call.
  let lastThemeMode = get(preferencesStore).theme_mode;
  preferencesStore.subscribe((p) => {
    if (p.theme_mode !== lastThemeMode) {
      lastThemeMode = p.theme_mode;
      const c = (currentConfig ?? {}) as Record<string, unknown>;
      render(c, effectiveMode(c));
    }
  });
}

function render(cfg: Record<string, unknown>, mode: ThemeMode): void {
  const root = document.documentElement;
  const resolved = resolveMode(mode);
  root.setAttribute('data-theme', resolved);
  resolvedMode.set(resolved);
  try {
    localStorage.setItem(MODE_STORAGE_KEY, mode);
  } catch {
    // storage may be unavailable (private mode) — boot script just falls
    // back to 'auto', which is the default anyway.
  }

  const dark = resolved === 'dark';

  // From here the colours are set on <html> itself; the server's copy of the
  // saved theme would otherwise show through where a value is cleared.
  document.getElementById('hs-theme')?.remove();

  const vars = themeVars(cfg, dark);
  for (const name of THEME_VARS) {
    if (vars[name]) root.style.setProperty(name, vars[name]);
    else root.style.removeProperty(name);
  }

  // Mobile browser chrome / URL bar. Follow the *configured* palette instead
  // of a baked-in brand colour: dark mode matches the page background, light
  // mode the brand primary — both read live from the just-applied CSS vars so
  // an admin's custom palette flows through. Cache it per mode so the no-FOUC
  // boot script in app.html can seed the same value before first paint.
  const barColor = getComputedStyle(root)
    .getPropertyValue(dark ? '--color-bg' : '--color-primary')
    .trim();
  if (barColor) {
    let meta = document.querySelector('meta[name="theme-color"]');
    if (!meta) {
      meta = document.createElement('meta');
      meta.setAttribute('name', 'theme-color');
      document.head.appendChild(meta);
    }
    meta.setAttribute('content', barColor);
    try {
      localStorage.setItem(dark ? 'hs-theme-color-dark' : 'hs-theme-color-light', barColor);
    } catch {
      // storage unavailable — boot just skips seeding, theme.ts re-applies here.
    }
  }

  for (const key of ATTR_KEYS) {
    const value = str(cfg[key as string]);
    if (value) root.setAttribute(`data-${(key as string).replace('_', '-')}`, value);
    else root.removeAttribute(`data-${(key as string).replace('_', '-')}`);
  }
}

export function clearTheme(): void {
  themeStore.set(null);
  currentConfig = null;
  if (!browser) return;

  const root = document.documentElement;
  for (const name of THEME_VARS) root.style.removeProperty(name);
  for (const key of ATTR_KEYS) {
    root.removeAttribute(`data-${(key as string).replace('_', '-')}`);
  }
  // Fall back to OS preference rather than forcing light.
  root.setAttribute('data-theme', resolveMode('auto'));
}
