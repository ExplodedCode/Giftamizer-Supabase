// push: delivers a notification to a user's phones through Firebase Cloud Messaging.
//
// POST /push  { user_id, title, body, action?, image? }
//   Service role only. Called by the on_notification_push trigger (0023, 0027).
//   image is a storage reference, { bucket, path } (feed notifications, 0027). Buckets are private,
//   so it is signed here and sent as a picture: Android shows it as is; iOS needs a notification
//   service extension in the app to download it, and shows the plain notification without one.
//
// Needs FCM_SERVICE_ACCOUNT (the Firebase service-account JSON, one line). When it is
// unset the function does nothing, so the rest of the backend works without push.

import { serve } from 'https://deno.land/std@0.168.0/http/server.ts';
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.33.1';
import * as jose from 'https://deno.land/x/jose@v4.14.4/index.ts';

const SUPABASE_URL = Deno.env.get('SUPABASE_URL') || '';
const SUPABASE_SERVICE_ROLE_KEY = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') || '';
const FCM_SERVICE_ACCOUNT = Deno.env.get('FCM_SERVICE_ACCOUNT') || '';
// SUPABASE_URL is the internal kong address; the phone needs the public one.
const PUBLIC_URL = (Deno.env.get('SUPABASE_PUBLIC_URL') || SUPABASE_URL).replace(/\/$/, '');
// The phone downloads the picture when the notification arrives, which can be a while later
// for a phone that was off.
const IMAGE_URL_SECONDS = 24 * 60 * 60;
const IMAGE_BUCKETS = ['items', 'avatars', 'groups', 'lists'];

const service = createClient(SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY, { auth: { persistSession: false, autoRefreshToken: false } });

// Constant-time comparison, so the service key can't be guessed byte by byte.
const safeEqual = (a: string, b: string) => {
	const x = new TextEncoder().encode(a);
	const y = new TextEncoder().encode(b);
	let diff = x.length ^ y.length;
	for (let i = 0; i < Math.max(x.length, y.length); i++) diff |= (x[i] ?? 0) ^ (y[i] ?? 0);
	return diff === 0;
};

let account: { project_id: string; client_email: string; private_key: string } | null = null;
try {
	if (FCM_SERVICE_ACCOUNT) account = JSON.parse(FCM_SERVICE_ACCOUNT);
} catch (error) {
	console.error('FCM_SERVICE_ACCOUNT is not valid JSON:', error);
}

// Google access tokens last an hour; keep one for 50 minutes.
let cached: { token: string; expires: number } | null = null;
const getAccessToken = async () => {
	if (!account) throw new Error('push is not configured');
	if (cached && cached.expires > Date.now()) return cached.token;

	const key = await jose.importPKCS8(account.private_key, 'RS256');
	const assertion = await new jose.SignJWT({ scope: 'https://www.googleapis.com/auth/firebase.messaging' })
		.setProtectedHeader({ alg: 'RS256', typ: 'JWT' })
		.setIssuer(account.client_email)
		.setAudience('https://oauth2.googleapis.com/token')
		.setIssuedAt()
		.setExpirationTime('1h')
		.sign(key);

	const response = await fetch('https://oauth2.googleapis.com/token', {
		method: 'POST',
		headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
		body: new URLSearchParams({ grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer', assertion }),
	});
	if (!response.ok) throw new Error(`Google token request failed: ${response.status} ${await response.text()}`);
	const { access_token } = await response.json();
	cached = { token: access_token, expires: Date.now() + 50 * 60 * 1000 };
	return access_token as string;
};

// A public, signed URL for a { bucket, path } reference, or undefined. A missing or unsignable
// picture never stops the notification itself.
const signImage = async (image: unknown): Promise<string | undefined> => {
	const { bucket, path } = (image ?? {}) as { bucket?: unknown; path?: unknown };
	if (typeof bucket !== 'string' || typeof path !== 'string' || !IMAGE_BUCKETS.includes(bucket) || !path) return undefined;
	try {
		const { data, error } = await service.storage.from(bucket).createSignedUrl(path, IMAGE_URL_SECONDS);
		if (error || !data?.signedUrl) return undefined;
		return data.signedUrl.startsWith('http') ? data.signedUrl.replace(SUPABASE_URL, PUBLIC_URL) : `${PUBLIC_URL}/storage/v1${data.signedUrl}`;
	} catch (error) {
		console.error('push image not signed:', error);
		return undefined;
	}
};

serve(async (req) => {
	const bearer = req.headers.get('authorization')?.split('Bearer ')[1] ?? '';
	if (!SUPABASE_SERVICE_ROLE_KEY || !safeEqual(bearer, SUPABASE_SERVICE_ROLE_KEY)) {
		return new Response('Unauthorized!', { status: 401 });
	}
	if (req.method !== 'POST') return new Response('Method not allowed', { status: 405 });

	try {
		if (!account) return new Response(JSON.stringify({ sent: 0, reason: 'push is not configured' }), { status: 200 });

		const { user_id, title, body, action, image } = await req.json();
		if (!user_id || !title) return new Response('Invalid Request!', { status: 400 });

		const { data: devices, error } = await service.from('device_tokens').select('token').eq('user_id', user_id);
		if (error) throw error;
		if (!devices?.length) return new Response(JSON.stringify({ sent: 0 }), { status: 200 });

		const accessToken = await getAccessToken();
		const imageUrl = await signImage(image);
		let sent = 0;

		for (const { token } of devices) {
			const response = await fetch(`https://fcm.googleapis.com/v1/projects/${account.project_id}/messages:send`, {
				method: 'POST',
				headers: { Authorization: `Bearer ${accessToken}`, 'Content-Type': 'application/json' },
				body: JSON.stringify({
					message: {
						token,
						notification: { title, body: body ?? '', ...(imageUrl ? { image: imageUrl } : {}) },
						// the app reads this to open the right screen (same values as notifications.action)
						data: action ? { action: String(action) } : undefined,
						android: { priority: 'HIGH' },
						// mutable-content lets an iOS notification service extension add the picture
						apns: imageUrl
							? { payload: { aps: { sound: 'default', 'mutable-content': 1 } }, fcm_options: { image: imageUrl } }
							: { payload: { aps: { sound: 'default' } } },
					},
				}),
			});

			if (response.ok) {
				sent++;
				continue;
			}

			// Uninstalled or expired tokens: forget them.
			const failure = await response.json().catch(() => ({}));
			const status = failure?.error?.status;
			if (status === 'NOT_FOUND' || status === 'UNREGISTERED' || status === 'INVALID_ARGUMENT') {
				await service.from('device_tokens').delete().eq('token', token);
			} else {
				console.error('FCM send failed:', response.status, JSON.stringify(failure));
			}
		}

		return new Response(JSON.stringify({ sent }), { status: 200 });
	} catch (error) {
		console.error(error);
		return new Response('Invalid Request!', { status: 500 });
	}
});
