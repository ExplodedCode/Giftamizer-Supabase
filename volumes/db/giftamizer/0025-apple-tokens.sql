--
-- Sign in with Apple refresh tokens. Safe to re-run.
--
-- Apple requires an app that offers Sign in with Apple to revoke the person's Apple token
-- when they delete their account. Revoking needs a refresh token, which the app gets by
-- sending Apple's one-time authorization code to the `apple-link` edge function. The function
-- stores the refresh token here and `delete` hands it back to Apple before the account goes.
--
-- Only the service role touches this table: RLS is on with no policies, and the API roles
-- have no grants. Rows go away with the user.
--
CREATE TABLE IF NOT EXISTS public.apple_tokens (
  user_id uuid PRIMARY KEY REFERENCES auth.users (id) ON DELETE CASCADE,
  refresh_token text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.apple_tokens ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.apple_tokens FROM anon, authenticated;
