// apple-link: keeps the Sign in with Apple token that Apple needs back when an account is deleted.
//
// POST /apple-link  { action: 'link', code }
//   Signed-in user. `code` is the authorization code Apple returned to the iOS app. It is
//   exchanged for a refresh token, which is stored for the user.
// POST /apple-link  { action: 'revoke', user_id }
//   Service role only (called by the `delete` function). Revokes the stored token at Apple
//   and forgets it. Nothing to do for people who never signed in with Apple.
//
// Needs APPLE_CLIENT_ID (the bundle ID), APPLE_TEAM_ID, APPLE_KEY_ID and APPLE_PRIVATE_KEY
// (the .p8, newlines may be written as \n). When any is unset the function does nothing, so
// the rest of the backend works without it.

import { serve } from 'https://deno.land/std@0.168.0/http/server.ts';
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.33.1';
import * as jose from 'https://deno.land/x/jose@v4.14.4/index.ts';

const SUPABASE_URL = Deno.env.get('SUPABASE_URL') || '';
const SUPABASE_SERVICE_ROLE_KEY = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') || '';
const APPLE_CLIENT_ID = Deno.env.get('APPLE_CLIENT_ID') || '';
const APPLE_TEAM_ID = Deno.env.get('APPLE_TEAM_ID') || '';
const APPLE_KEY_ID = Deno.env.get('APPLE_KEY_ID') || '';
const APPLE_PRIVATE_KEY = (Deno.env.get('APPLE_PRIVATE_KEY') || '').replace(/\\n/g, '\n');

const configured = !!(APPLE_CLIENT_ID && APPLE_TEAM_ID && APPLE_KEY_ID && APPLE_PRIVATE_KEY);

const service = createClient(SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY, { auth: { persistSession: false, autoRefreshToken: false } });

// Constant-time comparison, so the service key can't be guessed byte by byte.
const safeEqual = (a: string, b: string) => {
	const x = new TextEncoder().encode(a);
	const y = new TextEncoder().encode(b);
	let diff = x.length ^ y.length;
	for (let i = 0; i < Math.max(x.length, y.length); i++) diff |= (x[i] ?? 0) ^ (y[i] ?? 0);
	return diff === 0;
};

const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });

// Apple wants a fresh client secret, signed with the .p8, on every call. Five minutes is plenty.
const clientSecret = async () => {
	const key = await jose.importPKCS8(APPLE_PRIVATE_KEY, 'ES256');
	return await new jose.SignJWT({})
		.setProtectedHeader({ alg: 'ES256', kid: APPLE_KEY_ID })
		.setIssuer(APPLE_TEAM_ID)
		.setSubject(APPLE_CLIENT_ID)
		.setAudience('https://appleid.apple.com')
		.setIssuedAt()
		.setExpirationTime('5m')
		.sign(key);
};

const appleForm = async (path: string, fields: Record<string, string>) =>
	await fetch(`https://appleid.apple.com/auth/${path}`, {
		method: 'POST',
		headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
		body: new URLSearchParams({ client_id: APPLE_CLIENT_ID, client_secret: await clientSecret(), ...fields }),
	});

serve(async (req) => {
	if (req.method !== 'POST') return json({ error: 'Method not allowed' }, 405);

	try {
		const { action, code, user_id } = await req.json();
		const bearer = req.headers.get('authorization')?.split('Bearer ')[1] ?? '';
		if (!bearer) return json({ error: 'Unauthorized' }, 401);

		if (!configured) return json({ skipped: 'Sign in with Apple is not configured' });

		if (action === 'link') {
			const {
				data: { user },
			} = await service.auth.getUser(bearer);
			if (!user) return json({ error: 'Unauthorized' }, 401);
			if (!user.app_metadata?.providers?.includes('apple')) return json({ error: 'Not an Apple account' }, 400);
			if (typeof code !== 'string' || !code) return json({ error: 'Missing code' }, 400);

			const res = await appleForm('token', { code, grant_type: 'authorization_code' });
			const body = await res.json().catch(() => ({}));
			if (!res.ok || !body.refresh_token) {
				console.error('Apple token exchange failed', res.status, body);
				return json({ error: 'Apple rejected the code' }, 502);
			}

			const { error } = await service.from('apple_tokens').upsert({ user_id: user.id, refresh_token: body.refresh_token });
			if (error) {
				console.error(error);
				return json({ error: 'Could not store the token' }, 500);
			}
			return json({ linked: true });
		}

		if (action === 'revoke') {
			if (!safeEqual(bearer, SUPABASE_SERVICE_ROLE_KEY)) return json({ error: 'Forbidden' }, 403);
			if (typeof user_id !== 'string' || !user_id) return json({ error: 'Missing user_id' }, 400);

			const { data: row } = await service.from('apple_tokens').select('refresh_token').eq('user_id', user_id).maybeSingle();
			if (!row) return json({ revoked: false });

			const res = await appleForm('revoke', { token: row.refresh_token, token_type_hint: 'refresh_token' });
			if (!res.ok) {
				console.error('Apple revoke failed', res.status, await res.text().catch(() => ''));
				return json({ error: 'Apple rejected the revoke' }, 502);
			}
			await service.from('apple_tokens').delete().eq('user_id', user_id);
			return json({ revoked: true });
		}

		return json({ error: 'Unknown action' }, 400);
	} catch (error) {
		console.error(error);
		return json({ error: 'Invalid Request' }, 500);
	}
});
