import adapter from '@sveltejs/adapter-node';

/** @type {import('@sveltejs/kit').Config} */
const config = {
	kit: {
		adapter: adapter({
			precompress: true
		}),
		csrf: {
			checkOrigin: false
		},
		// Only our own scripts run, and the ones they load (captcha, analytics):
		// markup that slips past the sanitizer can't.
		csp: {
			mode: 'nonce',
			directives: {
				'script-src': ['self', 'strict-dynamic'],
				'worker-src': ['self', 'blob:'],
				'object-src': ['none'],
				'base-uri': ['self'],
				'frame-ancestors': ['none']
			}
		}
	},
	vitePlugin: {
		dynamicCompileOptions: ({ filename }) =>
			filename.includes('node_modules') ? undefined : { runes: true }
	}
};

export default config;
