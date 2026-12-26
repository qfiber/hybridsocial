import { api } from './client.js';

// A moderation takedown the current user owns — surfaced so they can see
// why their content was removed and appeal it before the 60-day purge.
// Contract mirrors AppealController.serialize_takedown/1.
export type TakedownTargetType = 'group' | 'page' | 'post' | 'post_sensitive' | 'media' | 'account_badge';
export type TakedownStatus = 'active' | 'appealed' | 'restored' | 'purged';

export interface Takedown {
  id: string;
  target_type: TakedownTargetType;
  target_id: string;
  reason: string | null;
  category: string | null;
  status: TakedownStatus;
  /** ISO timestamp after which an un-appealed takedown is permanently purged. */
  purge_after: string | null;
  created_at: string;
  /** The newest appeal against it, if any. */
  appeal?: TakedownAppeal;
}

// The appeal row created by POST /takedowns/:id/appeal (Appeal serializer).
export interface TakedownAppeal {
  id: string;
  identity_id: string;
  action_type: string;
  reason: string | null;
  status: string;
  reviewed_by: string | null;
  reviewed_at: string | null;
  response: string | null;
  takedown_id: string | null;
  created_at: string;
}

export async function getMyTakedowns(): Promise<Takedown[]> {
  const [takedowns, appeals] = await Promise.all([
    api.get<{ data: Takedown[] }>('/api/v1/takedowns', { limit: '100' }),
    // Only adds the moderators' answers; the list stands without it.
    api.get<{ data: TakedownAppeal[] }>('/api/v1/appeals', { limit: '100' }).catch(() => ({ data: [] })),
  ]);
  // Appeals come newest first.
  return takedowns.data.map((td) => ({ ...td, appeal: appeals.data.find((a) => a.takedown_id === td.id) }));
}

export function appealTakedown(id: string, reason: string): Promise<TakedownAppeal> {
  return api
    .post<{ data: TakedownAppeal }>(`/api/v1/takedowns/${id}/appeal`, { reason })
    .then((r) => r.data);
}
