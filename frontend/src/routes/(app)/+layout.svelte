<script lang="ts">
  import PublicLayout from '$lib/components/layout/PublicLayout.svelte';
  import { goto } from '$app/navigation';
  import { browser } from '$app/environment';
  import AppLayout from '$lib/components/layout/AppLayout.svelte';
  import ConnectionBanner from '$lib/components/ui/ConnectionBanner.svelte';
  import StaffOtpBanner from '$lib/components/ui/StaffOtpBanner.svelte';
  import { authStore } from '$lib/stores/auth.js';
  import { connectNotificationStream, disconnectNotificationStream, hydrateUnreadCount } from '$lib/stores/notifications.js';
  import { connectChatStream, disconnectChatStream } from '$lib/stores/chat-stream.js';
  import { initSound } from '$lib/stores/sound.js';
  import { initDmUnread } from '$lib/stores/dm-unread.js';
  import { cookieConsent, hasConsented } from '$lib/stores/consent.js';
  import CookieBanner from '$lib/components/ui/CookieBanner.svelte';
  import { syncPushSubscription } from '$lib/utils/push.js';
  import { loadFilters } from '$lib/stores/content-filters.js';
  import LoadOnEvent from '$lib/components/ui/LoadOnEvent.svelte';
  import { installShortcuts } from '$lib/utils/shortcuts.js';
  import { onDestroy } from 'svelte';
  import { page } from '$app/state';

  let { children } = $props();

  let authState = $state({ user: null as any, initialized: false });
  let consented = $state(hasConsented());
  let showOnboarding = $state(false);
  let streamsStarted = false;
  let redirecting = $state(false);

  cookieConsent.subscribe((v) => (consented = v));
  const unsubAuth = authStore.subscribe((s) => (authState = s));

  // A route's server load sets `publicView` when this page may be shown without
  // logging in. If a session cookie exists, hold for auth as usual so a logged-in
  // visitor doesn't get a flash of the logged-out layout.
  let publicView = $derived(page.data.publicView === true);
  let showPublic = $derived(
    publicView && !authState.user && (authState.initialized || !page.data.hasSession),
  );

  // Gate rendering + side-effects on auth being resolved. Until the
  // root layout's initAuth() finishes we don't know whether the user
  // is logged in, so rendering the authed app shell (or connecting
  // SSE streams) just produces 401s and a misleading "Connection
  // lost" banner before the login redirect fires.
  $effect(() => {
    if (!browser || !authState.initialized) return;

    if (!authState.user) {
      if (publicView) return;
      if (!redirecting) {
        redirecting = true;
        goto('/login');
      }
      return;
    }

    if (!streamsStarted) {
      streamsStarted = true;
      const apiBase = import.meta.env.VITE_API_URL || '';
      connectNotificationStream(apiBase);
      hydrateUnreadCount();
      connectChatStream(apiBase);
      initSound();
      initDmUnread();
      syncPushSubscription();
      loadFilters();
      uninstallShortcuts = installShortcuts();

      if (!authState.user.onboarded_at) {
        showOnboarding = true;
      }
    }
  });

  let uninstallShortcuts: (() => void) | null = null;

  onDestroy(() => {
    disconnectNotificationStream();
    disconnectChatStream();
    unsubAuth();
    uninstallShortcuts?.();
  });
</script>

{#if showPublic}
  <!-- No session means no cookies yet, so the consent wall isn't needed here, and
       it would hide the page from visitors and search engines. -->
  <PublicLayout>
    {@render children()}
  </PublicLayout>
{:else if !consented}
  <CookieBanner onaccept={() => consented = true} />
{:else if !authState.initialized || !authState.user}
  <!-- Hold the shell blank until auth is resolved. Rendering authed
       pages before we know the user's status fires off 401s and a
       spurious "Connection lost" banner right before the redirect
       to /login. -->
{:else}
  <ConnectionBanner />
  <!-- Reminds staff who haven't enabled 2FA that the admin panel is
       locked behind it. Self-hides once 2FA is on or for non-staff
       accounts; dismissible per session. -->
  <StaffOtpBanner />
  <AppLayout>
    {@render children()}
  </AppLayout>
  <!-- Opened from anywhere (sidebar, DM→direct-post fallback, group and page
       pages). `now`: the composer also offers to resume an unsaved draft. -->
  <LoadOnEvent
    event="open-composer"
    load={() => import('$lib/components/post/PostComposer.svelte')}
    soon
    now={!!localStorage.getItem('hs_post_draft')}
  />
  <LoadOnEvent event="open-comments" load={() => import('$lib/components/post/CommentsSheet.svelte')} soon />
  <!-- Global step-up challenge: any admin-gated call outside /admin
       (moderation panel on profiles, etc.) that 403s with
       auth.sudo_required lands here so the user can unlock without
       detouring through the admin dashboard. -->
  <LoadOnEvent event="admin-sudo-required" load={() => import('$lib/components/admin/SudoModal.svelte')} />
  <!-- `?` cheat sheet for the global keyboard shortcuts. -->
  <LoadOnEvent event="open-shortcuts-help" load={() => import('$lib/components/ui/KeyboardShortcutsModal.svelte')} />
  {#if showOnboarding}
    {#await import('$lib/components/ui/OnboardingModal.svelte') then { default: OnboardingModal }}
      <OnboardingModal onclose={() => { showOnboarding = false; }} />
    {/await}
  {/if}
{/if}
