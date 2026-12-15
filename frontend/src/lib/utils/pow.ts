// Proof-of-Work challenge solver
// Finds a nonce such that SHA-256(challenge + nonce) starts with `difficulty` zero bits

import { api } from '$lib/api/client.js';

interface PowChallenge {
  challenge: string;
  difficulty: number;
}

interface PowSolution {
  challenge: string;
  nonce: number;
}

async function sha256(message: string): Promise<Uint8Array> {
  const encoder = new TextEncoder();
  const data = encoder.encode(message);
  const hash = await crypto.subtle.digest('SHA-256', data);
  return new Uint8Array(hash);
}

function hasLeadingZeroBits(hash: Uint8Array, bits: number): boolean {
  const fullBytes = Math.floor(bits / 8);
  const remainingBits = bits % 8;

  for (let i = 0; i < fullBytes; i++) {
    if (hash[i] !== 0) return false;
  }

  if (remainingBits > 0) {
    const mask = 0xff << (8 - remainingBits);
    if ((hash[fullBytes] & mask) !== 0) return false;
  }

  return true;
}

async function solvePow(challenge: PowChallenge): Promise<PowSolution> {
  let nonce = 0;
  const batchSize = 1000;

  while (true) {
    for (let i = 0; i < batchSize; i++) {
      const hash = await sha256(challenge.challenge + nonce);
      if (hasLeadingZeroBits(hash, challenge.difficulty)) {
        return { challenge: challenge.challenge, nonce };
      }
      nonce++;
    }
    // Yield to main thread between batches
    await new Promise((resolve) => setTimeout(resolve, 0));
  }
}

/**
 * Fetch and solve a challenge, as fields to spread into an auth request body.
 * Call it on submit, for every attempt: a challenge works once and expires
 * after five minutes, so one solved on page load fails slow typists and retries.
 */
export async function powFields(): Promise<{ pow_prefix?: string; pow_nonce?: string }> {
  try {
    const { challenge, nonce } = await solvePow(
      await api.get<PowChallenge>('/api/v1/auth/pow-challenge')
    );
    return { pow_prefix: challenge, pow_nonce: String(nonce) };
  } catch {
    // The server decides whether a missing solution matters.
    return {};
  }
}
