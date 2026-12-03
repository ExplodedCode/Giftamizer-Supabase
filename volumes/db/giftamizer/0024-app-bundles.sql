--
-- Over-the-air updates for the mobile apps. Safe to re-run.
--
-- The `app-update` edge function (volumes/functions/app-update) tells the apps
-- which web build to run. The builds live in the private `app-bundles` bucket:
--   manifest.json            what is current: { version, path, checksum, min_native }
--   <version>.zip            the built web app
-- Only the service role writes (the publish script in the Giftamizer repo,
-- scripts/publish-ota.mjs). The function hands the app a short-lived signed URL,
-- so the bucket needs no policies and never becomes public.
--
INSERT INTO storage.buckets (id, name) VALUES ('app-bundles', 'app-bundles') ON CONFLICT (id) DO NOTHING;

-- storage.buckets.public / allowed_mime_types are added later by storage-api's
-- own migrations, so on a brand-new install this block is a no-op (see 0022).
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'storage' AND table_name = 'buckets' AND column_name = 'public'
  ) THEN
    UPDATE storage.buckets SET public = false WHERE id = 'app-bundles';
  END IF;
END $$;
