// app-update: answers the mobile app's "is there a newer web build?" check.
//
// POST /app-update   (the @capgo/capacitor-updater plugin sends this; `updateUrl` in the app's capacitor.config.ts)
//   body: { version_name, version_build, platform, ... }
//     version_name   the web build running now ("builtin" = the one shipped in the store build)
//     version_build  the native app's version, e.g. "1.2.0"
//     defaultChannel "builtin-<unix seconds>": when the web code inside the store build was committed
//                    (the app's capacitor.config.ts; we have no channels, so the field carries this)
//   200 { version, url, checksum }            a newer build is available
//   200 { error: 'no_new_version_available' } up to date, or this app is too old for it
//
// What is current is volumes' app-bundles/manifest.json, written by scripts/publish-ota.mjs:
//   { "version": "5.2.0-ota.ab12cd3", "path": "5.2.0-ota.ab12cd3.zip", "checksum": "<sha256 of the zip>", "min_native": "1.0.0",
//     "commit_time": 1765467538 }   (unix seconds the build's code was committed; older manifests have none)
// Delete manifest.json (or set "disabled": true) to stop offering updates.

import { serve } from 'https://deno.land/std@0.168.0/http/server.ts';
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.33.1';

const SUPABASE_URL = Deno.env.get('SUPABASE_URL') || '';
const SUPABASE_SERVICE_ROLE_KEY = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') || '';
const service = createClient(SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY, { auth: { persistSession: false, autoRefreshToken: false } });

const BUCKET = 'app-bundles';
const SIGNED_URL_SECONDS = 60 * 60;

const corsHeaders = {
	'Access-Control-Allow-Origin': '*',
	'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
};
const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { ...corsHeaders, 'Content-Type': 'application/json' } });
const upToDate = (message: string) => json({ error: 'no_new_version_available', message });

// "1.10.0" > "1.9.2": compare dotted numbers, missing parts count as 0.
const compareVersions = (a: string, b: string) => {
	const x = a.split(/[.+-]/).map((n) => parseInt(n, 10) || 0);
	const y = b.split(/[.+-]/).map((n) => parseInt(n, 10) || 0);
	for (let i = 0; i < Math.max(x.length, y.length); i++) {
		const d = (x[i] ?? 0) - (y[i] ?? 0);
		if (d !== 0) return d;
	}
	return 0;
};

// True when the store build's web code ("builtin-<unix seconds>") is as new as the update's, or newer.
const shipsSameOrNewer = (channel: unknown, updateTime: unknown) => {
	const shipped = /^builtin-(\d+)$/.exec(String(channel ?? ''));
	const update = Number(updateTime);
	return !!shipped && Number.isFinite(update) && update > 0 && Number(shipped[1]) >= update;
};

serve(async (req) => {
	if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders });
	if (req.method !== 'POST') return json({ error: 'method_not_allowed' }, 405);

	try {
		const { version_name, version_build, defaultChannel } = await req.json();

		const { data: file, error: manifestError } = await service.storage.from(BUCKET).download('manifest.json');
		if (manifestError || !file) return upToDate('No update published');
		const manifest = JSON.parse(await file.text());

		if (manifest.disabled || !manifest.version || !manifest.path) return upToDate('Updates are paused');
		if (version_name === manifest.version) return upToDate('Already up to date');

		// Native changes need a store release: never hand a build to an app that is too old for it.
		if (manifest.min_native && compareVersions(String(version_build ?? '0'), manifest.min_native) < 0) {
			return upToDate('This update needs a newer version of the app');
		}

		// A fresh install, or an app just updated from the store, runs the web code it shipped with. Never move it
		// back to an update made from older code. (A phone already on an update gets whatever is current, so
		// publishing an older commit still rolls those back.) Store builds without the time get the update.
		if (version_name === 'builtin' && shipsSameOrNewer(defaultChannel, manifest.commit_time)) {
			return upToDate('The app already has this code or newer');
		}

		const { data: signed, error: signError } = await service.storage.from(BUCKET).createSignedUrl(manifest.path, SIGNED_URL_SECONDS);
		if (signError || !signed?.signedUrl) throw signError ?? new Error('no signed url');

		// SUPABASE_URL is the internal kong address; the phone needs the public one.
		const publicBase = (Deno.env.get('SUPABASE_PUBLIC_URL') || SUPABASE_URL).replace(/\/$/, '');
		const url = signed.signedUrl.startsWith('http') ? signed.signedUrl.replace(SUPABASE_URL, publicBase) : `${publicBase}/storage/v1${signed.signedUrl}`;

		return json({ version: manifest.version, url, checksum: manifest.checksum });
	} catch (error) {
		console.error(error);
		return json({ error: 'server_error', message: 'Unable to check for updates' }, 500);
	}
});
