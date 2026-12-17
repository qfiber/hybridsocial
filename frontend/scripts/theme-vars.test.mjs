// node --experimental-strip-types --test scripts/theme-vars.test.mjs
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { themeStyle, themeVars } from '../src/lib/utils/theme-vars.ts';

const green = { color_primary: '#15803d', color_bg: '#fffff0', dark_color_bg: '#001100', font_family: 'Inter' };

test('light uses the colours as chosen, dark derives the brand and keeps overrides', () => {
  const light = themeVars(green, false);
  assert.equal(light['--color-primary'], '#15803d');
  assert.equal(light['--color-primary-rgb'], '21, 128, 61');
  assert.equal(light['--color-background'], '#fffff0');
  assert.match(light['--font-sans'], /^'Arabic', 'Inter Variable'/);

  const dark = themeVars(green, true);
  assert.equal(dark['--color-bg'], '#001100');
  assert.notEqual(dark['--color-primary'], '#15803d');
  assert.ok(dark['--color-primary-hover'] && dark['--color-primary-soft'].startsWith('rgba('));
  assert.equal(dark['--color-surface'], undefined);
});

test('a value cannot end the rule or the style tag', () => {
  const style = themeStyle({ color_bg: '#fff', color_text: '</style><script>x</script>', color_border: 'red}body{display:none' });
  assert.ok(style.includes('--color-bg:#fff'));
  assert.equal(style.match(/</g).length, 2);
  assert.ok(!style.includes('body'));
});
