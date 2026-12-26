<script lang="ts">
  import type { InstanceRule } from '$lib/api/types.js';
  import { locale } from '$lib/stores/i18n.js';

  let { rules, compact = false }: { rules: InstanceRule[]; compact?: boolean } = $props();
</script>

<ol class="rules-list" class:compact>
  {#each rules as rule, i (rule.id)}
    {@const translated = rule.translations[$locale]}
    {@const hint = translated?.hint || rule.hint}
    <li class="rules-item">
      <span class="rules-number" aria-hidden="true">{i + 1}</span>
      <div class="rules-text">
        <div class="rules-name" dir="auto">{translated?.text ?? rule.text}</div>
        {#if hint && !compact}
          <p class="rules-hint" dir="auto">{hint}</p>
        {/if}
      </div>
    </li>
  {/each}
</ol>

<style>
  .rules-list {
    list-style: none;
    padding: 0;
    margin: 0;
    display: flex;
    flex-direction: column;
    gap: var(--space-3);
  }

  .rules-item {
    display: flex;
    align-items: flex-start;
    gap: var(--space-4);
    padding: var(--space-4);
    background: var(--color-surface);
    border-radius: var(--radius-lg);
  }

  .rules-number {
    display: flex;
    align-items: center;
    justify-content: center;
    width: 28px;
    height: 28px;
    border-radius: var(--radius-full);
    background: var(--color-primary);
    color: var(--color-text-on-primary);
    font-size: var(--text-xs);
    font-weight: 700;
    flex-shrink: 0;
  }

  .rules-text {
    flex: 1;
    min-width: 0;
    font-size: var(--text-sm);
    color: var(--color-text);
    line-height: 1.6;
    padding-block-start: 3px;
    overflow-wrap: anywhere;
  }

  .rules-name {
    font-weight: 600;
  }

  .rules-hint {
    color: var(--color-text-secondary);
    margin-block-start: var(--space-1);
  }

  .compact {
    gap: var(--space-1);
  }

  .compact .rules-item {
    gap: var(--space-2);
    padding: 0;
    background: none;
  }

  .compact .rules-number {
    width: 20px;
    height: 20px;
    margin-block-start: 2px;
  }

  .compact .rules-text {
    padding-block-start: 0;
  }

  .compact .rules-name {
    font-weight: 400;
  }
</style>
