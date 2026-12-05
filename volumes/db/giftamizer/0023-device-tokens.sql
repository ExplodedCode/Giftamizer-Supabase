--
-- Push notifications for the mobile apps.
--
-- device_tokens holds one FCM registration token per installed app. Every row
-- in `notifications` is forwarded to that user's devices by the `push` edge
-- function (volumes/functions/push), called from a trigger the same way
-- delete_from_bucket() calls storage (0010) and the cleanup job calls export (0022).

CREATE TABLE IF NOT EXISTS public.device_tokens
(
	token text NOT NULL PRIMARY KEY,
	user_id uuid NOT NULL,
	platform text NOT NULL CHECK (platform IN ('ios', 'android')),
	created_at timestamp with time zone NOT NULL DEFAULT now(),
	updated_at timestamp with time zone NOT NULL DEFAULT now(),

	CONSTRAINT device_tokens_user_id_fkey FOREIGN KEY (user_id)
		REFERENCES public.profiles (user_id) MATCH SIMPLE
		ON UPDATE NO ACTION
		ON DELETE CASCADE
);

CREATE INDEX IF NOT EXISTS device_tokens_user_id_idx ON public.device_tokens (user_id);

ALTER TABLE public.device_tokens ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view own device tokens" ON public.device_tokens;
CREATE POLICY "Users can view own device tokens"
  ON public.device_tokens FOR SELECT
  TO authenticated
  USING ( auth.uid() = user_id );

DROP POLICY IF EXISTS "Users can add own device tokens" ON public.device_tokens;
CREATE POLICY "Users can add own device tokens"
  ON public.device_tokens FOR INSERT
  TO authenticated
  WITH CHECK ( auth.uid() = user_id );

DROP POLICY IF EXISTS "Users can update own device tokens" ON public.device_tokens;
CREATE POLICY "Users can update own device tokens"
  ON public.device_tokens FOR UPDATE
  TO authenticated
  USING ( auth.uid() = user_id )
  WITH CHECK ( auth.uid() = user_id );

DROP POLICY IF EXISTS "Users can delete own device tokens" ON public.device_tokens;
CREATE POLICY "Users can delete own device tokens"
  ON public.device_tokens FOR DELETE
  TO authenticated
  USING ( auth.uid() = user_id );

-- A token follows whoever signed in last: when a phone changes accounts the
-- new owner's upsert takes the row over (RLS alone would block that update).
CREATE OR REPLACE FUNCTION public.register_device_token(_token text, _platform text)
RETURNS void
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
AS $$
  INSERT INTO public.device_tokens (token, user_id, platform)
  VALUES (_token, auth.uid(), _platform)
  ON CONFLICT (token) DO UPDATE
    SET user_id = EXCLUDED.user_id, platform = EXCLUDED.platform, updated_at = now();
$$;

REVOKE ALL ON FUNCTION public.register_device_token(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.register_device_token(text, text) TO authenticated;

-- ---------------------------------------------------------------------------
-- Forward each new notification to the push function. pg_net is asynchronous,
-- so a slow or missing push service never blocks (or fails) the insert.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.handle_notification_push()
RETURNS trigger
SECURITY DEFINER
SET search_path = public, extensions
AS $$
BEGIN
  PERFORM net.http_post(
    url := 'http://functions:9000/push',
    headers := jsonb_build_object(
      'Authorization', 'Bearer ' || current_setting('custom.service_role_key'),
      'Content-Type', 'application/json'
    ),
    body := jsonb_build_object(
      'user_id', NEW.user_id,
      'title', NEW.title,
      'body', NEW.body,
      'action', NEW.action
    ),
    timeout_milliseconds := 5000
  );
  RETURN NEW;
EXCEPTION WHEN OTHERS THEN
  RAISE WARNING 'push notification not sent: %', SQLERRM;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS on_notification_push ON public.notifications;
CREATE TRIGGER on_notification_push
AFTER INSERT ON public.notifications
FOR EACH ROW
EXECUTE FUNCTION public.handle_notification_push();
