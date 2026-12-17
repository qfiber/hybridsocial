<script lang="ts">
  import { onMount, tick, type Component } from 'svelte';

  // Stands in for a dialog that opens on a window event: downloads it on the
  // first one, then hands that event over. `soon` downloads it a little after
  // the page has settled, for dialogs most people open; `now` shows it at once.
  let {
    event,
    load,
    soon = false,
    now = false,
  }: {
    event: string;
    load: () => Promise<{ default: Component }>;
    soon?: boolean;
    now?: boolean;
  } = $props();

  let Dialog = $state.raw<Component | null>(null);

  onMount(() => {
    let latest: Event | null = null;

    async function open(e: Event) {
      const loading = latest !== null;
      latest = e;
      if (loading) return;
      try {
        const loaded = (await load()).default;
        window.removeEventListener(event, open);
        Dialog = loaded;
        await tick();
        window.dispatchEvent(new CustomEvent(event, { detail: (latest as CustomEvent).detail }));
      } catch {
        // The root layout has told the person; the next try starts over.
        latest = null;
      }
    }

    window.addEventListener(event, open);
    if (now) {
      load().then(
        (m) => {
          // Not if someone opened it meanwhile: open() is about to show it.
          if (latest) return;
          window.removeEventListener(event, open);
          Dialog = m.default;
        },
        () => {},
      );
    }
    const timer = soon ? setTimeout(() => load().catch(() => {}), 4000) : undefined;
    return () => {
      window.removeEventListener(event, open);
      clearTimeout(timer);
    };
  });
</script>

{#if Dialog}<Dialog />{/if}
