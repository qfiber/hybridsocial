// Keeps src/lib/fonts/icons.woff2 down to the Material Symbols the site uses.
//   node scripts/icon-font.mjs           fetch the font again, after adding an icon
//   node scripts/icon-font.mjs --check   fail when an icon in use is missing from it
import { readdirSync, readFileSync, writeFileSync } from 'node:fs';

const src = new URL('../src/', import.meta.url);
const fontFile = new URL('lib/fonts/icons.woff2', src);
const listFile = new URL('lib/fonts/icons.txt', src);

const used = new Set();
for (const file of readdirSync(src, { recursive: true })) {
  if (!/\.(svelte|ts)$/.test(file)) continue;
  const text = readFileSync(new URL(file, src), 'utf8');
  const add = (part, pattern) => { for (const m of part.matchAll(pattern)) used.add(m[1]); };
  add(text, /material-symbols-outlined[^>]*>\s*([a-z0-9_]+)\s*</g); // <span …>home</span>
  add(text, /\bicon\s*[:=]\s*['"]([a-z0-9_]+)['"]/g); // icon: 'home', icon="home"
  add(text, /\bicon = [^\n]*\?\? '([a-z0-9_]+)'/g); // let icon = … ?? 'home'
  // <span …>{open ? 'close' : 'add'}</span>
  for (const [, code] of text.matchAll(/material-symbols-outlined[^>]*>\s*\{([^}]*)\}/g)) add(code, /[?:]\s*'([a-z0-9_]+)'/g);
  // const ICONS = {…}, let typeIcon = $derived.by(…), function followIcon() {…}
  for (const [block] of text.matchAll(/(?:(?:const|let) \w*icons?\b[^=\n]*= *[^;\n]*\{\n|function \w*icon\()[\s\S]*?\n  \}/gi)) add(block, /(?::|return) '([a-z0-9_]+)'/g);
}
const names = [...used].sort();

if (process.argv.includes('--check')) {
  const have = new Set(readFileSync(listFile, 'utf8').split('\n'));
  const missing = names.filter((n) => !have.has(n));
  if (missing.length) {
    console.error(`Not in the icon font: ${missing.join(', ')}\nRun: node scripts/icon-font.mjs`);
    process.exit(1);
  }
  console.log(`All ${names.length} icons are in the font.`);
} else {
  const css = await fetch(
    `https://fonts.googleapis.com/css2?family=Material+Symbols+Outlined:opsz,wght,FILL,GRAD@24,400,0,0&icon_names=${names.join(',')}`,
    // Google picks the format by browser.
    { headers: { 'User-Agent': 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0 Safari/537.36' } },
  );
  if (!css.ok) throw new Error(`Google Fonts: ${css.status}. Is every name an icon? ${names.join(', ')}`);
  const font = await fetch((await css.text()).match(/url\((https:[^)]+)\) format\('woff2'\)/)[1]);
  if (!font.ok) throw new Error(`Google Fonts: ${font.status}`);
  const bytes = Buffer.from(await font.arrayBuffer());
  writeFileSync(fontFile, bytes);
  writeFileSync(listFile, names.join('\n') + '\n');
  console.log(`${names.length} icons, ${bytes.length} bytes`);
}
