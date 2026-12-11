-- Feed notifications: an opt-in notification when there is something new in
-- your feed. Safe to re-run.
--
-- Design notes
--  * Opt-in per user (profiles.feed_notify, off by default), set from the
--    Feed page's filter menu.
--  * Only events the person would see in their own feed count, so the
--    categories they hid from the feed (profiles.feed_hidden) never notify,
--    and nothing does when the Feed is turned off (profiles.enable_feed).
--    To keep that true, visibility lives in ONE place: feed_events_for(viewer)
--    below. The feed_events view (0016) now reads from it for auth.uid().
--  * Notifications are sent a couple of minutes late, on purpose, by a
--    pg_cron job that runs send_feed_notifications() every minute (not from
--    the activity triggers). Timing, all in send_feed_notifications():
--      - it waits for two quiet minutes (no new activity anywhere),
--      - but never more than 15 minutes, so steady activity can't hold
--        notifications back forever,
--      - and an event is at least a minute old before it's sent.
--    So a notification usually arrives 2-3 minutes after the last change.
--    Why not send from the trigger, the moment the event is recorded:
--      1. Nobody can see the event yet. A new item is saved first and put on
--         its lists just after, and who sees an item depends on its lists and
--         the groups they're shared with. At insert time the recipient list
--         would be empty or wrong.
--      2. Bursts. People add several items in a row, or make several edits.
--         Waiting for a quiet moment makes "Ben added six items" one
--         notification per person instead of six (0016 already folds repeated
--         edits of one item within 30 minutes into one activity row).
--      3. Quick take-backs. An item archived or deleted right after drops out
--         of the feed, so nobody is notified about something already gone.
--      4. Saving stays fast. Working out recipients, text and pictures for
--         everyone runs in the job, not inside the transaction of whoever made
--         the change.
--    Shorter waits are possible (the one-minute minimum is what covers 1);
--    the cost is more separate notifications when someone works slowly.
--  * Each person gets one row in `notifications` per run, so it shows in the
--    in-app list and reaches their phones through the existing push trigger
--    (0023). Action 'openFeed' opens the Feed.
--  * activity.notified_at marks events already handled, so a later edit that
--    folds into the same activity row (0016's coalescing) never re-notifies.
--  * Each notification carries the picture the Feed shows for its event (the
--    item's photo, the person's profile photo, the group's photo...) as a
--    storage reference in notifications.image. The push function signs it for
--    the phone; the app signs it for the in-app list. Buckets stay private.

-- ---------------------------------------------------------------------------
-- Columns
-- ---------------------------------------------------------------------------
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS feed_notify boolean NOT NULL DEFAULT false;

ALTER TABLE public.activity ADD COLUMN IF NOT EXISTS notified_at timestamptz;

-- { "bucket": "items", "path": "<item id>/<image id>" } or NULL. Any
-- notification may use it; only feed notifications set it today.
ALTER TABLE public.notifications ADD COLUMN IF NOT EXISTS image jsonb;

-- Events from before this migration are history, not news.
UPDATE public.activity SET notified_at = created_at
WHERE notified_at IS NULL AND created_at < now() - interval '1 hour';

CREATE INDEX IF NOT EXISTS activity_unnotified_idx ON public.activity (created_at) WHERE notified_at IS NULL;

-- ---------------------------------------------------------------------------
-- feed_events_for(viewer): 0016's feed_events view with the viewer as a
-- parameter instead of auth.uid(). Same columns, same rules.
--
-- Plain LANGUAGE sql, STABLE, not SECURITY DEFINER and no SET clause, so the
-- planner inlines it into the query that calls it: get_feed()'s ORDER BY /
-- LIMIT / WHERE still push down to the (created_at, id) index as before.
-- Callers are SECURITY DEFINER functions; clients cannot call it.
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
  );
$$;

REVOKE EXECUTE ON FUNCTION public.feed_events_for(uuid) FROM PUBLIC, anon, authenticated;

-- Same columns as before, so get_feed() and get_feed_unread_count() are unchanged.
CREATE OR REPLACE VIEW public.feed_events AS
SELECT * FROM public.feed_events_for(auth.uid());

REVOKE ALL ON public.feed_events FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- feed_notification_text(): one event as a sentence, worded like the Feed page
-- (FeedEventRow.tsx in the app).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.feed_person_name(_user uuid)
RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
  SELECT COALESCE(
    (SELECT NULLIF(trim(coalesce(p.first_name, '') || ' ' || coalesce(p.last_name, '')), '') FROM profiles p WHERE p.user_id = _user),
    'Someone');
$$;

CREATE OR REPLACE FUNCTION public.feed_notification_text(_activity uuid, _viewer uuid)
RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
  SELECT CASE a.type
    WHEN 'item_added'   THEN n.actor || ' added ' || COALESCE(i.name, 'an item')
    WHEN 'item_updated' THEN n.actor || ' updated ' || COALESCE(i.name, 'an item')
    WHEN 'item_removed' THEN n.actor || ' removed ' || COALESCE(i.name, a.payload->>'name', 'an item') || ', which you claimed'
    WHEN 'member_joined' THEN n.actor || ' joined ' || n.grp
    WHEN 'member_left' THEN
      CASE WHEN (a.payload->>'removed')::boolean
        THEN n.actor || ' removed ' || n.subject || ' from ' || n.grp
        ELSE n.actor || ' left ' || n.grp
      END
    WHEN 'member_promoted' THEN
      n.actor || ' made ' || CASE WHEN a.subject_user_id = _viewer THEN 'you' ELSE n.subject END || ' a co-owner of ' || n.grp
    WHEN 'list_shared' THEN n.actor || ' added ' || COALESCE(a.payload->>'list_name', 'a list') || ' to ' || n.grp
    WHEN 'secret_santa_drawn' THEN
      n.actor || CASE WHEN (a.payload->>'redraw')::boolean THEN ' redrew' ELSE ' drew' END
        || ' names for ' || COALESCE(NULLIF(a.payload->>'name', ''), 'Secret Santa') || ' in ' || n.grp
    WHEN 'group_updated' THEN
      CASE WHEN a.payload ? 'old_name' AND a.payload ? 'new_name'
        THEN n.actor || ' renamed ' || (a.payload->>'old_name') || ' to ' || (a.payload->>'new_name')
        ELSE n.actor || ' updated ' || n.grp
      END
    WHEN 'profile_updated' THEN n.actor || ' updated their profile'
    ELSE n.actor || ' made a change'
  END
  FROM activity a
  LEFT JOIN items i ON i.id = a.item_id
  CROSS JOIN LATERAL (
    SELECT
      feed_person_name(a.actor_id) AS actor,
      feed_person_name(a.subject_user_id) AS subject,
      COALESCE((SELECT g.name FROM groups g WHERE g.id = a.group_id), 'a group') AS grp
  ) n
  WHERE a.id = _activity;
$$;

-- ---------------------------------------------------------------------------
-- feed_notification_image(): the picture for one event, as a storage
-- reference ({ bucket, path }), or NULL when there is none.
--   item events          -> the item's first photo
--   profile updates      -> the person's profile photo
--   members joining, leaving, promoted -> that member's profile photo
--   group changes, Secret Santa -> the group's photo
--   a separate list added -> the list's photo, else the group's
-- Falling back to the profile photo of whoever made the change.
-- Paths match the app's (lib/useSupabase/storageUrls.ts callers).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.feed_notification_image(_activity uuid)
RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
  WITH a AS (SELECT * FROM activity WHERE id = _activity),
  pics AS (
    SELECT
      (SELECT jsonb_build_object('bucket', 'items', 'path', ii.item_id || '/' || ii.id)
         FROM item_images ii WHERE ii.item_id = a.item_id
         ORDER BY ii.position, ii.created_at LIMIT 1) AS item,
      (SELECT jsonb_build_object('bucket', 'avatars', 'path', p.user_id::text)
         FROM profiles p WHERE p.user_id = a.actor_id AND p.avatar_token IS NOT NULL AND p.avatar_token <> -1) AS actor,
      (SELECT jsonb_build_object('bucket', 'avatars', 'path', p.user_id::text)
         FROM profiles p WHERE p.user_id = a.subject_user_id AND p.avatar_token IS NOT NULL AND p.avatar_token <> -1) AS subject,
      (SELECT jsonb_build_object('bucket', 'groups', 'path', g.id::text)
         FROM groups g WHERE g.id = a.group_id AND g.image_token IS NOT NULL AND g.image_token <> -1) AS grp,
      (SELECT jsonb_build_object('bucket', 'lists', 'path', l.id)
         FROM lists l WHERE l.id = a.payload->>'list_id' AND l.user_id = a.actor_id
           AND l.avatar_token IS NOT NULL AND l.avatar_token <> -1) AS list,
      a.type
    FROM a
  )
  SELECT CASE
    WHEN type IN ('item_added', 'item_updated', 'item_removed')      THEN COALESCE(item, actor)
    WHEN type = 'profile_updated'                                    THEN actor
    WHEN type IN ('member_joined', 'member_left', 'member_promoted') THEN COALESCE(subject, actor)
    WHEN type IN ('group_updated', 'secret_santa_drawn')             THEN COALESCE(grp, actor)
    WHEN type = 'list_shared'                                        THEN COALESCE(list, grp, actor)
    ELSE actor
  END
  FROM pics;
$$;

-- ---------------------------------------------------------------------------
-- send_feed_notifications(): run by pg_cron every minute. Returns how many
-- people were notified.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.send_feed_notifications()
RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  _ids  uuid[];
  _sent int := 0;
BEGIN
  -- Wait for two quiet minutes, so a burst of changes is sent together,
  -- unless something has already waited 15 minutes.
  IF EXISTS (SELECT 1 FROM activity WHERE notified_at IS NULL AND created_at > now() - interval '2 minutes')
     AND NOT EXISTS (SELECT 1 FROM activity WHERE notified_at IS NULL AND created_at < now() - interval '15 minutes') THEN
    RETURN 0;
  END IF;

  -- Claim everything at least a minute old (a new item's lists are linked
  -- just after the item itself is saved). SKIP LOCKED: an overlapping run
  -- never sends the same event twice. Events over an hour old (the job was
  -- down) are marked without sending: by now they are history, not news.
  WITH batch AS (
    SELECT a.id FROM activity a
    WHERE a.notified_at IS NULL AND a.created_at <= now() - interval '1 minute'
    FOR UPDATE SKIP LOCKED
  ), marked AS (
    UPDATE activity a SET notified_at = now()
    FROM batch WHERE a.id = batch.id
    RETURNING a.id, a.created_at
  )
  SELECT COALESCE(array_agg(m.id) FILTER (WHERE m.created_at > now() - interval '1 hour'), '{}'::uuid[])
  INTO _ids FROM marked m;

  IF cardinality(_ids) = 0 THEN RETURN 0; END IF;

  -- One notification per person who opted in, about the events they can see.
  -- feed_events_for() already drops hidden categories and a turned-off Feed.
  -- The text and picture are the newest event's; the rest are counted.
  INSERT INTO notifications (user_id, title, body, icon, action, image)
  SELECT
    r.user_id,
    'New in your feed',
    feed_notification_text(r.latest, r.user_id) || CASE
      WHEN r.n = 1 THEN ''
      WHEN r.n = 2 THEN ', and 1 more update'
      ELSE ', and ' || (r.n - 1) || ' more updates'
    END,
    'Feed',
    'openFeed',
    feed_notification_image(r.latest)
  FROM (
    SELECT
      p.user_id,
      count(*) AS n,
      (array_agg(f.id ORDER BY f.created_at DESC, f.id DESC))[1] AS latest
    FROM profiles p
    CROSS JOIN LATERAL feed_events_for(p.user_id) f
    WHERE p.feed_notify AND p.enable_feed AND f.id = ANY(_ids)
    GROUP BY p.user_id
  ) r;

  GET DIAGNOSTICS _sent = ROW_COUNT;
  RETURN _sent;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.feed_person_name(uuid)              FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.feed_notification_text(uuid, uuid)  FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.feed_notification_image(uuid)       FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.send_feed_notifications()           FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 0023's push trigger, now also passing the picture along.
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
    body := jsonb_strip_nulls(jsonb_build_object(
      'user_id', NEW.user_id,
      'title', NEW.title,
      'body', NEW.body,
      'action', NEW.action,
      'image', NEW.image
    )),
    timeout_milliseconds := 5000
  );
  RETURN NEW;
EXCEPTION WHEN OTHERS THEN
  RAISE WARNING 'push notification not sent: %', SQLERRM;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- ---------------------------------------------------------------------------
-- Every minute. cron.schedule() with an existing job name updates it.
-- ---------------------------------------------------------------------------
CREATE EXTENSION IF NOT EXISTS pg_cron;

SELECT cron.schedule(
  'send-feed-notifications',
  '* * * * *',
  $cron$ SELECT public.send_feed_notifications(); $cron$
);
