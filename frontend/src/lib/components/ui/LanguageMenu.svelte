<script lang="ts">
  import { t, locale, availableLocales, switchLocale } from '$lib/stores/i18n.js';
</script>

<div class="language-menu">
  <svg class="globe" width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
    <circle cx="12" cy="12" r="10" />
    <path d="M2 12h20" />
    <path d="M12 2a15.3 15.3 0 0 1 4 10 15.3 15.3 0 0 1-4 10 15.3 15.3 0 0 1-4-10 15.3 15.3 0 0 1 4-10z" />
  </svg>
  <select
    aria-label={$t('settings.language_interface')}
    value={$locale}
    onchange={(e) => switchLocale(e.currentTarget.value)}
  >
    {#each $availableLocales.filter((l) => l.translated) as loc (loc.code)}
      <option value={loc.code} lang={loc.code}>{loc.nativeName}</option>
    {/each}
  </select>
  <svg class="chevron" width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
    <path d="M6 9l6 6 6-6" />
  </svg>
</div>

<style>
  .language-menu {
    position: relative;
    display: inline-flex;
    align-items: center;
    color: var(--color-text-secondary);
  }

  /* The select fills the pill, so the icons are part of its click area. */
  select {
    appearance: none;
    field-sizing: content;
    min-height: 36px;
    padding-block: var(--space-1);
    padding-inline: 34px 30px;
    font: inherit;
    font-size: var(--text-sm);
    font-weight: 500;
    color: inherit;
    background: transparent;
    border: 1px solid transparent;
    border-radius: var(--radius-full);
    cursor: pointer;
    transition: background 0.15s ease, color 0.15s ease;
  }

  option {
    color: var(--color-text);
    background: var(--color-surface-raised);
  }

  .language-menu:hover {
    color: var(--color-primary);
  }

  .language-menu:hover select {
    background: var(--color-primary-soft);
  }

  select:focus-visible {
    outline: 2px solid var(--color-primary);
    outline-offset: 1px;
  }

  svg {
    position: absolute;
    pointer-events: none;
  }

  .globe {
    inset-inline-start: 12px;
  }

  .chevron {
    inset-inline-end: 11px;
  }

  @media (pointer: coarse) {
    select {
      min-height: 44px;
    }
  }
</style>
