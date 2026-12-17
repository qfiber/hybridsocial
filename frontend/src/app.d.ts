// See https://svelte.dev/docs/kit/types#app.d.ts
// for information about these interfaces
declare global {
	namespace App {
		// interface Error {}
		interface Locals {
			// The instance's colours, for the first paint (hooks.server.ts).
			theme?: Record<string, unknown> | null;
		}
		// interface PageData {}
		interface PageState {
			// The mobile More sheet is open (shallow routing, BottomTabs.svelte).
			moreSheet?: boolean;
			// The comments sheet is open (shallow routing, CommentsSheet.svelte).
			commentsSheet?: boolean;
		}
		// interface Platform {}
	}
}

export {};
