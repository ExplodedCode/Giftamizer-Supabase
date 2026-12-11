--
-- Public bucket for images attached to issues from the Support page. Safe to re-run.
--
-- The `github` edge function (volumes/functions/github) uploads each image as
-- the signed-in user who is creating the issue, then links the image's public
-- URL in the GitHub issue body. Objects are <YYYY-MM>/<uuid>.<png|jpg|gif|webp>.
--
-- Anyone can read them (GitHub has to fetch them to show them). Only signed-in
-- users can add files, and there is deliberately no UPDATE or DELETE policy:
-- nobody can change, replace or remove an image through the API. Only the
-- service role (the function cleaning up after a failed issue, or Studio) can.
--
INSERT INTO storage.buckets (id, name) VALUES ('support-images', 'support-images') ON CONFLICT (id) DO NOTHING;

-- storage.buckets.public / allowed_mime_types / file_size_limit are added
-- later by storage-api's own migrations, so on a brand-new install this block
-- is a no-op (see 0022). Re-run it after first boot, or the bucket stays
-- private and the images won't show on GitHub.
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'storage' AND table_name = 'buckets' AND column_name = 'public'
  ) THEN
    UPDATE storage.buckets SET public = true WHERE id = 'support-images';
  END IF;
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'storage' AND table_name = 'buckets' AND column_name = 'allowed_mime_types'
  ) THEN
    UPDATE storage.buckets SET allowed_mime_types = '{image/png,image/jpeg,image/gif,image/webp}' WHERE id = 'support-images';
  END IF;
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'storage' AND table_name = 'buckets' AND column_name = 'file_size_limit'
  ) THEN
    UPDATE storage.buckets SET file_size_limit = 10485760 WHERE id = 'support-images'; -- 10 MB, same as the app
  END IF;
END $$;

-- Signed-in users can add new files, named the way the function names them.
-- Reading needs no policy (public bucket). No UPDATE / DELETE policy on purpose.
DROP POLICY IF EXISTS "support images insert" ON storage.objects;
CREATE POLICY "support images insert"
  ON storage.objects
  AS PERMISSIVE
  FOR INSERT
  TO authenticated
  WITH CHECK (
    bucket_id = 'support-images'::text
    AND name ~ '^[0-9]{4}-[0-9]{2}/[0-9a-f-]{36}\.(png|jpg|gif|webp)$'
  );
