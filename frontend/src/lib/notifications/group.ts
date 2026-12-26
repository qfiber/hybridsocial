import type { Notification } from '$lib/api/types.js';

// The notification center's segments (#339). `undefined` types = everything
// except follow requests, which have their own card above the list.
export const SEGMENTS = {
  all: undefined,
  mentions: ['mention', 'mention_everyone', 'reply', 'quote'],
  activity: ['reaction', 'favourite', 'boost', 'follow', 'poll', 'poll_ended', 'update'],
  updates: [
    'moderation_takedown',
    'moderation_sensitive',
    'appeal_approved',
    'appeal_rejected',
    'verification_approved',
    'verification_rejected',
    'group_invite',
    'group_application',
    'page_invite',
    'report',
    'admin',
  ],
} as const;

export type SegmentId = keyof typeof SEGMENTS;

/** One row: the newest notification first, then the rest folded into it. */
export interface NotificationGroup {
  key: string;
  lead: Notification;
  members: Notification[];
}

export type SectionId = 'today' | 'week' | 'earlier';

export interface NotificationSection {
  id: SectionId;
  groups: NotificationGroup[];
}

// "Many people did X to one thing" collapses; a mention or reply is read on its
// own, except next to its author's reaction (`foldReactionsIntoReplies`).
const GROUPABLE = new Set(['reaction', 'favourite', 'boost', 'follow']);

const DAY_MS = 86_400_000;

const isReaction = (n: Notification) => n.type === 'reaction' || n.type === 'favourite';

export function sectionOf(iso: string, now: Date): SectionId {
  const at = new Date(iso);
  const startOfToday = new Date(now.getFullYear(), now.getMonth(), now.getDate()).getTime();
  if (at.getTime() >= startOfToday) return 'today';
  if (at.getTime() >= startOfToday - 6 * DAY_MS) return 'week';
  return 'earlier';
}

function groupKey(n: Notification, section: SectionId): string | null {
  if (!GROUPABLE.has(n.type)) return null;
  const kind = n.type === 'favourite' ? 'reaction' : n.type;
  if (kind === 'follow') return `${section}:follow`;
  const target = n.post?.id ?? n.target_id;
  return target ? `${section}:${kind}:${target}` : null;
}

/** One person who reacted to a post and replied to it is one row, led by the reply. */
function foldReactionsIntoReplies(groups: NotificationGroup[]): NotificationGroup[] {
  const reactions = new Map<string, NotificationGroup>();
  for (const g of groups) {
    if (isReaction(g.lead) && actorsOf(g).length === 1) {
      reactions.set(`${g.lead.account.id}:${g.lead.target_id}`, g);
    }
  }

  const merged = new Map<NotificationGroup, NotificationGroup>();
  for (const g of groups) {
    if (g.lead.type !== 'reply') continue;
    // Replies stored before 2026-12 point at the post that was replied to.
    const post = g.lead.post?.parent_id ?? g.lead.target_id;
    const key = `${g.lead.account.id}:${post}`;
    const reaction = reactions.get(key);
    if (!reaction) continue;
    reactions.delete(key);
    const row = { ...g, members: [...g.members, ...reaction.members] };
    // At the place of the newer of the two.
    const [first, second] = groups.indexOf(g) < groups.indexOf(reaction) ? [g, reaction] : [reaction, g];
    merged.set(first, row);
    merged.set(second, { ...row, members: [] });
  }

  return groups.map((g) => merged.get(g) ?? g).filter((g) => g.members.length > 0);
}

/** The reaction folded into a reply's row, if there is one. */
export function foldedReaction(group: NotificationGroup | undefined): Notification | undefined {
  return group?.lead.type === 'reply' ? group.members.find(isReaction) : undefined;
}

/**
 * Splits newest-first notifications into Today / This week / Earlier and,
 * within a section, folds same-kind activity on the same post (or follows)
 * into one row led by the newest. A person's reaction joins their reply.
 */
export function groupNotifications(items: Notification[], now = new Date()): NotificationSection[] {
  const sections = new Map<SectionId, NotificationGroup[]>();
  const byKey = new Map<string, NotificationGroup>();

  for (const n of items) {
    const section = sectionOf(n.created_at, now);
    const key = groupKey(n, section);
    const existing = key ? byKey.get(key) : undefined;

    if (existing) {
      existing.members.push(n);
      continue;
    }

    const group: NotificationGroup = { key: key ?? n.id, lead: n, members: [n] };
    if (key) byKey.set(key, group);
    if (!sections.has(section)) sections.set(section, []);
    sections.get(section)!.push(group);
  }

  return (['today', 'week', 'earlier'] as const)
    .filter((id) => sections.has(id))
    .map((id) => ({ id, groups: foldReactionsIntoReplies(sections.get(id)!) }));
}

/** The distinct people behind a row, newest first (one person can react twice). */
export function actorsOf(group: NotificationGroup): Notification['account'][] {
  const seen = new Set<string>();
  return group.members
    .map((m) => m.account)
    .filter((a) => !seen.has(a.id) && (seen.add(a.id), true));
}
