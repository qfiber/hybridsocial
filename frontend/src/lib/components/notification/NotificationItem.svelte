<script lang="ts">
  import type { Notification } from '$lib/api/types.js';
  import { relativeTime } from '$lib/utils/time.js';
  import DisplayName from '$lib/components/DisplayName.svelte';
  import Avatar from '$lib/components/ui/Avatar.svelte';
  import { actorsOf, foldedReaction, type NotificationGroup } from '$lib/notifications/group.js';
  import { premiumCatalog, ensurePremiumCatalog } from '$lib/stores/reaction-catalog.js';
  import { t } from '$lib/stores/i18n.js';

  // Canonical 7 default reactions — must match PostActions/ReactionPicker.
  // Maps the backend `reaction_type` shortcode to the emoji glyph so
  // the notification row can show the actual reaction the actor left
  // instead of a generic thumbs-up icon.
  const REACTION_EMOJI: Record<string, string> = {
    like: '\u{1F44D}',
    love: '\u{2764}\u{FE0F}',
    angry: '\u{1F621}',
    sad: '\u{1F622}',
    lol: '\u{1F602}',
  };

  // Premium reactions arrive as `:shortcode:` from the backend. Resolve
  // them through the shared catalog the rest of the app uses; without
  // it, premium types render as bare text.
  ensurePremiumCatalog();

  let {
    notification,
    group,
    onclick,
  }: {
    notification: Notification;
    // Set when several notifications fold into this row.
    group?: NotificationGroup;
    onclick?: (notification: Notification) => void;
  } = $props();

  let actors = $derived(group ? actorsOf(group) : [notification.account]);
  let unread = $derived(group ? group.members.some((m) => !m.read) : !notification.read);

  // Resolve the destination URL up front so the wrapping element can
  // be a real <a href>. That preserves the browser's native handling
  // of ctrl/cmd-click (new tab) and shift-click (new window), which a
  // div+goto() can't replicate.
  let targetHref = $derived.by(() => {
    switch (notification.type) {
      case 'follow':
      case 'follow_request':
        // A folded follow row has no single profile to open.
        return actors.length > 1 ? null : `/@${notification.account.handle}`;
      case 'reaction':
      case 'boost':
      case 'favourite':
      case 'mention':
      case 'mention_everyone':
      case 'reply':
      case 'quote':
      case 'update':
      case 'poll':
      case 'poll_ended':
        if (notification.post) return `/post/${notification.post.id}`;
        if (notification.target_id && notification.target_type === 'post') {
          return `/post/${notification.target_id}`;
        }
        return null;
      case 'group_invite':
        if (notification.target_type === 'group' && notification.target_id) {
          return `/groups/${notification.target_id}`;
        }
        return notification.post ? `/groups/${notification.post.id}` : null;
      case 'page_invite':
        if (notification.target_type === 'page' && notification.target_id) {
          return `/pages/${notification.target_id}`;
        }
        return null;
      case 'moderation_takedown':
      case 'moderation_sensitive':
      case 'appeal_approved':
      case 'appeal_rejected':
        return '/settings/moderation';
      case 'verification_approved':
      case 'verification_rejected':
        return '/settings/account';
      default:
        return null;
    }
  });

  let timeAgo = $derived(relativeTime(notification.created_at));
  let actorName = $derived(notification.account.display_name || notification.account.handle);
  let others = $derived(actors.length - 1);

  // Types that read as a sentence without an actor in front.
  const ACTORLESS = new Set(['poll', 'poll_ended', 'moderation_takedown', 'moderation_sensitive', 'appeal_approved', 'appeal_rejected', 'verification_approved', 'verification_rejected']);
  let showActor = $derived(!ACTORLESS.has(notification.type));
  let action = $derived.by(() => {
    if (targetHref !== '/settings/moderation') return '';
    return $t(notification.type.startsWith('appeal_') ? 'notifications.appeal_answer_action' : 'notifications.appeal_action');
  });

  type ReactionGlyph =
    | { kind: 'emoji'; emoji: string }
    | { kind: 'image'; url: string; alt: string };

  // A reply whose author also reacted shows both: the reaction and the reply's text.
  let reaction = $derived(foldedReaction(group));

  let reactionGlyph: ReactionGlyph | null = $derived.by(() => {
    const source = reaction ?? notification;
    if (source.type !== 'reaction' || !source.reaction_type) return null;
    const code = source.reaction_type;
    if (REACTION_EMOJI[code]) return { kind: 'emoji', emoji: REACTION_EMOJI[code] };
    // Premium shortcodes arrive in either `:fire:` or bare `fire` form
    // depending on caller; the catalog is keyed without the colons.
    const key = code.startsWith(':') && code.endsWith(':') ? code.slice(1, -1) : code;
    const glyph = $premiumCatalog.get(key);
    if (glyph?.character) return { kind: 'emoji', emoji: glyph.character };
    if (glyph?.image_url) return { kind: 'image', url: glyph.image_url, alt: key };
    return null;
  });

  const DESCRIPTION_KEYS: Record<string, string> = {
    follow: 'notifications.desc_follow',
    follow_request: 'notifications.desc_follow_request',
    favourite: 'notifications.desc_reaction',
    reaction: 'notifications.desc_reaction',
    boost: 'notifications.desc_boost',
    mention: 'notifications.desc_mention',
    mention_everyone: 'notifications.desc_mention_everyone',
    reply: 'notifications.desc_reply',
    quote: 'notifications.desc_quote',
    poll: 'notifications.desc_poll_ended',
    poll_ended: 'notifications.desc_poll_ended',
    update: 'notifications.desc_update',
    group_invite: 'notifications.desc_group_invite',
    group_application: 'notifications.desc_group_application',
    page_invite: 'notifications.desc_page_invite',
    report: 'notifications.desc_report',
    admin: 'notifications.desc_admin',
    moderation_takedown: 'notifications.desc_moderation_takedown',
    moderation_sensitive: 'notifications.desc_moderation_sensitive',
    appeal_approved: 'notifications.desc_appeal_approved',
    appeal_rejected: 'notifications.desc_appeal_rejected',
    verification_approved: 'notifications.desc_verification_approved',
    verification_rejected: 'notifications.desc_verification_rejected',
  };

  let description = $derived(
    $t(
      reaction
        ? 'notifications.desc_reaction_reply'
        : (DESCRIPTION_KEYS[notification.type] ?? 'notifications.desc_other')
    )
  );
  let othersText = $derived(
    others > 0
      ? $t(others === 1 ? 'notifications.and_others_one' : 'notifications.and_others_other', { count: others })
      : ''
  );

  // One icon per kind, Material Symbols like the rest of the app.
  const ICONS: Record<string, string> = {
    follow: 'person_add',
    follow_request: 'person_add',
    favourite: 'favorite',
    reaction: 'add_reaction',
    boost: 'repeat',
    mention: 'alternate_email',
    mention_everyone: 'alternate_email',
    reply: 'reply',
    quote: 'format_quote',
    poll: 'bar_chart',
    poll_ended: 'bar_chart',
    update: 'edit',
    group_invite: 'group_add',
    group_application: 'group',
    page_invite: 'flag',
    report: 'report',
    admin: 'shield_person',
    moderation_takedown: 'gavel',
    moderation_sensitive: 'gavel',
    appeal_approved: 'gavel',
    appeal_rejected: 'gavel',
    verification_approved: 'verified',
    verification_rejected: 'cancel',
  };
  let icon = $derived(ICONS[notification.type] ?? 'notifications');

  // A tone per kind; tokens come from app.css so dark mode follows.
  let tone = $derived.by(() => {
    switch (notification.type) {
      case 'follow':
      case 'follow_request':
      case 'group_invite':
      case 'page_invite':
        return 'info';
      case 'favourite':
      case 'moderation_takedown':
      case 'appeal_rejected':
      case 'verification_rejected':
        return 'danger';
      case 'reaction':
      case 'report':
      case 'moderation_sensitive':
        return 'warning';
      case 'boost':
      case 'appeal_approved':
      case 'verification_approved':
        return 'success';
      case 'mention':
      case 'mention_everyone':
      case 'reply':
      case 'quote':
        return 'primary';
      default:
        return 'neutral';
    }
  });

  let label = $derived(
    [showActor ? actorName : '', othersText, description, action, timeAgo].filter(Boolean).join(' ')
  );

  // Mark-read fires on every click; modifier-clicks open elsewhere but the
  // user has still seen it. Don't preventDefault, so ctrl/shift-click work.
  function handleClick() {
    onclick?.(notification);
  }

  // The inner author link's own click would otherwise bubble up to the row.
  function stopBubble(e: MouseEvent | KeyboardEvent) {
    e.stopPropagation();
  }
</script>

{#snippet body()}
  <span class="notification-icon tone-{tone}" aria-hidden="true">
    {#if reactionGlyph?.kind === 'emoji'}
      <span class="reaction-emoji">{reactionGlyph.emoji}</span>
    {:else if reactionGlyph?.kind === 'image'}
      <img class="reaction-image" src={reactionGlyph.url} alt="" />
    {:else}
      <span class="material-symbols-outlined">{icon}</span>
    {/if}
  </span>

  <div class="notification-body">
    {#if showActor}
      <div class="notification-actors">
        {#each actors.slice(0, 5) as actor (actor.id)}
          <span class="notification-actor-avatar">
            <Avatar src={actor.avatar_url} name={actor.display_name || actor.handle} size="sm" />
          </span>
        {/each}
        {#if actors.length > 5}
          <span class="notification-actor-more">+{actors.length - 5}</span>
        {/if}
      </div>
    {/if}

    <p class="notification-text">
      {#if showActor}
        <a href="/@{notification.account.handle}" class="notification-actor-name" onclick={stopBubble}><DisplayName name={actorName} emojis={notification.account.emojis} /></a>
        {#if othersText}<span class="notification-others">{othersText}</span>{/if}
      {/if}
      {description}
    </p>

    {#if notification.post}
      {@const post = notification.post}
      {@const text = (post.content ?? '').replace(/\s+/g, ' ').trim()}
      {@const firstMedia = post.media_attachments?.[0]}
      {@const thumbSrc = firstMedia?.preview_url || firstMedia?.url || null}
      {#if text}
        <p class="notification-preview">{text}</p>
      {:else if firstMedia && thumbSrc && (firstMedia.type === 'image' || firstMedia.type === 'gifv')}
        <img class="notification-thumb" src={thumbSrc} alt="" />
      {:else if firstMedia && thumbSrc && firstMedia.type === 'video'}
        <span class="notification-thumb notification-thumb-wrap">
          <img src={thumbSrc} alt="" />
          <span class="material-symbols-outlined notification-thumb-icon">play_arrow</span>
        </span>
      {:else if firstMedia}
        <span class="notification-thumb notification-thumb-fallback">
          <span class="material-symbols-outlined notification-thumb-icon">
            {firstMedia.type === 'audio' ? 'graphic_eq' : 'attach_file'}
          </span>
        </span>
      {/if}
    {/if}

    {#if action}
      <!-- The whole row is the link, so this is a button in looks only. -->
      <span class="btn btn-primary btn-sm notification-action">{action}</span>
    {/if}
  </div>

  <div class="notification-meta">
    <time class="notification-time" datetime={notification.created_at}>{timeAgo}</time>
    {#if unread}
      <span class="notification-unread-dot" role="img" aria-label={$t('notifications.unread')}></span>
    {/if}
  </div>
{/snippet}

{#if targetHref}
  <a class="notification-item" class:unread href={targetHref} onclick={handleClick} aria-label={label}>
    {@render body()}
  </a>
{:else}
  <div class="notification-item notification-item-static" class:unread aria-label={label}>
    {@render body()}
  </div>
{/if}

<style>
  .notification-item {
    position: relative;
    display: flex;
    align-items: flex-start;
    gap: var(--space-3);
    padding: var(--space-4);
    cursor: pointer;
    transition: background var(--transition-fast);
    /* Kill the ~300ms mobile tap delay so a tap navigates instantly. */
    touch-action: manipulation;
    color: inherit;
    text-decoration: none;
  }

  .notification-item:hover {
    text-decoration: none;
    background: var(--color-surface);
  }

  .notification-item-static {
    cursor: default;
  }

  .notification-item:focus-visible {
    outline: 2px solid var(--color-primary);
    outline-offset: -2px;
  }

  /* Unread: a tint plus an inline-start accent bar and a dot, so the state
     never rests on colour alone. */
  .notification-item.unread {
    background: color-mix(in srgb, var(--color-primary) 5%, transparent);
  }

  .notification-item.unread::before {
    content: '';
    position: absolute;
    inset-block: var(--space-3);
    inset-inline-start: 0;
    width: 3px;
    border-start-end-radius: var(--radius-full);
    border-end-end-radius: var(--radius-full);
    background: var(--color-primary);
  }

  .notification-item.unread:hover {
    background: color-mix(in srgb, var(--color-primary) 9%, transparent);
  }

  .notification-icon {
    --tone: var(--color-text-secondary);
    flex-shrink: 0;
    width: 36px;
    height: 36px;
    border-radius: var(--radius-full);
    display: grid;
    place-items: center;
    color: var(--tone);
    background: color-mix(in srgb, var(--tone) 14%, transparent);
  }

  .notification-icon .material-symbols-outlined {
    font-size: 20px;
  }

  .tone-primary { --tone: var(--color-primary); }
  .tone-info { --tone: var(--color-info); }
  .tone-success { --tone: var(--color-success); }
  .tone-warning { --tone: var(--color-warning); }
  .tone-danger { --tone: var(--color-danger); }

  .reaction-emoji {
    font-size: 18px;
    line-height: 1;
  }

  .reaction-image {
    width: 20px;
    height: 20px;
    object-fit: contain;
  }

  .notification-body {
    flex: 1;
    min-width: 0;
    display: flex;
    flex-direction: column;
    gap: var(--space-2);
  }

  .notification-actors {
    display: flex;
    align-items: center;
  }

  /* Overlapping avatars; the ring in the row colour separates them. */
  .notification-actor-avatar {
    display: inline-flex;
    border-radius: var(--radius-full);
    box-shadow: 0 0 0 2px var(--color-surface-container-lowest, var(--color-bg));
  }

  .notification-actor-avatar + .notification-actor-avatar {
    margin-inline-start: -8px;
  }

  .notification-actor-more {
    margin-inline-start: var(--space-2);
    font-size: var(--text-xs);
    font-weight: 600;
    color: var(--color-text-secondary);
  }

  .notification-text {
    font-size: var(--text-sm);
    color: var(--color-text);
    line-height: 1.45;
  }

  .notification-actor-name {
    font-weight: 700;
    color: var(--color-text);
    text-decoration: none;
  }

  .notification-actor-name:hover {
    text-decoration: underline;
  }

  .notification-others {
    font-weight: 600;
  }

  /* The post being talked about, as a quiet quote under the sentence. */
  .notification-preview {
    font-size: var(--text-sm);
    color: var(--color-text-secondary);
    line-height: 1.45;
    padding-inline-start: var(--space-3);
    border-inline-start: 2px solid var(--color-border);
    display: -webkit-box;
    -webkit-line-clamp: 2;
    line-clamp: 2;
    -webkit-box-orient: vertical;
    overflow: hidden;
    overflow-wrap: anywhere;
  }

  .notification-thumb {
    display: inline-block;
    width: 48px;
    height: 48px;
    border-radius: var(--radius-md);
    object-fit: cover;
    background: var(--color-surface-container, var(--color-surface));
    overflow: hidden;
  }

  .notification-thumb-wrap {
    position: relative;
  }

  .notification-thumb-wrap img {
    width: 100%;
    height: 100%;
    object-fit: cover;
    display: block;
  }

  .notification-thumb-icon {
    position: absolute;
    inset: 0;
    margin: auto;
    color: white;
    font-size: 18px;
    text-shadow: 0 0 6px rgba(0, 0, 0, 0.6);
    width: 18px;
    height: 18px;
    line-height: 1;
  }

  .notification-thumb-fallback {
    display: inline-flex;
    align-items: center;
    justify-content: center;
  }

  .notification-thumb-fallback .notification-thumb-icon {
    position: static;
    color: var(--color-text-secondary);
    text-shadow: none;
  }

  .notification-action {
    align-self: flex-start;
  }

  .notification-meta {
    flex-shrink: 0;
    display: flex;
    flex-direction: column;
    align-items: flex-end;
    gap: var(--space-2);
  }

  .notification-time {
    font-size: var(--text-xs);
    color: var(--color-text-tertiary);
    white-space: nowrap;
  }

  .notification-unread-dot {
    width: 8px;
    height: 8px;
    border-radius: var(--radius-full);
    background: var(--color-primary);
  }
</style>