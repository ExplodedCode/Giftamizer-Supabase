import { Application, Router } from 'https://deno.land/x/oak@v12.6.1/mod.ts';
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.33.1';

// Powers the Support page (Support.tsx) issue tracker: lists and creates
// issues against a GitHub repo on behalf of the app, using a server-side
// token so users don't need their own GitHub account.
const GITHUB_TOKEN = Deno.env.get('GITHUB_TOKEN');
const GITHUB_OWNER = Deno.env.get('GITHUB_OWNER');
const GITHUB_REPO = Deno.env.get('GITHUB_REPO');

const GITHUB_API_URL = 'https://api.github.com';

// Images pasted into a new issue are saved in this public storage bucket so
// GitHub can show them. It's created by 0029-support-images.sql: anyone can
// read, signed-in users can add files, and nobody can change them via the API.
const IMAGES_BUCKET = 'support-images';
const SUPABASE_URL = Deno.env.get('SUPABASE_URL') || '';
const SUPABASE_ANON_KEY = Deno.env.get('SUPABASE_ANON_KEY') || '';
// SUPABASE_URL is the internal kong address; GitHub needs the public one.
const PUBLIC_URL = (Deno.env.get('SUPABASE_PUBLIC_URL') || SUPABASE_URL).replace(/\/$/, '');
const clientOptions = { auth: { persistSession: false, autoRefreshToken: false } };
// Only used to remove images after an issue fails to be created - there's no
// DELETE policy on the bucket, so the user's own session can't.
const service = createClient(SUPABASE_URL, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') || '', clientOptions);

const IMAGE_EXTENSIONS: Record<string, string> = { 'image/png': 'png', 'image/jpeg': 'jpg', 'image/gif': 'gif', 'image/webp': 'webp' };
const DATA_IMAGE_PATTERN = /data:image\/[a-zA-Z0-9.+-]+;base64,[A-Za-z0-9+/=]+/g;

function isConfigured() {
	return Boolean(GITHUB_TOKEN && GITHUB_OWNER && GITHUB_REPO);
}

function githubHeaders() {
	return {
		Authorization: `Bearer ${GITHUB_TOKEN}`,
		Accept: 'application/vnd.github+json',
		'X-GitHub-Api-Version': '2022-11-28',
		'User-Agent': 'giftamizer-supabase-functions',
	};
}

class HttpError extends Error {
	constructor(public status: number, message: string) {
		super(message);
	}
}

const bearerToken = (request: any): string | undefined => request.headers.get('authorization')?.match(/^Bearer (.+)$/i)?.[1];

/**
 * The Support editor embeds images as base64 data URLs, which GitHub won't
 * show (and which would blow past the 65,536 character issue body limit).
 * Save each one to the public images bucket - as the signed-in user, so the
 * bucket's policies apply - and swap its data URL for the file's public URL.
 * Returns the saved paths so they can be removed if the issue isn't created.
 */
async function saveIssueImages(issueBody: string, token: string | undefined): Promise<{ body: string; paths: string[] }> {
	const dataUrls = [...new Set(issueBody.match(DATA_IMAGE_PATTERN) ?? [])];
	if (dataUrls.length === 0) return { body: issueBody, paths: [] };
	if (!token) throw new HttpError(401, 'Sign in to attach images');

	const userClient = createClient(SUPABASE_URL, SUPABASE_ANON_KEY, { ...clientOptions, global: { headers: { Authorization: `Bearer ${token}` } } });

	const month = new Date().toISOString().slice(0, 7); // YYYY-MM
	let body = issueBody;
	const paths: string[] = [];

	try {
		for (const dataUrl of dataUrls) {
			const [, type, content] = dataUrl.match(/^data:(image\/[^;]+);base64,(.*)$/)!;
			const extension = IMAGE_EXTENSIONS[type.toLowerCase()];
			if (!extension) throw new HttpError(400, `Unsupported image type: ${type}`);

			const path = `${month}/${crypto.randomUUID()}.${extension}`;
			const bytes = Uint8Array.from(atob(content), (char) => char.charCodeAt(0));
			const { error } = await userClient.storage.from(IMAGES_BUCKET).upload(path, bytes, { contentType: type.toLowerCase(), upsert: false });
			if (error) throw error;
			paths.push(path);

			body = body.split(dataUrl).join(`${PUBLIC_URL}/storage/v1/object/public/${IMAGES_BUCKET}/${path}`);
		}
	} catch (error) {
		await removeIssueImages(paths);
		throw error;
	}

	return { body, paths };
}

async function removeIssueImages(paths: string[]) {
	if (paths.length === 0) return;
	const { error } = await service.storage.from(IMAGES_BUCKET).remove(paths);
	if (error) console.error('Failed to remove unused issue images:', error);
}

const router = new Router();
router
	// Cheap check the frontend uses to show/hide the Support nav item -
	// does not call the GitHub API.
	.post('/github/status', (context) => {
		context.response.body = { configured: isConfigured() };
	})
	.post('/github/issues', async (context) => {
		if (!isConfigured()) {
			context.response.status = 501;
			context.response.body = { msg: 'GitHub integration is not configured' };
			return;
		}

		try {
			const res = await fetch(`${GITHUB_API_URL}/repos/${GITHUB_OWNER}/${GITHUB_REPO}/issues?state=open`, {
				headers: githubHeaders(),
			});
			const data = await res.json();

			if (!res.ok) {
				console.error('Failed to list issues:', data);
				context.response.status = res.status;
				context.response.body = data;
				return;
			}

			context.response.body = data;
		} catch (error) {
			console.error(error);
			context.response.status = 500;
			context.response.body = { msg: error.message };
		}
	})
	.post('/github/issues/create', async (context) => {
		if (!isConfigured()) {
			context.response.status = 501;
			context.response.body = { msg: 'GitHub integration is not configured' };
			return;
		}

		try {
			// Note: request body will be streamed to the function as chunks, set limit to 0 to fully read it.
			const result = context.request.body({ type: 'json', limit: 0 });
			const body = await result.value;
			const { title, body: issueBody, labels } = body;

			if (!title || !issueBody) {
				context.response.status = 400;
				context.response.body = { msg: 'title and body are required' };
				return;
			}

			const images = await saveIssueImages(issueBody, bearerToken(context.request));

			const res = await fetch(`${GITHUB_API_URL}/repos/${GITHUB_OWNER}/${GITHUB_REPO}/issues`, {
				method: 'POST',
				headers: { ...githubHeaders(), 'Content-Type': 'application/json' },
				body: JSON.stringify({ title, body: images.body, labels }),
			}).catch(async (error) => {
				await removeIssueImages(images.paths);
				throw error;
			});
			const data = await res.json();

			if (!res.ok) {
				console.error('Failed to create issue:', data);
				await removeIssueImages(images.paths);
				context.response.status = res.status;
				context.response.body = data;
				return;
			}

			context.response.body = data;
		} catch (error) {
			console.error(error);
			context.response.status = error instanceof HttpError ? error.status : 500;
			context.response.body = { msg: error.message };
		}
	});

const app = new Application();
app.use(router.routes());
app.use(router.allowedMethods());

await app.listen({ port: 8000 });
