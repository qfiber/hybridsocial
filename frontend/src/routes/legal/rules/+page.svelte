<script lang="ts">
  import { onMount } from 'svelte';
  import { getInstanceInfo } from '$lib/api/instance.js';
  import type { InstanceRule } from '$lib/api/types.js';
  import RulesList from '$lib/components/ui/RulesList.svelte';
  import Spinner from '$lib/components/ui/Spinner.svelte';
  import { t } from '$lib/stores/i18n.js';
  import { instanceName } from '$lib/stores/instance.js';

  let rules = $state<InstanceRule[]>([]);
  let loading = $state(true);
  let failed = $state(false);

  onMount(async () => {
    try {
      rules = (await getInstanceInfo()).rules;
    } catch {
      failed = true;
    } finally {
      loading = false;
    }
  });
</script>

<svelte:head>
  <title>{$t('rules.title')} - {$instanceName}</title>
</svelte:head>

<h1 class="rules-title">{$t('rules.title')}</h1>
{#if loading}
  <Spinner />
{:else if failed}
  <p class="rules-subtitle" role="alert">{$t('common.load_failed')}</p>
{:else if rules.length === 0}
  <p class="rules-subtitle">{$t('rules.empty')}</p>
{:else}
  <p class="rules-subtitle">{$t('rules.agree')}</p>
  <RulesList {rules} />
{/if}

<style>
  .rules-title {
    font-size: var(--text-3xl);
    font-weight: 700;
    color: var(--color-text);
    margin-block-end: var(--space-2);
  }

  .rules-subtitle {
    font-size: var(--text-sm);
    color: var(--color-text-secondary);
    margin-block-end: var(--space-5);
  }
</style>
