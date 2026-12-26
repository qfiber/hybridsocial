<script lang="ts">
  // Logged-out header logo. Like the app header, the server name only appears
  // when no logo has been uploaded.
  import BrandMark from './BrandMark.svelte';
  import { themeStore } from '$lib/stores/theme.js';
  import { instanceName } from '$lib/stores/instance.js';

  let { href }: { href: string } = $props();
</script>

<a {href} class="header-logo" aria-label={$instanceName}>
  {#if $themeStore?.logo_url || $themeStore?.dark_logo_url}
    <BrandMark size={34} />
  {:else}
    <BrandMark size={28} />
    <span>{$instanceName}</span>
  {/if}
</a>

<style>
  .header-logo {
    min-width: 0;
    display: inline-flex;
    align-items: center;
    gap: var(--space-2);
    font-size: var(--text-lg);
    font-weight: 700;
    color: var(--color-primary);
    text-decoration: none;
  }

  .header-logo > :global(svg) {
    flex-shrink: 0;
  }

  span {
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  /* The logo alone fits beside the header's buttons. */
  @media (max-width: 480px) {
    span {
      display: none;
    }
  }
</style>
