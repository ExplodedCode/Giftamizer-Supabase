// "Request my data" exports (Settings > Privacy). See
// volumes/db/giftamizer/0022-data-exports.sql for the table, bucket and
// daily schedule.
//
// POST /export/request  (signed-in user)
//   Collects the user's own data (through RLS, with their own token),
//   records a `processing` export, and builds the ZIP part(s) in the
//   background. Only one export can be in progress per user.
// POST /export/cleanup  (service role only, called daily by pg_cron)
//   Deletes expired exports, fails stuck ones, and removes stray files.

import { Application, Router } from 'https://deno.land/x/oak@v12.6.1/mod.ts';
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.33.1';

import { collectExportData } from './collect.ts';
import { buildExport, ExportFile, failExport } from './build.ts';

declare const EdgeRuntime: { waitUntil?: (promise: Promise<unknown>) => void } | undefined;

const SUPABASE_URL = Deno.env.get('SUPABASE_URL') || '';
const SUPABASE_ANON_KEY = Deno.env.get('SUPABASE_ANON_KEY') || '';
const SUPABASE_SERVICE_ROLE_KEY = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') || '';

const clientOptions = { auth: { persistSession: false, autoRefreshToken: false } };
const service = createClient(SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY, clientOptions);

// An export still `processing` after this long has died (the worker limit in
// main/index.ts is 15 minutes).
const STALE_AFTER_MS = 30 * 60 * 1000;
const ALREADY_PROCESSING = 'Your data is already being prepared. We will let you know when it is ready.';

class HttpError extends Error {
	constructor(public status: number, message: string) {
		super(message);
	}
}

const bearerToken = (request: any): string | undefined => request.headers.get('authorization')?.match(/^Bearer (.+)$/i)?.[1];

const handleError = (context: any, error: unknown) => {
	if (error instanceof HttpError) {
		context.response.status = error.status;
		context.response.body = { message: error.message };
		return;
	}

	// Don't return database / storage details to the caller.
	console.error(error);
	context.response.status = 500;
	context.response.body = { message: 'Unable to prepare your data' };
};

// Constant-time comparison, so the cleanup key can't be guessed byte by byte.
const safeEqual = (a: string, b: string) => {
	const x = new TextEncoder().encode(a);
	const y = new TextEncoder().encode(b);
	let diff = x.length ^ y.length;
	for (let i = 0; i < Math.max(x.length, y.length); i++) diff |= (x[i] ?? 0) ^ (y[i] ?? 0);
	return diff === 0;
};

const runInBackground = async (work: Promise<unknown>) => {
	const task = work.catch((error) => console.error('export background task:', error));
	if (typeof EdgeRuntime !== 'undefined' && EdgeRuntime?.waitUntil) EdgeRuntime.waitUntil(task);
	else await task; // no background tasks: finish before responding (the client polls either way)
};

// Fails exports stuck in `processing` (optionally for one user) and removes their files.
const failStaleExports = async (userId?: string) => {
	let query = service
		.from('data_exports')
		.select('id, files')
		.eq('status', 'processing')
		.lt('created_at', new Date(Date.now() - STALE_AFTER_MS).toISOString());
	if (userId) query = query.eq('user_id', userId);
	const { data, error } = await query;
	if (error) throw error;
	for (const row of data ?? []) await failExport(service, row.id, (row.files ?? []) as ExportFile[], 'Timed out');
	return data?.length ?? 0;
};

// --- Cleanup -----------------------------------------------------------------

const listAll = async (prefix: string) => {
	const entries: any[] = [];
	for (let offset = 0; ; offset += 1000) {
		const { data, error } = await service.storage.from('exports').list(prefix, { limit: 1000, offset, sortBy: { column: 'name', order: 'asc' } });
		if (error) throw error;
		entries.push(...(data ?? []));
		if (!data || data.length < 1000) return entries;
	}
};

const removeFiles = async (paths: string[]) => {
	for (let i = 0; i < paths.length; i += 100) {
		const { error } = await service.storage.from('exports').remove(paths.slice(i, i + 100));
		if (error) throw error;
	}
};

const cleanup = async () => {
	const failed = await failStaleExports();

	// Expired exports: remove their files, then the rows. (The rows' delete
	// trigger also asks storage to delete the files; those calls just 404.)
	const { data: expired, error: expiredError } = await service.from('data_exports').select('id, files').lte('expires_at', new Date().toISOString());
	if (expiredError) throw expiredError;
	const expiredPaths = (expired ?? []).flatMap((row: any) => ((row.files ?? []) as ExportFile[]).map((f) => f.path));
	await removeFiles(expiredPaths);
	for (let i = 0; i < (expired ?? []).length; i += 100) {
		const ids = expired!.slice(i, i + 100).map((row: any) => row.id);
		const { error } = await service.from('data_exports').delete().in('id', ids);
		if (error) throw error;
	}

	// Stray files: anything in the bucket that no export row lists, e.g. a
	// part uploaded just before a worker died, or a trigger delete that failed.
	const strays: string[] = [];
	for (const userFolder of await listAll('')) {
		if (userFolder.id) {
			strays.push(userFolder.name); // a file at the top level
			continue;
		}
		const exportFolders = await listAll(userFolder.name);
		const ids = exportFolders.filter((f) => !f.id).map((f) => f.name);
		const { data: rows, error } = ids.length ? await service.from('data_exports').select('id, status, files').in('id', ids) : { data: [], error: null };
		if (error) throw error;
		const rowsById = new Map<string, any>((rows ?? []).map((row: any) => [row.id as string, row]));

		for (const folder of exportFolders) {
			const prefix = `${userFolder.name}/${folder.name}`;
			if (folder.id) {
				strays.push(prefix); // a file directly in the user folder
				continue;
			}
			const row = rowsById.get(folder.name);
			if (row?.status === 'processing') continue; // still being built
			const known = new Set(((row?.files ?? []) as ExportFile[]).map((f) => f.path));
			for (const file of await listAll(prefix)) {
				const path = `${prefix}/${file.name}`;
				if (!known.has(path)) strays.push(path);
			}
		}
	}
	await removeFiles(strays);

	return { failed, expired: expired?.length ?? 0, expired_files: expiredPaths.length, stray_files: strays.length };
};

// --- Routes ------------------------------------------------------------------

const router = new Router();
router
	.post('/export/request', async (context) => {
		try {
			const token = bearerToken(context.request);
			if (!token) throw new HttpError(401, 'Unauthorized');

			// Also rejects the anon key, which is a valid JWT but has no user.
			const { data: auth, error: authError } = await service.auth.getUser(token);
			if (authError || !auth?.user) throw new HttpError(401, 'Unauthorized');
			const userId = auth.user.id;

			// One export in progress per user. Stuck ones don't count.
			await failStaleExports(userId);
			const { data: active, error: activeError } = await service.from('data_exports').select('id').eq('user_id', userId).eq('status', 'processing').limit(1);
			if (activeError) throw activeError;
			if (active?.length) throw new HttpError(409, ALREADY_PROCESSING);

			const { data: row, error: insertError } = await service.from('data_exports').insert({ user_id: userId }).select().single();
			if (insertError) {
				// data_exports_one_processing: another request got there first
				if (insertError.code === '23505') throw new HttpError(409, ALREADY_PROCESSING);
				throw insertError;
			}

			// Read the data now, through RLS, while the caller's token is known
			// to be valid. The slow part (images, ZIP, upload) uses the service
			// role in the background; it only fetches images for rows read here.
			let collected;
			try {
				const userClient = createClient(SUPABASE_URL, SUPABASE_ANON_KEY, { ...clientOptions, global: { headers: { Authorization: `Bearer ${token}` } } });
				collected = await collectExportData(userClient, userId, row);
			} catch (error) {
				await failExport(service, row.id, [], error instanceof Error ? error.message : String(error));
				throw error;
			}

			await runInBackground(buildExport(service, row, collected));

			context.response.status = 202;
			context.response.body = row;
		} catch (error) {
			handleError(context, error);
		}
	})
	.post('/export/cleanup', async (context) => {
		try {
			// Reachable through Kong too, so it must check the key itself.
			const token = bearerToken(context.request);
			if (!token || !SUPABASE_SERVICE_ROLE_KEY || !safeEqual(token, SUPABASE_SERVICE_ROLE_KEY)) throw new HttpError(401, 'Unauthorized');

			const result = await cleanup();
			console.log('export cleanup:', result);
			context.response.body = result;
		} catch (error) {
			handleError(context, error);
		}
	});

const app = new Application();
app.use(router.routes());
app.use(router.allowedMethods());

await app.listen({ port: 8000 });
