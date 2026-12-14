<script lang="ts">
  import PushOptIn from '$lib/components/notification/PushOptIn.svelte';
  import { onMount } from 'svelte';
  import type { Notification } from '$lib/api/types.js';
  import { getNotifications, markAllNotificationsRead } from '$lib/api/notifications.js';
  import { setNotifications, markRead, markAllLocal } from '$lib/stores/notifications.js';
  import { markNotificationRead } from '$lib/api/notifications.js';
  import NotificationItem from '$lib/components/notification/NotificationItem.svelte';
  import FollowRequestsCard from '$lib/components/notification/FollowRequestsCard.svelte';
  import { SEGMENTS, groupNotifications, type NotificationGroup, type SegmentId } from '$lib/notifications/group.js';
  import Tabs from '$lib/components/ui/Tabs.svelte';
  import Skeleton from '$lib/components/ui/Skeleton.svelte';
  import InfiniteScroll from '$lib/components/ui/InfiniteScroll.svelte';
  import { instanceName } from '$lib/stores/instance.js';
  import { t } from '$lib/stores/i18n.js';

  let items: Notification[] = $state([]);
  let loading = $state(true);
  let loadingMore = $state(false);
  let hasMore = $state(true);
  let cursor: string | null = $state(null);
  let activeTab = $state<SegmentId>('all');

  let tabs = $derived([
    { id: 'all', label: $t('notifications.tab_all') },
    { id: 'mentions', label: $t('notifications.tab_mentions') },
    { id: 'activity', label: $t('notifications.tab_activity') },
    { id: 'updates', label: $t('notifications.tab_updates') },
  ]);

  let sections = $derived(groupNotifications(items));

  async function loadNotifications(reset = false) {
    if (reset) {
      items = [];
      cursor = null;
      hasMore = true;
      loading = true;
    } else {
      loadingMore = true;
    }

    try {
      const types = SEGMENTS[activeTab];
      const params: Parameters<typeof getNotifications>[0] = {};
      if (cursor) params.cursor = cursor;
      // Follow requests live in their own card above the list.
      if (types) params.types = types;
      else params.exclude_types = ['follow_request'];

      const result = await getNotifications(params);
      // Backend now returns {data, next_cursor, prev_cursor}. Older
      // builds returned a bare array — keep that fallback so a
      // mid-deploy stale frontend doesn't break.
      const data: Notification[] = Array.isArray(result) ? result : (result as any).data || [];
      const nextCursor: string | null = Array.isArray(result)
        ? (data.length > 0 ? data[data.length - 1]?.id : null)
        : (result as any).next_cursor ?? null;
      if (reset) {
        items = data;
        setNotifications(data);
      } else {
        // Defense-in-depth dedupe — the new server pagination shouldn't
        // emit the boundary row twice, but a duplicate id in the {#each}
        // block crashes Svelte, and we'd rather drop a row than render
        // nothing.
        const seen = new Set(items.map((n) => n.id));
        const fresh = data.filter((n) => !seen.has(n.id));
        items = [...items, ...fresh];
      }
      cursor = nextCursor;
      hasMore = nextCursor !== null;
    } catch {
      // Handle error silently
    } finally {
      loading = false;
      loadingMore = false;
    }
  }

  async function handleMarkAllRead() {
    try {
      await markAllNotificationsRead();
      items = items.map((n) => ({ ...n, read: true }));
      // markAllLocal (rather than setNotifications) so the read-all
      // also broadcasts to sibling tabs — see cross-tab sync in
      // stores/notifications.ts (issue #8).
      markAllLocal();
    } catch {
      // Handle error silently
    }
  }

  // Entering the notifications page is the user's "I saw it" signal
  // — clear the badge immediately so the counter in the sidebar /
  // topbar is current without requiring an explicit "mark all read"
  // click. Individual items stay visually "unread" (primary-soft
  // background) until the user clicks them so they can still spot
  // new arrivals; the server-side unread flag flips so the bell
  // doesn't re-light on refresh.
  async function clearOnEntry() {
    // Drop the bell badge to 0 immediately (server catches up below),
    // but DON'T flip the visible rows to read — they stay highlighted
    // (tinted row + unread dot) until the user clicks them, so new
    // arrivals are still spottable this session. The server-side flag
    // flips so the bell doesn't re-light on refresh.
    markAllLocal();
    try {
      await markAllNotificationsRead();
    } catch {
      /* Local badge state already cleared; next load re-syncs from DB. */
    }
  }

  // The row is a real <a href>, so the browser handles navigation; this only
  // flips the unread bit, for every notification folded into the row.
  async function handleGroupClick(group: NotificationGroup) {
    const unread = group.members.filter((n) => !n.read);
    if (unread.length === 0) return;
    const ids = new Set(unread.map((n) => n.id));
    items = items.map((n) => (ids.has(n.id) ? { ...n, read: true } : n));
    for (const n of unread) markRead(n.id);
    await Promise.allSettled(unread.map((n) => markNotificationRead(n.id)));
  }

  onMount(async () => {
    await loadNotifications(true);
    // Fire the badge clear after the list is visible so the
    // pre-existing unread styling flashes once, then settles.
    clearOnEntry();
  });

  // Reload when tab changes (not on initial mount)
  let prevTab = $state(activeTab);
  $effect(() => {
    if (activeTab !== prevTab) {
      prevTab = activeTab;
      loadNotifications(true);
    }
  });

  let hasUnread = $derived(items.some((n) => !n.read));
</script>

<svelte:head>
  <title>{$t('notifications.title')} - {$instanceName}</title>
</svelte:head>

<div class="notifications-page">
  <div class="notifications-header">
    <h1 class="notifications-title">{$t('notifications.title')}</h1>
    <div class="notifications-actions">
      {#if hasUnread}
        <button class="btn btn-ghost btn-sm" type="button" onclick={handleMarkAllRead}>
          <span class="material-symbols-outlined" aria-hidden="true">done_all</span>
          {$t('notifications.mark_all_as_read')}
        </button>
      {/if}
      <a
        class="notifications-settings"
        href="/settings/notifications"
        aria-label={$t('notifications.settings')}
        title={$t('notifications.settings')}
      >
        <span class="material-symbols-outlined" aria-hidden="true">settings</span>
      </a>
    </div>
  </div>

  <PushOptIn variant="banner" />

  <FollowRequestsCard />

  <Tabs {tabs} bind:active={activeTab} stickyTop="calc(var(--header-height) + var(--notifications-head-h))">
    {#if loading}
      <div class="notifications-skeleton">
        {#each Array(6) as _}
          <div class="notification-skeleton-item">
            <Skeleton width="32px" height="32px" rounded />
            <div class="notification-skeleton-body">
              <Skeleton width="28px" height="28px" rounded />
              <div class="notification-skeleton-text">
                <Skeleton width="80%" height="14px" />
                <Skeleton width="50%" height="12px" />
              </div>
            </div>
          </div>
        {/each}
      </div>
    {:else if items.length === 0}
      <div class="notifications-empty">
        <div class="notifications-empty-icon" aria-hidden="true">
          <svg width="30" height="30" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round">
            <path d="M18 8A6 6 0 0 0 6 8c0 7-3 9-3 9h18s-3-2-3-9" />
            <path d="M13.73 21a2 2 0 0 1-3.46 0" />
          </svg>
        </div>
        <h2 class="notifications-empty-title">{$t('notifications.caught_up')}</h2>
        <p class="empty-text">{$t(`notifications.empty_${activeTab}`)}</p>
      </div>
    {:else}
      {#each sections as section (section.id)}
        <section class="notifications-section" aria-labelledby="notif-section-{section.id}">
          <h2 class="notifications-section-title" id="notif-section-{section.id}">
            {$t(`notifications.section_${section.id}`)}
          </h2>
          <div class="notifications-list">
            {#each section.groups as group (group.key)}
              <NotificationItem
                notification={group.lead}
                {group}
                onclick={() => handleGroupClick(group)}
              />
            {/each}
          </div>
        </section>
      {/each}
      <InfiniteScroll
        onLoadMore={() => loadNotifications(false)}
        loading={loadingMore}
        {hasMore}
      />
    {/if}
  </Tabs>
</div>

<style>
  .notifications-page {
    max-width: var(--feed-max-width);
    margin: 0 auto;
  }

  .notifications-page {
    /* Height of the pinned title row; the tab bar pins right below it. */
    --notifications-head-h: 56px;
  }

  /* Title and "Mark all as read" stay in view with the tabs. */
  .notifications-header {
    position: sticky;
    inset-block-start: var(--header-height);
    z-index: var(--z-sticky);
    display: flex;
    align-items: center;
    justify-content: space-between;
    box-sizing: border-box;
    height: var(--notifications-head-h);
    margin-block-end: 0;
    background: var(--color-surface-base, var(--color-bg));
  }

  .notifications-title {
    font-size: var(--text-xl);
    font-weight: 700;
    color: var(--color-text);
  }

  .notifications-actions {
    display: flex;
    align-items: center;
    gap: var(--space-1);
  }

  .notifications-actions .btn {
    display: inline-flex;
    align-items: center;
    gap: var(--space-1);
  }

  .notifications-actions .material-symbols-outlined {
    font-size: 18px;
  }

  .notifications-settings {
    display: grid;
    place-items: center;
    width: 36px;
    height: 36px;
    border-radius: var(--radius-full);
    color: var(--color-text-secondary);
  }

  .notifications-settings:hover {
    background: var(--color-surface);
    color: var(--color-text);
  }

  .notifications-section + .notifications-section {
    margin-block-start: var(--space-5);
  }

  .notifications-section-title {
    font-size: var(--text-xs);
    font-weight: 700;
    letter-spacing: 0.06em;
    text-transform: uppercase;
    color: var(--color-text-tertiary);
    margin-block: var(--space-4) var(--space-2);
    padding-inline: var(--space-1);
  }

  .notifications-list {
    display: flex;
    flex-direction: column;
    background: var(--color-surface-container-lowest, var(--color-surface));
    border: 1px solid var(--color-border);
    border-radius: var(--radius-lg);
    overflow: hidden;
  }

  /* Hairline separator between notification rows so a long list reads
     as a structured timeline instead of a wall of similar cards.
     `:not(:last-child)` keeps the bottom edge clean against the
     wrapper's own border. */
  .notifications-list :global(.notification-item:not(:last-child)) {
    border-block-end: 1px solid var(--color-border);
    border-radius: 0;
  }

  .notifications-empty {
    display: flex;
    flex-direction: column;
    align-items: center;
    text-align: center;
    padding: var(--space-16) var(--space-4);
  }

  .notifications-empty-icon {
    width: 72px;
    height: 72px;
    border-radius: var(--radius-full);
    display: grid;
    place-items: center;
    color: var(--color-primary);
    background: var(--color-secondary-container);
    box-shadow: 0 8px 24px rgba(var(--color-primary-rgb), 0.12);
    margin-block-end: var(--space-5);
  }

  .notifications-empty-title {
    font-size: var(--text-lg);
    font-weight: 700;
    color: var(--color-text);
    margin-block-end: var(--space-2);
  }

  .empty-text {
    font-size: var(--text-sm);
    color: var(--color-text-tertiary);
    max-width: 320px;
    line-height: 1.55;
  }

  .notifications-skeleton {
    display: flex;
    flex-direction: column;
    gap: var(--space-2);
  }

  .notification-skeleton-item {
    display: flex;
    gap: var(--space-3);
    padding: var(--space-3) var(--space-4);
  }

  .notification-skeleton-body {
    display: flex;
    gap: var(--space-3);
    flex: 1;
  }

  .notification-skeleton-text {
    display: flex;
    flex-direction: column;
    gap: var(--space-2);
    flex: 1;
  }
</style>
