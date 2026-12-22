import type { Notification } from '$lib/api/types.js';

// The notification center's segments (#339). `undefined` types = everything
// except follow requests, which have their own card above the list.
export const SEGMENTS = {
  all: undefined,
  mentions: ['mention', 'mention_everyone', 'reply', 'quote'],
  activity: ['reaction', 'favourite', 'boost', 'follow', 'poll', 'poll_ended', 'update'],
  updates: [
    'moderation_takedown',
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

// Only "many people did X to one thing" collapses; a mention or reply is
// always read on its own.
const GROUPABLE = new Set(['reaction', 'favourite', 'boost', 'follow']);

const DAY_MS = 86_400_000;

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

/**
 * Splits newest-first notifications into Today / This week / Earlier and,
 * within a section, folds same-kind activity on the same post (or follows)
 * into one row led by the newest.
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
    .map((id) => ({ id, groups: sections.get(id)! }));
}

/** The distinct people behind a row, newest first (one person can react twice). */
export function actorsOf(group: NotificationGroup): Notification['account'][] {
  const seen = new Set<string>();
  return group.members
    .map((m) => m.account)
    .filter((a) => !seen.has(a.id) && (seen.add(a.id), true));
}
