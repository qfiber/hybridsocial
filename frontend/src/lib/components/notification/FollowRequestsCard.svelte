<script lang="ts">
  // Follow requests get their own place above the notification list (#339):
  // they need an answer, unlike the rest. Hidden when there are none.
  import { onMount } from 'svelte';
  import { api } from '$lib/api/client.js';
  import { addToast } from '$lib/stores/toast.js';
  import { t } from '$lib/stores/i18n.js';
  import Avatar from '$lib/components/ui/Avatar.svelte';

  // The API nests the requester under `account` (Mastodon-style).
  interface FollowRequest {
    id: string;
    account: { handle: string; acct?: string; display_name: string | null; avatar_url: string | null };
  }

  const SHOWN = 3;

  let requests = $state<FollowRequest[]>([]);
  let processingId = $state<string | null>(null);

  onMount(async () => {
    try {
      const res = await api.get<FollowRequest[]>('/api/v1/accounts/follow_requests');
      requests = Array.isArray(res) ? res : [];
    } catch {
      /* The card just stays hidden; the settings page still lists them. */
    }
  });

  async function decide(request: FollowRequest, verb: 'authorize' | 'reject') {
    processingId = request.id;
    const handle = request.account.acct || request.account.handle;
    try {
      await api.post(`/api/v1/follow_requests/${request.id}/${verb}`);
      requests = requests.filter((r) => r.id !== request.id);
      addToast($t(verb === 'authorize' ? 'settings.requests_approved' : 'settings.requests_declined', { handle }), 'success');
    } catch {
      addToast($t('settings.requests_failed'), 'error');
    } finally {
      processingId = null;
    }
  }
</script>

{#if requests.length > 0}
  <section class="requests-card" aria-labelledby="follow-requests-title">
    <header class="requests-head">
      <h2 id="follow-requests-title" class="requests-title">
        <span class="material-symbols-outlined" aria-hidden="true">person_add</span>
        {$t('notifications.follow_requests')}
        <span class="requests-count">{requests.length}</span>
      </h2>
      {#if requests.length > SHOWN}
        <a class="requests-all" href="/settings/follow-requests">{$t('notifications.follow_requests_all')}</a>
      {/if}
    </header>

    <ul class="requests-list">
      {#each requests.slice(0, SHOWN) as request (request.id)}
        {@const a = request.account}
        {@const handle = a.acct || a.handle}
        <li class="request-row">
          <a class="request-who" href="/@{handle}">
            <Avatar src={a.avatar_url} name={a.display_name || handle} size="sm" />
            <span class="request-names">
              <span class="request-name">{a.display_name || handle}</span>
              <span class="request-handle">@{handle}</span>
            </span>
          </a>
          <div class="request-actions">
            <button
              type="button"
              class="btn btn-primary btn-sm"
              disabled={processingId === request.id}
              onclick={() => decide(request, 'authorize')}
            >
              {$t('settings.requests_approve')}
            </button>
            <button
              type="button"
              class="btn btn-ghost btn-sm"
              disabled={processingId === request.id}
              onclick={() => decide(request, 'reject')}
            >
              {$t('settings.requests_decline')}
            </button>
          </div>
        </li>
      {/each}
    </ul>
  </section>
{/if}

<style>
  .requests-card {
    margin-block-end: var(--space-4);
    padding: var(--space-4);
    border: 1px solid var(--color-border);
    border-radius: var(--radius-lg);
    background: color-mix(in srgb, var(--color-info) 6%, var(--color-surface-container-lowest, var(--color-surface)));
  }

  .requests-head {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: var(--space-3);
    margin-block-end: var(--space-3);
  }

  .requests-title {
    display: flex;
    align-items: center;
    gap: var(--space-2);
    font-size: var(--text-base);
    font-weight: 700;
    color: var(--color-text);
  }

  .requests-title .material-symbols-outlined {
    font-size: 20px;
    color: var(--color-info);
  }

  .requests-count {
    min-width: 22px;
    padding: 0 var(--space-2);
    border-radius: var(--radius-full);
    background: var(--color-info);
    color: #fff;
    font-size: var(--text-xs);
    line-height: 22px;
    text-align: center;
  }

  .requests-all {
    font-size: var(--text-sm);
    font-weight: 600;
    color: var(--color-primary);
    text-decoration: none;
    white-space: nowrap;
  }

  .requests-all:hover {
    text-decoration: underline;
  }

  .requests-list {
    list-style: none;
    margin: 0;
    padding: 0;
    display: flex;
    flex-direction: column;
    gap: var(--space-3);
  }

  .request-row {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: var(--space-3);
    flex-wrap: wrap;
  }

  .request-who {
    display: flex;
    align-items: center;
    gap: var(--space-3);
    min-width: 0;
    color: inherit;
    text-decoration: none;
  }

  .request-names {
    display: flex;
    flex-direction: column;
    min-width: 0;
  }

  .request-name {
    font-size: var(--text-sm);
    font-weight: 600;
    color: var(--color-text);
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .request-handle {
    font-size: var(--text-xs);
    color: var(--color-text-tertiary);
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .request-actions {
    display: flex;
    gap: var(--space-2);
    flex-shrink: 0;
  }
</style>
