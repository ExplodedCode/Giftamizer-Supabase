-- User-generated content safety (App Store guideline 1.2): blocking,
-- reporting, an objectionable-word filter and Terms acceptance.
-- Safe to re-run: IF NOT EXISTS, DROP POLICY IF EXISTS + CREATE POLICY,
-- CREATE OR REPLACE, ON CONFLICT DO NOTHING.
--
-- Design notes
--  * Blocking is a one-way hide (user_blocks). The blocker stops seeing the
--    blocked user's items, lists and feed activity, and the blocked user can
--    no longer invite the blocker to a group or find them in search. The
--    blocked user is not told and still sees the blocker as before. Profiles
--    stay readable: group member lists, claims and Secret Santa need names.
--  * Reporting (report_content) logs a row in content_reports and hides the
--    reported item or list from the reporter only. Reporting a user also
--    blocks them. Nobody is emailed and there is no admin UI: the owner
--    reviews the open_reports view in Supabase Studio and acts within 24
--    hours (docs/moderation.md). A report keeps a snapshot of the text and
--    image references at the time, so it can still be reviewed after the
--    content is edited or deleted.
--  * Clients never insert into content_reports directly (no INSERT policy):
--    report_content() checks the reporter can actually see the target, so a
--    report can't be used to probe for items, lists or groups by id.
--  * Objectionable text is refused by the database, not just the app:
--    enforce_clean_text() runs BEFORE INSERT OR UPDATE on profiles, items,
--    lists and groups and raises
--      code 'P0001', message 'objectionable_content', details <column name>
--    which PostgREST returns as { code, message, details } for the app to
--    show next to the field. On UPDATE only the columns that changed are
--    checked, so old rows that already match (and reorders, archive toggles,
--    Secret Santa draws...) still save. The word list (blocked_terms) is
--    matched on whole words after lowercasing and folding common leetspeak,
--    so "class" or "Scunthorpe" are not caught. Terms with an innocent
--    meaning (a first name, a bird, a tool, a cat breed...) are deliberately
--    left out: blocking a gift idea or someone's real name is worse than
--    missing a rare insult, and reports cover the rest.
--  * Visibility: two RESTRICTIVE SELECT policies on items and lists apply on
--    top of the existing permissive ones (0020), so every path that reads
--    items or lists through RLS (item_images, storage, claims) hides the same
--    rows. They only read user_blocks (through a SECURITY DEFINER helper) and
--    content_reports, whose own policies compare to auth.uid() and read no
--    other table, so there is no recursion back into items or lists.
--  * The Feed's visibility stays in one place, feed_events_for() (0027), which
--    now also drops activity by people the viewer blocked and events about
--    items the viewer reported. Still plain LANGUAGE sql STABLE so it inlines.
--  * Terms: profiles.terms_version is the version of the zero-tolerance
--    Terms the person accepted (0 = none yet). The app compares it to the
--    current version and asks again when it is lower. Sign-up can pass it in
--    the user metadata (options.data.terms_version); handle_new_user copies it.
--  * Privacy: profiles were readable without signing in ("Any one can view
--    profiles" had no TO clause), including every email address. Now
--    signed-in users only. The invite-link preview is unaffected: the invite
--    edge function calls get_link_invite() with the service role key, and
--    get_link_invite() / accept_link_invite() are SECURITY DEFINER.

-- ---------------------------------------------------------------------------
-- user_blocks
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.user_blocks (
  blocker_id uuid NOT NULL DEFAULT auth.uid() REFERENCES public.profiles (user_id) ON DELETE CASCADE,
  blocked_id uuid NOT NULL REFERENCES public.profiles (user_id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (blocker_id, blocked_id),
  CONSTRAINT user_blocks_not_self CHECK (blocker_id <> blocked_id)
);
-- The primary key already serves lookups by blocker_id.

ALTER TABLE public.user_blocks ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.user_blocks FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, DELETE ON public.user_blocks TO authenticated;

DROP POLICY IF EXISTS "Users can view own blocks" ON public.user_blocks;
CREATE POLICY "Users can view own blocks"
  ON public.user_blocks FOR SELECT
  TO authenticated
  USING (blocker_id = auth.uid());

DROP POLICY IF EXISTS "Users can block" ON public.user_blocks;
CREATE POLICY "Users can block"
  ON public.user_blocks FOR INSERT
  TO authenticated
  WITH CHECK (blocker_id = auth.uid());

DROP POLICY IF EXISTS "Users can unblock" ON public.user_blocks;
CREATE POLICY "Users can unblock"
  ON public.user_blocks FOR DELETE
  TO authenticated
  USING (blocker_id = auth.uid());

-- ---------------------------------------------------------------------------
-- content_reports
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.content_reports (
  id uuid PRIMARY KEY DEFAULT uuid_generate_v4(),
  reporter_id uuid NOT NULL DEFAULT auth.uid() REFERENCES public.profiles (user_id) ON DELETE CASCADE,
  target_type text NOT NULL CHECK (target_type IN ('user', 'item', 'list', 'group')),
  -- user / item / group: the uuid as text. list: the list id (only unique per
  -- user, so target_user_id is the list's owner).
  target_id text NOT NULL,
  -- the owner of the reported content (the user themself for 'user', null
  -- for 'group'). No foreign key: the report outlives a deleted account.
  target_user_id uuid,
  -- the group the reporter saw it in, if any
  group_id uuid,
  reason text NOT NULL CHECK (reason IN ('spam', 'offensive', 'harassment', 'hate', 'sexual', 'other')),
  details varchar(500),
  snapshot jsonb,
  status text NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'actioned', 'dismissed')),
  reviewed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now()
);

-- One report per reporter per target; reporting again updates it.
CREATE UNIQUE INDEX IF NOT EXISTS content_reports_target_uniq ON public.content_reports
  (reporter_id, target_type, target_id, (COALESCE(target_user_id, '00000000-0000-0000-0000-000000000000'::uuid)));
CREATE INDEX IF NOT EXISTS content_reports_reporter_created_idx ON public.content_reports (reporter_id, created_at);
CREATE INDEX IF NOT EXISTS content_reports_open_idx ON public.content_reports (created_at) WHERE status = 'open';

ALTER TABLE public.content_reports ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.content_reports FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.content_reports TO authenticated;

DROP POLICY IF EXISTS "Users can view own reports" ON public.content_reports;
CREATE POLICY "Users can view own reports"
  ON public.content_reports FOR SELECT
  TO authenticated
  USING (reporter_id = auth.uid());
-- No INSERT policy: reports go through report_content().

-- Stamp reviewed_at when a report is closed in Studio.
CREATE OR REPLACE FUNCTION public.content_reports_reviewed()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  IF NEW.status IS DISTINCT FROM OLD.status THEN
    NEW.reviewed_at := CASE WHEN NEW.status = 'open' THEN NULL ELSE COALESCE(NEW.reviewed_at, now()) END;
  END IF;
  RETURN NEW;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.content_reports_reviewed() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS content_reports_reviewed ON public.content_reports;
CREATE TRIGGER content_reports_reviewed BEFORE UPDATE ON public.content_reports
  FOR EACH ROW EXECUTE FUNCTION public.content_reports_reviewed();

-- ---------------------------------------------------------------------------
-- open_reports: the moderation queue, oldest first. For Studio only.
-- ---------------------------------------------------------------------------
DROP VIEW IF EXISTS public.open_reports;
CREATE VIEW public.open_reports AS
SELECT
  r.id,
  r.created_at,
  r.created_at + interval '24 hours' AS act_by,
  r.target_type,
  r.target_id,
  r.reason,
  r.details,
  r.reporter_id,
  NULLIF(trim(COALESCE(rp.first_name, '') || ' ' || COALESCE(rp.last_name, '')), '') AS reporter_name,
  rp.email AS reporter_email,
  r.target_user_id AS owner_id,
  NULLIF(trim(COALESCE(op.first_name, '') || ' ' || COALESCE(op.last_name, '')), '') AS owner_name,
  op.email AS owner_email,
  r.group_id,
  g.name AS group_name,
  (SELECT count(*) FROM public.content_reports o
    WHERE o.target_type = r.target_type AND o.target_id = r.target_id
      AND o.target_user_id IS NOT DISTINCT FROM r.target_user_id
      AND o.status = 'open') AS open_reports_on_target,
  r.snapshot
FROM public.content_reports r
LEFT JOIN public.profiles rp ON rp.user_id = r.reporter_id
LEFT JOIN public.profiles op ON op.user_id = r.target_user_id
LEFT JOIN public.groups g ON g.id = r.group_id
WHERE r.status = 'open'
ORDER BY r.created_at;

REVOKE ALL ON public.open_reports FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- blocked_terms + contains_blocked_term()
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.blocked_terms (
  -- lowercase words separated by single spaces. Write it un-leeted: text is
  -- folded (0->o, 1->i...) before matching, so digits in a term never match.
  term text PRIMARY KEY CHECK (term ~ '^[a-z]+( [a-z]+)*$')
);
ALTER TABLE public.blocked_terms ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.blocked_terms FROM PUBLIC, anon, authenticated;
-- No policies: only the owner (Studio, SECURITY DEFINER functions) reads it.

-- Profanity, sexual terms and slurs. Words with a common innocent meaning are
-- left out on purpose (see the design notes). Add more in Studio at any time;
-- they apply to the next save.
INSERT INTO public.blocked_terms (term) VALUES
  -- profanity
  ('fuck'), ('fucks'), ('fucked'), ('fucker'), ('fuckers'), ('fucking'), ('fuckin'),
  ('fuckface'), ('fuckhead'), ('fuckwit'), ('motherfucker'), ('motherfuckers'),
  ('motherfucking'), ('clusterfuck'), ('mindfuck'),
  ('shit'), ('shits'), ('shitty'), ('shitting'), ('shithead'), ('shitheads'),
  ('shithole'), ('bullshit'), ('horseshit'), ('dipshit'), ('apeshit'),
  ('asshole'), ('assholes'), ('arsehole'), ('arseholes'), ('dumbass'), ('smartass'),
  ('bitch'), ('bitches'), ('bitchy'), ('sonofabitch'),
  ('cunt'), ('cunts'), ('twat'), ('twats'),
  ('wank'), ('wanker'), ('wankers'), ('bollocks'),
  ('dickhead'), ('dickheads'), ('douchebag'), ('douchebags'),
  ('cocksucker'), ('cocksuckers'),
  ('piss'), ('pissed'),
  -- sexual
  ('slut'), ('sluts'), ('slutty'), ('whore'), ('whores'),
  ('blowjob'), ('blowjobs'), ('handjob'), ('handjobs'), ('rimjob'),
  ('dildo'), ('dildos'), ('jizz'), ('porn'), ('porno'), ('pornhub'),
  ('xvideos'), ('xhamster'), ('shemale'), ('milf'), ('gangbang'), ('bukkake'),
  -- slurs
  ('nigger'), ('niggers'), ('nigga'), ('niggas'), ('nigguh'),
  ('faggot'), ('faggots'),
  ('kike'), ('kikes'), ('spic'), ('spics'), ('wetback'), ('wetbacks'),
  ('gook'), ('gooks'), ('zipperhead'), ('jigaboo'), ('jigaboos'),
  ('raghead'), ('ragheads'), ('towelhead'), ('towelheads'), ('sandnigger'),
  ('beaner'), ('beaners'), ('paki'), ('pakis'), ('dago'), ('dagos'), ('wop'), ('wops'),
  ('retard'), ('retards'), ('retarded')
ON CONFLICT (term) DO NOTHING;

-- Lowercase, fold leetspeak (0->o 1->i 3->e 4->a 5->s @->a $->s) and treat
-- "_" as a space (it is a word character to the regex), then match any term
-- as a whole word (\m ... \M).
-- SECURITY DEFINER so it can read blocked_terms; callable by signed-in users
-- so the app could check text before saving.
CREATE OR REPLACE FUNCTION public.contains_blocked_term(_text text)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
  SELECT CASE
    WHEN _text IS NULL OR _text = '' THEN false
    ELSE COALESCE(
      translate(lower(_text), '01345@$_', 'oieasas ') ~ (
        SELECT '\m(' || string_agg(regexp_replace(lower(t.term), '([^a-z0-9 ])', '\\\1', 'g'), '|') || ')\M'
        FROM blocked_terms t
      ),
      false)
  END;
$$;
REVOKE EXECUTE ON FUNCTION public.contains_blocked_term(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.contains_blocked_term(text) TO authenticated, service_role;

-- ---------------------------------------------------------------------------
-- enforce_clean_text(): BEFORE INSERT OR UPDATE on profiles, items, lists,
-- groups.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.enforce_clean_text()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  _new  jsonb := to_jsonb(NEW);
  _old  jsonb := CASE WHEN TG_OP = 'UPDATE' THEN to_jsonb(OLD) END;
  _cols text[];
  _col  text;
  _val  text;
  _prev text;
BEGIN
  _cols := CASE TG_TABLE_NAME
    WHEN 'profiles' THEN ARRAY['first_name', 'last_name', 'bio']
    WHEN 'items'    THEN ARRAY['name', 'description', 'custom_fields']
    WHEN 'lists'    THEN ARRAY['name', 'bio']
    WHEN 'groups'   THEN ARRAY['name', 'secret_santa']
    ELSE '{}'::text[]
  END;

  FOREACH _col IN ARRAY _cols LOOP
    IF _col = 'custom_fields' THEN
      -- every string value anywhere in the JSON (field names and values)
      _val := (SELECT string_agg(v #>> '{}', ' ')
               FROM jsonb_path_query(_new -> _col, 'strict $.** ? (@.type() == "string")') v);
      _prev := (SELECT string_agg(v #>> '{}', ' ')
                FROM jsonb_path_query(_old -> _col, 'strict $.** ? (@.type() == "string")') v);
    ELSIF _col = 'secret_santa' THEN
      -- only the exchange's name is free text
      _val := _new -> _col ->> 'name';
      _prev := _old -> _col ->> 'name';
    ELSE
      _val := _new ->> _col;
      _prev := _old ->> _col;
    END IF;

    CONTINUE WHEN TG_OP = 'UPDATE' AND _val IS NOT DISTINCT FROM _prev;

    IF contains_blocked_term(_val) THEN
      RAISE EXCEPTION 'objectionable_content' USING ERRCODE = 'P0001', DETAIL = _col;
    END IF;
  END LOOP;

  RETURN NEW;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.enforce_clean_text() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS enforce_clean_text ON public.profiles;
CREATE TRIGGER enforce_clean_text BEFORE INSERT OR UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.enforce_clean_text();

DROP TRIGGER IF EXISTS enforce_clean_text ON public.items;
CREATE TRIGGER enforce_clean_text BEFORE INSERT OR UPDATE ON public.items
  FOR EACH ROW EXECUTE FUNCTION public.enforce_clean_text();

DROP TRIGGER IF EXISTS enforce_clean_text ON public.lists;
CREATE TRIGGER enforce_clean_text BEFORE INSERT OR UPDATE ON public.lists
  FOR EACH ROW EXECUTE FUNCTION public.enforce_clean_text();

DROP TRIGGER IF EXISTS enforce_clean_text ON public.groups;
CREATE TRIGGER enforce_clean_text BEFORE INSERT OR UPDATE ON public.groups
  FOR EACH ROW EXECUTE FUNCTION public.enforce_clean_text();

-- ---------------------------------------------------------------------------
-- Block helpers (SECURITY DEFINER: user_blocks RLS only shows your own blocks)
-- ---------------------------------------------------------------------------
-- Did I block this user? Used by the items/lists policies.
CREATE OR REPLACE FUNCTION public.is_hidden_for_me(_owner uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM user_blocks b
    WHERE b.blocker_id = auth.uid() AND b.blocked_id = _owner
  );
$$;
REVOKE EXECUTE ON FUNCTION public.is_hidden_for_me(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_hidden_for_me(uuid) TO authenticated;

-- Has this user blocked me? Used by invites and search. Only ever answers for
-- the caller, so it can't be used to learn who blocked whom.
CREATE OR REPLACE FUNCTION public.is_blocked_by(_user uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM user_blocks b
    WHERE b.blocker_id = _user AND b.blocked_id = auth.uid()
  );
$$;
REVOKE EXECUTE ON FUNCTION public.is_blocked_by(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_blocked_by(uuid) TO authenticated;

-- ---------------------------------------------------------------------------
-- items / lists: hide blocked owners and reported rows from the viewer.
-- RESTRICTIVE, so they narrow the existing permissive SELECT policies.
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS "Hide blocked and reported items" ON public.items;
CREATE POLICY "Hide blocked and reported items"
  ON public.items AS RESTRICTIVE FOR SELECT
  TO authenticated
  USING (
    items.user_id = auth.uid()
    OR (
      NOT is_hidden_for_me(items.user_id)
      AND NOT EXISTS (
        SELECT 1 FROM content_reports r
        WHERE r.reporter_id = auth.uid()
          AND r.target_type = 'item'
          AND r.target_id = items.id::text
      )
    )
  );

DROP POLICY IF EXISTS "Hide blocked and reported lists" ON public.lists;
CREATE POLICY "Hide blocked and reported lists"
  ON public.lists AS RESTRICTIVE FOR SELECT
  TO authenticated
  USING (
    lists.user_id = auth.uid()
    OR (
      NOT is_hidden_for_me(lists.user_id)
      AND NOT EXISTS (
        SELECT 1 FROM content_reports r
        WHERE r.reporter_id = auth.uid()
          AND r.target_type = 'list'
          AND r.target_id = lists.id
          AND r.target_user_id = lists.user_id
      )
    )
  );

-- ---------------------------------------------------------------------------
-- report_content()
-- Errors (PostgREST message / code):
--   not_authenticated        42501
--   invalid_report           22023  details: the bad argument
--   report_target_not_found  P0002  doesn't exist, or the caller can't see it
--   report_limit_reached     P0001  30 reports in the last 24 hours
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.report_content(
  _type text,
  _target_id text,
  _target_user_id uuid,
  _reason text,
  _details text,
  _group_id uuid
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  _me       uuid := auth.uid();
  _tid      text;
  _owner    uuid;
  _group    uuid;
  _visible  boolean := false;
  _snapshot jsonb;
BEGIN
  IF _me IS NULL THEN
    RAISE EXCEPTION 'not_authenticated' USING ERRCODE = '42501';
  END IF;
  IF _type IS NULL OR _type NOT IN ('user', 'item', 'list', 'group') THEN
    RAISE EXCEPTION 'invalid_report' USING ERRCODE = '22023', DETAIL = '_type';
  END IF;
  IF _reason IS NULL OR _reason NOT IN ('spam', 'offensive', 'harassment', 'hate', 'sexual', 'other') THEN
    RAISE EXCEPTION 'invalid_report' USING ERRCODE = '22023', DETAIL = '_reason';
  END IF;
  IF _target_id IS NULL OR _target_id = '' THEN
    RAISE EXCEPTION 'invalid_report' USING ERRCODE = '22023', DETAIL = '_target_id';
  END IF;

  IF (SELECT count(*) FROM content_reports
      WHERE reporter_id = _me AND created_at > now() - interval '24 hours') >= 30 THEN
    RAISE EXCEPTION 'report_limit_reached' USING ERRCODE = 'P0001';
  END IF;

  IF _type = 'group' THEN
    _group := try_cast_uuid(_target_id);
    _tid := _group::text;
    _visible := EXISTS (
      SELECT 1 FROM group_members gm
      WHERE gm.group_id = _group AND gm.user_id = _me AND gm.invite = false
    );
    SELECT jsonb_build_object(
      'name', g.name,
      'secret_santa_name', g.secret_santa ->> 'name',
      'image', CASE WHEN g.image_token IS NOT NULL AND g.image_token <> -1
                    THEN jsonb_build_object('bucket', 'groups', 'path', g.id::text) END,
      'image_token', g.image_token
    ) INTO _snapshot
    FROM groups g WHERE g.id = _group;

  ELSIF _type = 'user' THEN
    _owner := try_cast_uuid(_target_id);
    IF _target_user_id IS NOT NULL AND _target_user_id IS DISTINCT FROM _owner THEN
      RAISE EXCEPTION 'invalid_report' USING ERRCODE = '22023', DETAIL = '_target_user_id';
    END IF;
    IF _owner = _me THEN
      RAISE EXCEPTION 'invalid_report' USING ERRCODE = '22023', DETAIL = '_target_id';
    END IF;
    _tid := _owner::text;
    -- shares an accepted group with the reporter
    _visible := EXISTS (
      SELECT 1
      FROM group_members me
      JOIN group_members them
        ON them.group_id = me.group_id AND them.user_id = _owner AND them.invite = false
      WHERE me.user_id = _me AND me.invite = false
    );
    SELECT jsonb_build_object(
      'first_name', p.first_name,
      'last_name', p.last_name,
      'bio', p.bio,
      'image', CASE WHEN p.avatar_token IS NOT NULL AND p.avatar_token <> -1
                    THEN jsonb_build_object('bucket', 'avatars', 'path', p.user_id::text) END,
      'avatar_token', p.avatar_token
    ) INTO _snapshot
    FROM profiles p WHERE p.user_id = _owner;

  ELSIF _type = 'item' THEN
    -- the owner comes from the item itself, never from the caller
    SELECT i.id::text, i.user_id,
      jsonb_build_object(
        'name', i.name,
        'description', i.description,
        'links', to_jsonb(i.links),
        'custom_fields', i.custom_fields,
        'images', COALESCE((
          SELECT jsonb_agg(jsonb_build_object('bucket', 'items', 'path', ii.item_id || '/' || ii.id)
                           ORDER BY ii.position, ii.created_at)
          FROM item_images ii WHERE ii.item_id = i.id
        ), '[]'::jsonb)
      )
    INTO _tid, _owner, _snapshot
    FROM items i WHERE i.id = try_cast_uuid(_target_id);

    IF _owner = _me THEN
      RAISE EXCEPTION 'invalid_report' USING ERRCODE = '22023', DETAIL = '_target_id';
    END IF;
    -- the same rules as "Group members can select items" (0020)
    _visible := _tid IS NOT NULL AND (
      (
        EXISTS (SELECT 1 FROM profiles p WHERE p.user_id = _owner AND p.enable_lists = false)
        AND EXISTS (
          SELECT 1
          FROM group_members me
          JOIN group_members owner_gm
            ON owner_gm.group_id = me.group_id AND owner_gm.user_id = _owner AND owner_gm.invite = false
          WHERE me.user_id = _me AND me.invite = false
        )
      )
      OR EXISTS (
        SELECT 1
        FROM group_members gm
        JOIN lists_groups lg ON lg.group_id = gm.group_id
        JOIN items_lists il ON il.list_id = lg.list_id AND il.user_id = lg.user_id
        WHERE gm.user_id = _me
          AND gm.invite = false
          AND il.item_id = _tid::uuid
          AND il.user_id = _owner
      )
    );

  ELSE -- 'list': ids are only unique per user, so the owner is required
    IF _target_user_id IS NULL THEN
      RAISE EXCEPTION 'invalid_report' USING ERRCODE = '22023', DETAIL = '_target_user_id';
    END IF;
    IF _target_user_id = _me THEN
      RAISE EXCEPTION 'invalid_report' USING ERRCODE = '22023', DETAIL = '_target_id';
    END IF;
    SELECT l.id, l.user_id,
      jsonb_build_object(
        'name', l.name,
        'bio', l.bio,
        'child_list', l.child_list,
        'image', CASE WHEN l.avatar_token IS NOT NULL AND l.avatar_token <> -1
                      THEN jsonb_build_object('bucket', 'lists', 'path', l.id) END,
        'avatar_token', l.avatar_token
      )
    INTO _tid, _owner, _snapshot
    FROM lists l WHERE l.id = _target_id AND l.user_id = _target_user_id;

    -- the same rule as "Group members can select lists" (0020)
    _visible := _tid IS NOT NULL AND EXISTS (
      SELECT 1
      FROM group_members gm
      JOIN lists_groups lg ON lg.group_id = gm.group_id
      WHERE gm.user_id = _me
        AND gm.invite = false
        AND lg.list_id = _tid
        AND lg.user_id = _owner
    );
  END IF;

  IF _snapshot IS NULL OR NOT COALESCE(_visible, false) THEN
    RAISE EXCEPTION 'report_target_not_found' USING ERRCODE = 'P0002';
  END IF;

  -- Context group for user/item/list reports: kept only if the reporter is in it.
  IF _type <> 'group' AND _group_id IS NOT NULL AND EXISTS (
    SELECT 1 FROM group_members gm
    WHERE gm.group_id = _group_id AND gm.user_id = _me AND gm.invite = false
  ) THEN
    _group := _group_id;
  END IF;

  _snapshot := _snapshot || jsonb_build_object('captured_at', now());

  INSERT INTO content_reports (reporter_id, target_type, target_id, target_user_id, group_id, reason, details, snapshot)
  VALUES (_me, _type, _tid, _owner, _group, _reason, left(NULLIF(trim(_details), ''), 500), _snapshot)
  ON CONFLICT (reporter_id, target_type, target_id, (COALESCE(target_user_id, '00000000-0000-0000-0000-000000000000'::uuid)))
  DO UPDATE SET
    reason      = EXCLUDED.reason,
    details     = EXCLUDED.details,
    snapshot    = EXCLUDED.snapshot,
    group_id    = EXCLUDED.group_id,
    status      = 'open',
    reviewed_at = NULL,
    created_at  = now();

  IF _type = 'user' THEN
    INSERT INTO user_blocks (blocker_id, blocked_id)
    VALUES (_me, _owner)
    ON CONFLICT DO NOTHING;
  END IF;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.report_content(text, text, uuid, text, text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.report_content(text, text, uuid, text, text, uuid) TO authenticated;

-- ---------------------------------------------------------------------------
-- feed_events_for(viewer): 0027's function plus two rules at the end:
-- no activity by people the viewer blocked, no events about items the viewer
-- reported. Still plain LANGUAGE sql STABLE (no SECURITY DEFINER, no SET) so
-- it inlines into get_feed() and the feed_events view.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.feed_events_for(_viewer uuid)
RETURNS TABLE (
  id uuid, type text, created_at timestamptz, payload jsonb,
  actor_id uuid, group_id uuid, item_id uuid, subject_user_id uuid,
  group_ids uuid[], claimed_by_me boolean, category text, visible boolean
)
LANGUAGE sql STABLE
AS $$
SELECT f.*
FROM (
  SELECT
    a.id, a.type, a.created_at, a.payload,
    a.actor_id, a.group_id, a.item_id, a.subject_user_id,
    vis.gids    AS group_ids,
    cl.claimed  AS claimed_by_me,
    CASE a.type
      WHEN 'item_added'         THEN 'items_new'
      WHEN 'item_updated'       THEN CASE WHEN cl.claimed THEN 'items_claimed' ELSE 'items_updated' END
      WHEN 'item_removed'       THEN 'items_claimed'
      WHEN 'member_joined'      THEN 'group_members'
      WHEN 'member_left'        THEN 'group_members'
      WHEN 'member_promoted'    THEN 'group_members'
      WHEN 'list_shared'        THEN 'group_lists'
      WHEN 'secret_santa_drawn' THEN 'secret_santa'
      WHEN 'group_updated'      THEN 'group_updated'
      WHEN 'profile_updated'    THEN 'profile_updated'
    END AS category,
    -- visibility
    (
      (a.type IN ('item_added', 'item_updated')
        AND i.id IS NOT NULL AND NOT i.archived AND NOT i.deleted AND i.shopping_item IS NULL
        AND cardinality(vis.gids) > 0)
      OR (a.type = 'item_removed' AND a.audience_user_id = _viewer)
      OR (a.type IN ('member_joined', 'member_left', 'member_promoted', 'list_shared', 'secret_santa_drawn', 'group_updated')
        -- list_shared is only for separate (child) lists; this also hides older rows for ordinary lists
        AND (a.type <> 'list_shared' OR a.payload->>'child_list' = 'true')
        AND EXISTS (
          SELECT 1 FROM group_members me
          WHERE me.group_id = a.group_id AND me.user_id = _viewer AND me.invite = false
            AND a.created_at >= me.created_at))
      OR (a.type = 'profile_updated'
        AND EXISTS (
          SELECT 1 FROM group_members me
          JOIN group_members them ON them.group_id = me.group_id AND them.user_id = a.actor_id AND them.invite = false
          WHERE me.user_id = _viewer AND me.invite = false))
    ) AS visible
  FROM activity a
  LEFT JOIN items i ON i.id = a.item_id
  CROSS JOIN LATERAL (
    SELECT EXISTS (
      SELECT 1 FROM items_status s WHERE s.item_id = a.item_id AND s.user_id = _viewer
    ) AS claimed
  ) cl
  CROSS JOIN LATERAL (
    -- groups where viewer and item owner are both accepted members AND the item is shared there
    SELECT COALESCE(array_agg(DISTINCT mg.group_id), '{}'::uuid[]) AS gids
    FROM group_members mg
    JOIN group_members og ON og.group_id = mg.group_id AND og.user_id = i.user_id AND og.invite = false
    WHERE a.item_id IS NOT NULL
      AND mg.user_id = _viewer AND mg.invite = false
      AND (
        EXISTS (SELECT 1 FROM profiles p WHERE p.user_id = i.user_id AND p.enable_lists = false)
        OR EXISTS (
          SELECT 1 FROM items_lists il
          JOIN lists_groups lg ON lg.list_id = il.list_id AND lg.user_id = il.user_id
          WHERE il.item_id = i.id AND lg.group_id = mg.group_id)
      )
  ) vis
  WHERE a.actor_id <> _viewer
    AND (a.audience_user_id IS NULL OR a.audience_user_id = _viewer)
) f
WHERE f.visible
  -- a user who turned the Feed off (profiles.enable_feed) gets an empty feed and a 0 unread count
  AND COALESCE((SELECT p.enable_feed FROM profiles p WHERE p.user_id = _viewer), true)
  AND f.category <> ALL (
    COALESCE((SELECT p.feed_hidden FROM profiles p WHERE p.user_id = _viewer), '{}'::text[])
  )
  -- nothing by people the viewer blocked (0028)
  AND NOT EXISTS (
    SELECT 1 FROM user_blocks b WHERE b.blocker_id = _viewer AND b.blocked_id = f.actor_id
  )
  -- nothing about items the viewer reported (0028)
  AND (f.item_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM content_reports r
    WHERE r.reporter_id = _viewer AND r.target_type = 'item' AND r.target_id = f.item_id::text
  ));
$$;

REVOKE EXECUTE ON FUNCTION public.feed_events_for(uuid) FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- Invites: an owner can't add someone who has blocked them (0017 + block).
-- Only direct inserts go through this policy; sign-up from an email invite
-- and joining by invite link are the invitee's own choice.
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS "Owners can add members" ON public.group_members;
CREATE POLICY "Owners can add members"
  ON public.group_members FOR INSERT
  TO authenticated
  WITH CHECK (
    is_group_owner(group_id, auth.uid())
    AND NOT is_blocked_by(user_id)
  );

-- ---------------------------------------------------------------------------
-- Search: people who blocked the caller don't show up. Same signature and
-- body as 0001 otherwise.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.search_profiles(user_search varchar)
RETURNS table(user_id uuid, email text, first_name text, last_name text)
LANGUAGE plpgsql
AS $$
	begin
		return query
			SELECT cast(p.user_id as uuid), cast(p.email as text), cast(p.first_name as text), cast(p.last_name as text)
			FROM profiles p
			WHERE (to_tsvector(concat(p.first_name, ' ', p.last_name)) @@ to_tsquery(user_search) OR p.email = user_search)
				AND NOT public.is_blocked_by(p.user_id);
	end;
$$;
REVOKE EXECUTE ON FUNCTION public.search_profiles(varchar) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.search_profiles(varchar) TO authenticated;

-- ---------------------------------------------------------------------------
-- Terms acceptance
-- ---------------------------------------------------------------------------
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS terms_version int NOT NULL DEFAULT 0;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS terms_accepted_at timestamptz;

-- 0026's handle_new_user(), plus terms_version / terms_accepted_at from the
-- sign-up metadata (options.data.terms_version).
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER SET search_path = public
AS $$
declare
  _terms text := new.raw_user_meta_data ->> 'terms_version';
  _terms_version int := CASE WHEN _terms ~ '^[0-9]{1,6}$' THEN _terms::int ELSE 0 END;
begin
  insert into public.profiles (user_id, email, first_name, last_name, created_at, terms_version, terms_accepted_at)
  values (new.id, new.email,
		  coalesce((select get_name_from_json(cast(new.raw_user_meta_data as json), cast('first_name' as text), cast('name' as text), 1)), ''),
		  coalesce((select get_name_from_json(cast(new.raw_user_meta_data as json), cast('last_name' as text), cast('name' as text), 2)), ''),
		  new.created_at,
		  _terms_version,
		  CASE WHEN _terms_version > 0 THEN now() END);
  insert into public.lists (id, user_id, name) values ('default', new.id, 'Default');

  INSERT INTO group_members (group_id, user_id, owner, invite)
    SELECT group_id, new.id as user_id, owner, false as invite FROM external_invites
    WHERE email = new.email;
  DELETE FROM external_invites WHERE email = new.email;

  return new;
end;
$$;

-- "Users can update own profile." (0001) is USING (auth.uid() = user_id) with
-- no column restrictions, so people can already set their own terms_version
-- and terms_accepted_at. Nothing to change.

-- ---------------------------------------------------------------------------
-- Profiles: signed-in users only (was readable without signing in).
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS "Any one can view profiles" ON public.profiles;
CREATE POLICY "Any one can view profiles"
  ON public.profiles FOR SELECT
  TO authenticated
  USING (true);
