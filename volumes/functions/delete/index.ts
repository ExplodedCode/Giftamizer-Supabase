import 'https://deno.land/x/xhr@0.1.0/mod.ts';
import { serve } from 'https://deno.land/std@0.168.0/http/server.ts';
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.33.1';

const SUPABASE_URL = Deno.env.get('SUPABASE_URL');
const SUPABASE_SERVICE_ROLE_KEY = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
const supabase = createClient(SUPABASE_URL || '', SUPABASE_SERVICE_ROLE_KEY || '');

serve(async (req) => {
	try {
		const { user_id } = await req.json();
		const accessToken = await req.headers.get('authorization')?.split('Bearer ')[1];

		if (accessToken) {
			console.log(`Deleting user: ${user_id}`);

			// validate access token JWT and UID match
			const {
				data: { user },
			} = await supabase.auth.getUser(accessToken);
			if (!user || user.id !== user_id) {
				return new Response('Unauthorized!', { status: 401 });
			}

			// Apple requires the Sign in with Apple token be revoked when the account is deleted.
			// A failure here must not stop someone from deleting their account.
			try {
				const res = await fetch(`${SUPABASE_URL}/functions/v1/apple-link`, {
					method: 'POST',
					headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${SUPABASE_SERVICE_ROLE_KEY}` },
					body: JSON.stringify({ action: 'revoke', user_id }),
				});
				if (!res.ok) console.error(`Apple revoke for ${user_id} failed: ${res.status} ${await res.text()}`);
			} catch (error) {
				console.error(`Apple revoke for ${user_id} failed:`, error);
			}

			// delete user
			const { error } = await supabase.auth.admin.deleteUser(user_id);
			// A repeat request (a double tap, a retry) finds the user already gone: that is the result
			// the caller wanted, so answer ok rather than an error.
			if (error && error.status !== 404) {
				console.error(error);
				return new Response('Invalid Request!', { status: 500 });
			}

			return new Response('ok', { status: 200 });
		} else {
			return new Response('Unauthorized!', { status: 401 });
		}
	} catch (error) {
		console.error(error);
		return new Response('Invalid Request!', { status: 500 });
	}
});
