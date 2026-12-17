<script lang="ts">
  import { onMount } from 'svelte';
  import { browser } from '$app/environment';
  import { beforeNavigate } from '$app/navigation';
  import { page } from '$app/state';
  import { cookieConsent } from '$lib/stores/consent.js';
  import { getInstanceInfo } from '$lib/api/instance.js';

  interface AnalyticsConfig {
    provider: string;
    site_id: string;
    host: string;
  }

  let config: AnalyticsConfig | null = $state(null);
  let consented = $state(false);
  let injected = $state(false);

  cookieConsent.subscribe((v) => (consented = v));

  onMount(async () => {
    try {
      const info = page.data.instance ?? (await getInstanceInfo());
      if (info.analytics) {
        config = info.analytics as AnalyticsConfig;
      }
    } catch {
      // Non-critical
    }
  });

  // Outside scripts could read passwords, reset links and admin data there.
  const PRIVATE_PAGES = ['/admin', '/authorize', '/login', '/register', '/recover', '/reset-password', '/confirm-email-change', '/auth'];

  const isPrivate = (path: string) =>
    PRIVATE_PAGES.some((p) => path === p || path.startsWith(`${p}/`));

  // A script that has loaded can't be taken out again, so leave with a full load.
  beforeNavigate(({ to, cancel, willUnload }) => {
    if (injected && !willUnload && to && isPrivate(to.url.pathname)) {
      cancel();
      window.location.href = to.url.href;
    }
  });

  $effect(() => {
    if (isPrivate(page.url.pathname)) return;
    if (browser && consented && config && !injected && config.site_id) {
      injectAnalytics(config);
      injected = true;
    }
  });

  function injectAnalytics(c: AnalyticsConfig) {
    switch (c.provider) {
      case 'google':
        injectGoogle(c.site_id);
        break;
      case 'plausible':
        injectPlausible(c.host);
        break;
      case 'matomo':
        injectMatomo(c.host, c.site_id);
        break;
      case 'umami':
        injectUmami(c.host, c.site_id);
        break;
      case 'rybbit':
        injectRybbit(c.host, c.site_id);
        break;
    }
  }

  function injectGoogle(measurementId: string) {
    const script = document.createElement('script');
    script.async = true;
    script.src = `https://www.googletagmanager.com/gtag/js?id=${encodeURIComponent(measurementId)}`;
    document.head.appendChild(script);

    // Not an inline script: the content security policy refuses those.
    const w = window as unknown as { dataLayer: unknown[] };
    w.dataLayer = w.dataLayer || [];
    function gtag(..._args: unknown[]) {
      // gtag.js only reads `arguments` objects, not arrays.
      // eslint-disable-next-line prefer-rest-params
      w.dataLayer.push(arguments);
    }
    gtag('js', new Date());
    gtag('config', measurementId);
  }

  function injectPlausible(host: string) {
    const domain = window.location.hostname;
    const src = host
      ? `${host.replace(/\/$/, '')}/js/plausible.js`
      : 'https://plausible.io/js/plausible.js';

    const script = document.createElement('script');
    script.async = true;
    script.defer = true;
    script.dataset.domain = domain;
    script.src = src;
    document.head.appendChild(script);
  }

  function injectMatomo(host: string, siteId: string) {
    const url = host.replace(/\/$/, '');

    const w = window as unknown as { _paq: unknown[][] };
    w._paq = w._paq || [];
    w._paq.push(
      ['trackPageView'],
      ['enableLinkTracking'],
      ['setTrackerUrl', `${url}/matomo.php`],
      ['setSiteId', siteId]
    );

    const script = document.createElement('script');
    script.async = true;
    script.src = `${url}/matomo.js`;
    document.head.appendChild(script);
  }

  function injectUmami(host: string, websiteId: string) {
    const src = host
      ? `${host.replace(/\/$/, '')}/script.js`
      : 'https://cloud.umami.is/script.js';

    const script = document.createElement('script');
    script.async = true;
    script.defer = true;
    script.dataset.websiteId = websiteId;
    script.src = src;
    document.head.appendChild(script);
  }

  function injectRybbit(host: string, siteId: string) {
    const src = `${host.replace(/\/$/, '')}/api/script.js`;

    const script = document.createElement('script');
    script.async = true;
    script.defer = true;
    script.dataset.siteId = siteId;
    script.src = src;
    document.head.appendChild(script);
  }
</script>
