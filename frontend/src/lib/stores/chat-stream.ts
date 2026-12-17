import { writable, derived, get } from 'svelte/store';
import { browser } from '$app/environment';
import { currentUser } from './auth.js';
import { listenToUserStream } from './user-stream.js';

interface ChatEvent {
  type: string;
  data: Record<string, unknown>;
}

const events = writable<ChatEvent[]>([]);

let stopListening: (() => void) | null = null;

export const chatEvents = derived(events, ($e) => $e);

// User-scoped realtime events. Despite the store's name, these are DM
// traffic plus direct-post notifications for the profile's Direct tab.
const CHAT_EVENT_TYPES = [
  'chat.new_message',
  'chat.read',
  'chat.reaction_added',
  'chat.reaction_removed',
  'chat.typing',
  'direct.new_post',
];

/** Pass chat events from the user stream on as `chat-event` window events. */
export function connectChatStream(apiBase: string): void {
  if (!browser) return;
  stopListening ??= listenToUserStream(apiBase, {
    events: Object.fromEntries(
      CHAT_EVENT_TYPES.map((type) => [type, (event: MessageEvent) => handleChatEvent(type, event)]),
    ),
  });
}

export function disconnectChatStream(): void {
  stopListening?.();
  stopListening = null;
}

function handleChatEvent(eventType: string, event: MessageEvent): void {
  try {
    const data = JSON.parse(event.data);
    window.dispatchEvent(
      new CustomEvent('chat-event', {
        detail: { type: eventType, data },
      })
    );
    // A `chat.new_message` is the DM arrival ping — different
    // sound from the generic notification bell so the user can
    // distinguish at a glance. Direct-post broadcasts ride the
    // same channel but use the notification sound since they're
    // not really "chat".
    //
    // Skip echoes of our own sends: the server broadcasts the
    // new message to every participant, including the sender,
    // so without this check we'd chime on messages we ourselves
    // just typed.
    if (eventType === 'chat.new_message') {
      const viewer = get(currentUser);
      const senderId =
        (data?.sender as { id?: string } | undefined)?.id ??
        (data?.sender_id as string | undefined);
      if (viewer && senderId && viewer.id === senderId) {
        // Our own echo — no sound.
      } else {
        const messageId = (data?.id ?? (data?.message as { id?: string } | undefined)?.id) as
          | string
          | undefined;
        import('./sound.js').then((m) =>
          m.playMessageSound(messageId ? `message:${messageId}` : undefined),
        );
      }
    }
  } catch {
    // Ignore malformed events
  }
}
