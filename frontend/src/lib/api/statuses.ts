import { api, ApiError } from './client.js';
import type { Post, PaginatedResponse } from './types.js';

export interface CreatePostRequest {
  content: string;
  visibility?: Post['visibility'];
  sensitive?: boolean;
  spoiler_text?: string;
  language?: string;
  parent_id?: string;
  quote_id?: string;
  media_ids?: string[];
  poll?: {
    options: string[];
    expires_in: number;
    multiple?: boolean;
  };
}

// Posts that may have been saved without us hearing back. Sending the same one
// again reuses its key, so the server doesn't publish it twice.
const unconfirmed = new Map<string, string>();

/** `fingerprint` tells a retry from a new post, if `data` differs on every try. */
export async function createPost(
  data: CreatePostRequest | Record<string, unknown>,
  fingerprint = JSON.stringify(data),
): Promise<Post> {
  const key = unconfirmed.get(fingerprint) ?? crypto.randomUUID();
  unconfirmed.set(fingerprint, key);
  try {
    const post = await api.request<Post>('POST', '/api/v1/statuses', {
      body: data,
      headers: { 'Idempotency-Key': key },
    });
    unconfirmed.delete(fingerprint);
    return post;
  } catch (err) {
    // A clear refusal ends the attempt. 409 means it is still being saved, and
    // a 5xx may come from a proxy after the post was saved.
    if (err instanceof ApiError && err.status < 500 && err.status !== 409) {
      unconfirmed.delete(fingerprint);
    }
    throw err;
  }
}

export function getPost(id: string): Promise<Post> {
  return api.get(`/api/v1/statuses/${id}`);
}

export function getPostsByIds(ids: string[]): Promise<Post[]> {
  return api.post('/api/v1/statuses/by_ids', { ids });
}

export function editPost(id: string, data: { content?: string; sensitive?: boolean; spoiler_text?: string; media_ids?: string[]; markdown?: boolean }): Promise<Post> {
  return api.put(`/api/v1/statuses/${id}`, data);
}

export function deletePost(id: string): Promise<void> {
  return api.delete(`/api/v1/statuses/${id}`);
}

export interface TranslatedStatus {
  /** Translated body as plain text. */
  content: string;
  detected_source_language: string | null;
  /** Backend that produced it, e.g. "libretranslate" / "deepl". */
  provider: string;
}

/** Translate a post's body into `targetLang` (a BCP-47 / ISO-639 code). */
export function translateStatus(id: string, targetLang: string): Promise<TranslatedStatus> {
  return api.post(`/api/v1/statuses/${id}/translate`, { target_lang: targetLang });
}

export function getPostContext(
  id: string,
  opts?: { mediaId?: string | null; after?: string },
): Promise<{ ancestors: Post[]; descendants: Post[]; next?: string | null }> {
  // mediaId === null → only post-level replies (target_media_id IS NULL)
  // mediaId === string → only replies pinned to that media
  // omitted → the thread, a page at a time: pass `next` as `after` for more
  const params: Record<string, string> = {};
  if (opts && 'mediaId' in opts) {
    params.media_id = opts.mediaId === null ? 'none' : (opts.mediaId as string);
  } else {
    params.limit = '100';
    if (opts?.after) params.after = opts.after;
  }
  return api.get(`/api/v1/statuses/${id}/context`, params);
}

/** Adds a page of replies. A real reply replaces its "removed" placeholder. */
export function mergeReplies(have: Post[], page: Post[]): Post[] {
  const byId = new Map(have.map((p) => [p.id, p]));
  for (const p of page) if (!p.tombstone || !byId.has(p.id)) byId.set(p.id, p);
  return [...byId.values()];
}

export function boostPost(id: string): Promise<Post> {
  return api.post(`/api/v1/statuses/${id}/boost`);
}

export function unboostPost(id: string): Promise<Post> {
  return api.post(`/api/v1/statuses/${id}/unboost`);
}

export function reactToPost(id: string, emoji: string): Promise<Post> {
  return api.post(`/api/v1/statuses/${id}/react`, { emoji });
}

export function removeReaction(id: string): Promise<Post> {
  return api.post(`/api/v1/statuses/${id}/unreact`);
}

export function bookmarkPost(id: string): Promise<Post> {
  return api.post(`/api/v1/statuses/${id}/bookmark`);
}

export function unbookmarkPost(id: string): Promise<Post> {
  return api.post(`/api/v1/statuses/${id}/unbookmark`);
}

export function pinPost(id: string): Promise<Post> {
  return api.post(`/api/v1/statuses/${id}/pin`);
}

export function unpinPost(id: string): Promise<Post> {
  // Backend routes unpin as DELETE /api/v1/statuses/:id/pin (mirror
  // of POST /api/v1/statuses/:id/pin). A previous build POSTed
  // `/unpin` instead, which 404'd — that's the "Could not update
  // pin" toast users were hitting from the post menu.
  return api.delete(`/api/v1/statuses/${id}/pin`);
}

export function getScheduledPosts(): Promise<Post[]> {
  return api.get('/api/v1/scheduled_statuses');
}

export function updateScheduledPost(id: string, data: { scheduled_at?: string; content?: string; visibility?: string }): Promise<Post> {
  return api.put(`/api/v1/scheduled_statuses/${id}`, data);
}

export function deleteScheduledPost(id: string): Promise<void> {
  return api.delete(`/api/v1/scheduled_statuses/${id}`);
}

export function getAccountStatuses(accountId: string, params?: {
  only_media?: boolean;
  pinned?: boolean;
  cursor?: string;
  exclude_replies?: boolean;
  only_replies?: boolean;
  only_boosts?: boolean;
  include_boosts?: boolean;
  only_direct?: boolean;
  max_id?: string;
}): Promise<Post[]> {
  const query: Record<string, string> = {};
  if (params?.only_media) query.only_media = 'true';
  if (params?.pinned) query.pinned = 'true';
  if (params?.exclude_replies) query.exclude_replies = 'true';
  // Replies only / boost entries ({type: 'boost', account, post}) only.
  if (params?.only_replies) query.only_replies = 'true';
  if (params?.only_boosts) query.only_boosts = 'true';
  // Posts and boost entries together.
  if (params?.include_boosts) query.include_boosts = 'true';
  if (params?.only_direct) query.only_direct = 'true';
  if (params?.cursor) query.max_id = params.cursor;
  if (params?.max_id) query.max_id = params.max_id;
  return api.get(`/api/v1/accounts/${accountId}/statuses`, query);
}
