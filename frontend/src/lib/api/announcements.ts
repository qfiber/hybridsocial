import { api } from './client.js';
import type { Announcement } from './types.js';

export function getAnnouncements(): Promise<Announcement[]> {
  return api.get('/api/v1/announcements');
}

/** Hides it for the signed-in account on every device. */
export function dismissAnnouncement(id: string): Promise<void> {
  return api.post(`/api/v1/announcements/${id}/dismiss`);
}
