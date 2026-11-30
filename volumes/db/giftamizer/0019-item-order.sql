-- Custom item order, plus "loved" (Most Wanted) and "pinned" items.
-- GitHub issues #16, #22 and #39. Safe to re-run.
--
-- One order per user, stored on items. It is deliberately not per list or per
-- group: an item can sit on several lists, and a member's view of a group
-- merges every list shared with it, so each view is a filtered slice of this
-- single order. Loved items are shown first, then pinned, then the rest; the
-- frontend ranks those sections and sort_order orders items inside each one.
-- New items go to the top (newest first).

-- 1) Columns.
ALTER TABLE public.items ADD COLUMN IF NOT EXISTS sort_order integer NOT NULL DEFAULT 0;
ALTER TABLE public.items ADD COLUMN IF NOT EXISTS pinned boolean NOT NULL DEFAULT false;
ALTER TABLE public.items ADD COLUMN IF NOT EXISTS loved boolean NOT NULL DEFAULT false;

-- 2) Only recompute link domains when links are written. It ran on every
--    update before, so a reorder re-parsed every link (ts_debug) of every
--    moved row. Saving an item always writes links, so edits behave as before.
DROP TRIGGER IF EXISTS update_item_domains ON public.items;
CREATE TRIGGER update_item_domains
  BEFORE INSERT OR UPDATE OF links ON public.items
  FOR EACH ROW EXECUTE FUNCTION public.get_link_domains();

-- 3) Backfill newest first. Only users whose items are all still 0 (never
--    ordered) are touched, so a re-run never overwrites a custom order.
WITH unordered_users AS (
  SELECT user_id
  FROM public.items
  GROUP BY user_id
  HAVING bool_and(sort_order = 0)
), ranked AS (
  SELECT i.id,
         row_number() OVER (PARTITION BY i.user_id ORDER BY i.created_at DESC NULLS LAST, i.id) AS rn
  FROM public.items i
  JOIN unordered_users u ON u.user_id = i.user_id
)
UPDATE public.items i
SET sort_order = r.rn
FROM ranked r
WHERE i.id = r.id
  AND i.sort_order IS DISTINCT FROM r.rn::int;

CREATE INDEX IF NOT EXISTS items_user_id_sort_order_idx ON public.items (user_id, sort_order);

-- 4) New items go above everything the user already has. Runs as the
--    inserting user, whose own items RLS already lets them read.
CREATE OR REPLACE FUNCTION public.set_item_sort_order() RETURNS trigger
    LANGUAGE plpgsql SET search_path = public
AS $$
BEGIN
  NEW.sort_order := COALESCE((SELECT min(sort_order) FROM items WHERE user_id = NEW.user_id), 1) - 1;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS items_set_sort_order ON public.items;
CREATE TRIGGER items_set_sort_order
  BEFORE INSERT ON public.items
  FOR EACH ROW EXECUTE FUNCTION public.set_item_sort_order();

-- 5) Saves the whole order in one statement. _item_ids is the caller's items
--    in their new order (position = array index, starting at 1); an item is
--    pinned/loved when its id is in _pinned_ids/_loved_ids. Items that aren't
--    in _item_ids (e.g. created in another tab) are left as they are.
--    SECURITY INVOKER: the owner-only items UPDATE policy applies as well as
--    the explicit user_id check. Unchanged rows are skipped.
CREATE OR REPLACE FUNCTION public.save_item_order(
    _item_ids uuid[],
    _pinned_ids uuid[] DEFAULT '{}',
    _loved_ids uuid[] DEFAULT '{}'
) RETURNS void
    LANGUAGE sql SECURITY INVOKER SET search_path = public
AS $$
  UPDATE items i
  SET sort_order = o.ord::int,
      pinned = COALESCE(i.id = ANY(_pinned_ids), false),
      loved = COALESCE(i.id = ANY(_loved_ids), false)
  FROM unnest(_item_ids) WITH ORDINALITY AS o(id, ord)
  WHERE i.id = o.id
    AND i.user_id = auth.uid()
    AND (i.sort_order, i.pinned, i.loved) IS DISTINCT FROM
        (o.ord::int, COALESCE(i.id = ANY(_pinned_ids), false), COALESCE(i.id = ANY(_loved_ids), false));
$$;
REVOKE EXECUTE ON FUNCTION public.save_item_order(uuid[], uuid[], uuid[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.save_item_order(uuid[], uuid[], uuid[]) TO authenticated;
