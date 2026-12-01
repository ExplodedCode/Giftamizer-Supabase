-- "Request my data" exports (Settings > Privacy). Safe to re-run.
--
-- The `export` edge function (volumes/functions/export) builds a ZIP of
-- the user's own data (profile, items, lists, groups, claims and photos; other
-- people only appear by name) and stores it in the private `exports` bucket as
-- {user_id}/{export_id}/part-N.zip. Big exports are split into parts of at
-- most 45 MB so each one stays under storage's 50 MB FILE_SIZE_LIMIT.
--
-- Each export is available for 14 days. A daily pg_cron job calls
-- /export/cleanup, which deletes expired exports and any stray files.
--
-- Users can only read their own rows. Only the edge function (service role)
-- writes them.

-- ---------------------------------------------------------------------------
-- data_exports
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.data_exports
(
  id uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  user_id uuid NOT NULL REFERENCES public.profiles(user_id) ON DELETE CASCADE,
  status text NOT NULL DEFAULT 'processing' CHECK (status IN ('processing', 'ready', 'failed')),
  -- [{ "path": "{user_id}/{export_id}/part-1.zip", "size": 123 }, ...]
  -- Appended to as each part is uploaded, so a crashed export still lists
  -- every file it left behind.
  files jsonb NOT NULL DEFAULT '[]'::jsonb,
  total_size bigint,
  error text,
  created_at timestamp with time zone NOT NULL DEFAULT now(),
  completed_at timestamp with time zone,
  expires_at timestamp with time zone NOT NULL DEFAULT now() + interval '14 days'
);

CREATE INDEX IF NOT EXISTS data_exports_user_id_created_at_idx ON public.data_exports (user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS data_exports_expires_at_idx ON public.data_exports (expires_at);

-- One export in progress per user. The edge function checks this first and
-- returns a friendly 409; this index closes the race between two requests
-- arriving at the same time.
CREATE UNIQUE INDEX IF NOT EXISTS data_exports_one_processing ON public.data_exports (user_id) WHERE status = 'processing';

ALTER TABLE public.data_exports ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.data_exports FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.data_exports TO authenticated;
GRANT ALL ON public.data_exports TO service_role;

DROP POLICY IF EXISTS "Users can view own data exports" ON public.data_exports;
CREATE POLICY "Users can view own data exports"
  ON public.data_exports FOR SELECT
  TO authenticated
  USING (user_id = auth.uid());
-- No INSERT/UPDATE/DELETE policies: only the service role writes.

-- ---------------------------------------------------------------------------
-- exports bucket
-- ---------------------------------------------------------------------------
INSERT INTO storage.buckets (id, name) VALUES ('exports', 'exports') ON CONFLICT (id) DO NOTHING;

-- On a brand-new install these columns don't exist yet (storage-api adds them
-- on first connect, see 0011). Re-run this block after first boot to apply.
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'storage' AND table_name = 'buckets' AND column_name = 'public'
  ) THEN
    UPDATE storage.buckets SET public = false WHERE id = 'exports';
  END IF;
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'storage' AND table_name = 'buckets' AND column_name = 'allowed_mime_types'
  ) THEN
    UPDATE storage.buckets SET allowed_mime_types = '{application/zip}' WHERE id = 'exports';
  END IF;
END $$;

-- Readable only by the owner, and only while the export is ready and not
-- expired, so the 14-day window holds even before the daily cleanup runs.
-- Objects are {user_id}/{export_id}/part-N.zip.
-- No INSERT/UPDATE/DELETE policies: only the service role writes.
DROP POLICY IF EXISTS "allow data export select" ON storage.objects;
CREATE POLICY "allow data export select"
  ON storage.objects
  AS PERMISSIVE
  FOR SELECT
  TO authenticated
  USING (
    bucket_id = 'exports'::text
    AND (storage.foldername(objects.name))[1] = (auth.uid())::text
    AND EXISTS (
      SELECT 1 FROM public.data_exports e
      WHERE e.id = try_cast_uuid((storage.foldername(objects.name))[2])
        AND e.user_id = auth.uid()
        AND e.status = 'ready'
        AND e.expires_at > now()
    )
  );

-- ---------------------------------------------------------------------------
-- Remove an export's files when its row is deleted (cleanup, or the account
-- being deleted: auth.users -> profiles -> data_exports cascade).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.handle_data_export_delete()
RETURNS trigger
SECURITY DEFINER SET search_path = public AS $$
DECLARE
  _file jsonb;
BEGIN
  FOR _file IN SELECT * FROM jsonb_array_elements(OLD.files) LOOP
    IF _file->>'path' IS NOT NULL THEN
      PERFORM public.delete_from_bucket('exports'::text, _file->>'path');
    END IF;
  END LOOP;
  RETURN OLD;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS on_data_export_delete ON public.data_exports;
CREATE TRIGGER on_data_export_delete
AFTER DELETE ON public.data_exports
FOR EACH ROW
EXECUTE FUNCTION public.handle_data_export_delete();

-- ---------------------------------------------------------------------------
-- Daily cleanup (04:00 UTC). Calls the functions container directly, the same
-- way delete_from_bucket() calls storage (0010). /export/cleanup requires the
-- service role key. cron.schedule() with an existing job name updates it.
-- ---------------------------------------------------------------------------
CREATE EXTENSION IF NOT EXISTS pg_cron;

SELECT cron.schedule(
  'cleanup-data-exports',
  '0 4 * * *',
  $cron$
  SELECT net.http_post(
    url := 'http://functions:9000/export/cleanup',
    headers := jsonb_build_object(
      'Authorization', 'Bearer ' || current_setting('custom.service_role_key'),
      'Content-Type', 'application/json'
    ),
    body := '{}'::jsonb,
    timeout_milliseconds := 120000
  );
  $cron$
);
