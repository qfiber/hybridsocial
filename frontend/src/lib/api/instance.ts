import { api } from './client.js';
import type { InstanceInfo } from './types.js';

export function getInstanceInfo(): Promise<InstanceInfo> {
  return api.get('/api/v1/instance');
}


export interface InstanceDetails {
  version?: string;
  source_url?: string;
  build?: { sha?: string; date?: string };
  translation_enabled?: boolean;
  everyone_mention_enabled?: boolean;
  push_enabled?: boolean;
}

let details: Promise<InstanceDetails> | null = null;

/** Build details and capabilities, asked for once and shared. */
export function getInstanceDetails(): Promise<InstanceDetails> {
  details ??= api.get<InstanceDetails>('/api/v1/instance/info').catch((e) => {
    details = null;
    throw e;
  });
  return details;
}
