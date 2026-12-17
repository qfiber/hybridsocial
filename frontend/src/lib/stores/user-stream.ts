// The tab's one connection to `/streaming/user`, which carries every event for
// the signed-in person. Opens with the first listener, closes with the last.

export interface UserStreamListener {
  events: Record<string, (event: MessageEvent) => void>;
  onopen?: () => void;
  onerror?: () => void;
}

const listeners = new Set<UserStreamListener>();
let source: EventSource | null = null;
let url = '';
let retryTimer: ReturnType<typeof setTimeout> | null = null;
let attempts = 0;

export function isUserStreamOpen(): boolean {
  return source?.readyState === EventSource.OPEN;
}

/** Returns the function that stops listening. */
export function listenToUserStream(apiBase: string, listener: UserStreamListener): () => void {
  listeners.add(listener);
  if (listeners.size === 1) {
    url = `${apiBase}/api/v1/streaming/user`;
    window.addEventListener('online', reconnectUserStream);
    reconnectUserStream();
  } else if (source) {
    attach(source, listener);
    if (isUserStreamOpen()) listener.onopen?.();
  }

  return () => {
    if (!listeners.delete(listener)) return;
    for (const [type, handler] of Object.entries(listener.events)) {
      source?.removeEventListener(type, handler as EventListener);
    }
    if (listeners.size === 0) {
      window.removeEventListener('online', reconnectUserStream);
      close();
    }
  };
}

/** Dial again now instead of waiting out the backoff. */
export function reconnectUserStream(): void {
  attempts = 0;
  dial();
}

function attach(target: EventSource, listener: UserStreamListener): void {
  for (const [type, handler] of Object.entries(listener.events)) {
    target.addEventListener(type, handler as EventListener);
  }
}

function dial(): void {
  close();
  if (listeners.size === 0) return;

  try {
    source = new EventSource(url, { withCredentials: true });
  } catch {
    return; // Unsupported or blocked.
  }
  for (const listener of listeners) attach(source, listener);

  source.onopen = () => {
    attempts = 0;
    for (const listener of listeners) listener.onopen?.();
  };

  // The browser's own retry gives up for good on an HTTP error, such as a 502
  // while the server restarts, so we dial again ourselves: 1s, 2s, 4s, up to 30s.
  source.onerror = () => {
    close();
    retryTimer = setTimeout(dial, Math.min(30_000, 1000 * 2 ** attempts));
    attempts += 1;
    for (const listener of listeners) listener.onerror?.();
  };
}

function close(): void {
  if (retryTimer) clearTimeout(retryTimer);
  retryTimer = null;
  source?.close();
  source = null;
}
