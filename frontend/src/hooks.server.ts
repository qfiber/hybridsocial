import type { HandleServerError, Handle } from '@sveltejs/kit';
import { themeStyle } from '$lib/utils/theme-vars.js';

// Don't preload fonts here: they'd all load, every alphabet of every font, when a
// page needs one or two. The CSS picks those.
export const handle: Handle = async ({ event, resolve }) => {
	const response = await resolve(event, {
		// app.html's placeholders; the root layout's load has set locals.theme by now
		transformPageChunk: ({ html }) => {
			const theme = event.locals.theme;
			const mode = theme?.mode === 'dark' || theme?.mode === 'light' ? theme.mode : 'auto';
			return html
				.replace('%hs.mode%', mode)
				.replace('%hs.theme%', () => (theme ? themeStyle(theme) : ''));
		}
	});
	return response;
};

export const handleError: HandleServerError = ({ error, event }) => {
	console.error('[SvelteKit Error]', event.url.pathname, error);
	return {
		message: 'An unexpected error occurred.',
		code: 'UNKNOWN'
	};
};
