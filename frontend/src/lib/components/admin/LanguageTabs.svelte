<script lang="ts">
  import { availableLocales } from '$lib/stores/i18n.js';

  // `written`: languages that have text. The site's own languages always get a
  // tab; the rest are in the menu until something is written in them.
  let { value, written, onselect }: {
    value: string;
    written: string[];
    onselect: (code: string) => void;
  } = $props();

  let tabs = $derived(
    $availableLocales.filter((l) => l.translated || l.code === value || written.includes(l.code))
  );
  let others = $derived($availableLocales.filter((l) => !tabs.includes(l)));

  function pickOther(e: Event & { currentTarget: HTMLSelectElement }) {
    onselect(e.currentTarget.value);
    e.currentTarget.value = '';
  }
</script>

<div class="languages" role="group" aria-label="Language">
  {#each tabs as lang (lang.code)}
    <button type="button" class="language" aria-pressed={lang.code === value} onclick={() => onselect(lang.code)}>
      {lang.name}{#if !written.includes(lang.code)}<span class="missing">&nbsp;(empty)</span>{/if}
    </button>
  {/each}
  {#if others.length > 0}
    <select class="language" aria-label="Other language" onchange={pickOther}>
      <option value="">Other language…</option>
      {#each others as lang (lang.code)}
        <option value={lang.code}>{lang.name}</option>
      {/each}
    </select>
  {/if}
</div>

<style>
  .languages {
    display: flex;
    flex-wrap: wrap;
    gap: var(--space-2);
  }

  .language {
    min-height: 36px;
    padding: var(--space-1) var(--space-3);
    font-size: var(--text-sm);
    font-weight: 500;
    color: var(--color-text-secondary);
    background: var(--color-surface);
    border: 1px solid var(--color-border);
    border-radius: var(--radius-md);
    cursor: pointer;
  }

  .language[aria-pressed='true'] {
    color: var(--color-primary);
    background: var(--color-primary-soft);
    border-color: var(--color-primary);
  }

  .missing {
    font-weight: 400;
    opacity: 0.8;
  }

  @media (pointer: coarse) {
    .language {
      min-height: 44px;
    }
  }
</style>
