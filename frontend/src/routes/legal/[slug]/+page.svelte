<script lang="ts">
  import { page } from '$app/state';
  import { getPublicSitePage } from '$lib/api/site-pages.js';
  import { getInstanceInfo } from '$lib/api/instance.js';
  import type { PublicSitePage } from '$lib/api/site-pages.js';
  import type { InstanceRule } from '$lib/api/types.js';
  import HostingPromo from '$lib/components/marketing/HostingPromo.svelte';
  import RulesList from '$lib/components/ui/RulesList.svelte';
  import { t, locale } from '$lib/stores/i18n.js';
  import { instanceName } from '$lib/stores/instance.js';

  let sitePage = $state<PublicSitePage | null>(null);
  let rules: InstanceRule[] = $state([]);
  let loading = $state(true);
  let notFound = $state(false);

  let slug = $derived(page.params.slug);
  let isAbout = $derived(slug === 'about');
  let translated = $derived(sitePage?.translations[$locale]);
  let title = $derived(translated?.title ?? sitePage?.title);
  let bodyHtml = $derived(translated?.body_html ?? sitePage?.body_html);
  let textLang = $derived(translated ? $locale : 'en');

  // Re-fetch whenever the slug changes. SvelteKit reuses this component
  // when navigating between /legal/privacy and /legal/terms, so onMount
  // would only fire for the first slug.
  $effect(() => {
    const currentSlug = slug;
    if (!currentSlug) return;

    loading = true;
    notFound = false;
    sitePage = null;
    rules = [];

    let cancelled = false;

    (async () => {
      try {
        const promises: Promise<unknown>[] = [getPublicSitePage(currentSlug)];
        if (currentSlug === 'about') {
          promises.push(getInstanceInfo());
        }
        const results = await Promise.all(promises);
        if (cancelled) return;
        sitePage = results[0] as PublicSitePage;
        if (currentSlug === 'about' && results[1]) {
          rules = (results[1] as { rules: InstanceRule[] }).rules || [];
        }
      } catch {
        if (!cancelled) notFound = true;
      } finally {
        if (!cancelled) loading = false;
      }
    })();

    return () => {
      cancelled = true;
    };
  });
</script>

<svelte:head>
  <title>{title ? `${title} - ` : ''}{$instanceName}</title>
</svelte:head>

{#if loading}
  <div class="page-loading">{$t('common.loading')}</div>
{:else if notFound || !sitePage}
  <div class="page-not-found">
    <h1>{$t('legal.not_found')}</h1>
    <p>{$t('legal.not_found_hint')}</p>
    <a href="/">{$t('legal.back_home')}</a>
  </div>
{:else if !bodyHtml}
  <article class="site-page">
    <h1 class="site-page-title" dir="auto" lang={textLang}>{title}</h1>
    <div class="page-placeholder">
      <p>{$t('legal.not_written')}</p>
      <a href="/">{$t('legal.back_home')}</a>
    </div>
  </article>
{:else}
  <article class="site-page">
    <h1 class="site-page-title" dir="auto" lang={textLang}>{title}</h1>
    {#if sitePage.updated_at}
      <p class="site-page-updated">
        {$t('legal.updated', { date: new Date(sitePage.updated_at).toLocaleDateString($locale, { year: 'numeric', month: 'long', day: 'numeric' }) })}
      </p>
    {/if}
    <div class="site-page-body" dir="auto" lang={textLang}>
      {@html bodyHtml}
    </div>

    {#if isAbout && rules.length > 0}
      <section class="server-rules">
        <h2 class="rules-title">{$t('rules.title')}</h2>
        <p class="rules-subtitle">{$t('rules.agree')}</p>
        <RulesList {rules} />
      </section>
    {/if}

    {#if isAbout}
      <HostingPromo variant="inline" />
    {/if}
  </article>
{/if}

<style>
  .page-loading {
    text-align: center;
    padding: var(--space-16);
    color: var(--color-text-secondary);
  }

  .page-not-found {
    text-align: center;
    padding: var(--space-16);
  }

  .page-not-found h1 {
    font-size: var(--text-2xl);
    font-weight: 700;
    color: var(--color-text);
    margin-block-end: var(--space-2);
  }

  .page-not-found p {
    color: var(--color-text-secondary);
    margin-block-end: var(--space-4);
  }

  .page-not-found a {
    color: var(--color-primary);
  }

  .page-placeholder {
    text-align: center;
    padding: var(--space-12) 0;
    color: var(--color-text-secondary);
  }

  .page-placeholder p {
    margin-block-end: var(--space-4);
  }

  .page-placeholder a {
    color: var(--color-primary);
  }

  .site-page-title {
    font-size: var(--text-3xl);
    font-weight: 700;
    color: var(--color-text);
    margin-block-end: var(--space-2);
  }

  .site-page-updated {
    font-size: var(--text-sm);
    color: var(--color-text-tertiary);
    margin-block-end: var(--space-8);
    padding-block-end: var(--space-4);
    border-block-end: 1px solid var(--color-border);
  }

  .site-page-body {
    font-size: var(--text-base);
    line-height: 1.8;
    color: var(--color-text);
  }

  .site-page-body :global(h1) {
    font-size: var(--text-2xl);
    font-weight: 700;
    margin: var(--space-8) 0 var(--space-3);
  }

  .site-page-body :global(h2) {
    font-size: var(--text-xl);
    font-weight: 600;
    margin: var(--space-6) 0 var(--space-3);
  }

  .site-page-body :global(h3) {
    font-size: var(--text-lg);
    font-weight: 600;
    margin: var(--space-5) 0 var(--space-2);
  }

  .site-page-body :global(p) {
    margin: var(--space-3) 0;
  }

  .site-page-body :global(ul),
  .site-page-body :global(ol) {
    margin: var(--space-3) 0;
    padding-inline-start: var(--space-6);
  }

  .site-page-body :global(li) {
    margin: var(--space-1) 0;
  }

  .site-page-body :global(a) {
    color: var(--color-primary);
  }

  .site-page-body :global(strong) {
    font-weight: 600;
  }

  .site-page-body :global(code) {
    background: var(--color-surface);
    padding: 2px 6px;
    border-radius: var(--radius-sm);
    font-size: 0.9em;
  }

  /* ---- Server rules ---- */
  .server-rules {
    margin-block-start: var(--space-8);
    padding-block-start: var(--space-6);
    border-block-start: 1px solid var(--color-border);
  }

  .rules-title {
    font-size: var(--text-xl);
    font-weight: 700;
    color: var(--color-text);
    margin-block-end: var(--space-1);
  }

  .rules-subtitle {
    font-size: var(--text-sm);
    color: var(--color-text-secondary);
    margin-block-end: var(--space-5);
  }

  /* ---- Entrance animations ---- */
  @keyframes fadeUp {
    from {
      opacity: 0;
      transform: translateY(14px);
    }
    to {
      opacity: 1;
      transform: translateY(0);
    }
  }

  .site-page {
    animation: fadeUp 0.5s cubic-bezier(0.22, 1, 0.36, 1) both;
  }

  .site-page-title {
    animation: fadeUp 0.5s cubic-bezier(0.22, 1, 0.36, 1) 0.05s both;
  }

  .site-page-updated {
    animation: fadeUp 0.4s cubic-bezier(0.22, 1, 0.36, 1) 0.1s both;
  }

  .site-page-body {
    animation: fadeUp 0.5s cubic-bezier(0.22, 1, 0.36, 1) 0.15s both;
  }

  .page-not-found,
  .page-placeholder {
    animation: fadeUp 0.5s cubic-bezier(0.22, 1, 0.36, 1) both;
  }

  @media (prefers-reduced-motion: reduce) {
    .site-page,
    .site-page-title,
    .site-page-updated,
    .site-page-body,
    .page-not-found,
    .page-placeholder {
      animation: none !important;
    }
  }
</style>
