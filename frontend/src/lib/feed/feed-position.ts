// Where the viewer was in a feed, kept for the session so returning to a
// section (from a notification, another tab, a post) lands on the same post
// instead of the top. In memory only — dropped on a full reload — and keyed
// by the caller (e.g. `profile:alice:posts`).

export interface FeedSpot {
  /** `data-post-id` of the first feed item still in view. */
  entryId: string;
  /** Its distance from the top of the viewport, to land at the same height. */
  offset: number;
  savedAt: number;
}

const MAX_AGE_MS = 30 * 60 * 1000;
const MAX_SPOTS = 30;
const spots = new Map<string, FeedSpot>();

export function readFeedSpot(key: string): FeedSpot | null {
  const spot = spots.get(key);
  if (!spot) return null;
  if (Date.now() - spot.savedAt > MAX_AGE_MS) {
    spots.delete(key);
    return null;
  }
  return spot;
}

export function saveFeedSpot(key: string, spot: Omit<FeedSpot, 'savedAt'> | null): void {
  spots.delete(key);
  if (!spot) return;
  spots.set(key, { ...spot, savedAt: Date.now() });
  // Oldest first in a Map: trim from the front.
  while (spots.size > MAX_SPOTS) {
    const oldest = spots.keys().next().value;
    if (oldest === undefined) break;
    spots.delete(oldest);
  }
}
