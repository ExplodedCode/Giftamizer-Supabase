-- Custom order for lists and groups, and lists/groups pinned to the sidebar
-- by default. Safe to re-run.
--
-- Lists belong to one user, so their order lives on lists. A group is shared,
-- so each member's order lives on their own group_members row. New lists and
-- new memberships (created, invited or joined) go to the bottom.

-- 1) Columns.
ALTER TABLE public.lists ADD COLUMN IF NOT EXISTS sort_order integer NOT NULL DEFAULT 0;
ALTER TABLE public.group_members ADD COLUMN IF NOT EXISTS sort_order integer NOT NULL DEFAULT 0;

-- 2) Pinned by default. Only new lists and memberships are affected: existing
--    rows keep whatever the user chose.
ALTER TABLE public.lists ALTER COLUMN pinned SET DEFAULT true;
ALTER TABLE public.group_members ALTER COLUMN pinned SET DEFAULT true;

-- 3) Backfill the order the app showed before: the default list first, then
--    by name; groups by name. Only users whose rows are all still 0 (never
--    ordered) are touched, so a re-run never overwrites a custom order.
WITH unordered_users AS (
  SELECT user_id FROM public.lists GROUP BY user_id HAVING bool_and(sort_order = 0)
), ranked AS (
  SELECT l.id, l.user_id,
         row_number() OVER (PARTITION BY l.user_id ORDER BY (l.id = 'default') DESC, lower(l.name), l.created_at, l.id) AS rn
  FROM public.lists l
  JOIN unordered_users u ON u.user_id = l.user_id
)
UPDATE public.lists l
SET sort_order = r.rn
FROM ranked r
WHERE l.id = r.id AND l.user_id = r.user_id
  AND l.sort_order IS DISTINCT FROM r.rn::int;

WITH unordered_users AS (
  SELECT user_id FROM public.group_members GROUP BY user_id HAVING bool_and(sort_order = 0)
), ranked AS (
  SELECT gm.group_id, gm.user_id,
         row_number() OVER (PARTITION BY gm.user_id ORDER BY lower(g.name), gm.created_at, gm.group_id) AS rn
  FROM public.group_members gm
  JOIN public.groups g ON g.id = gm.group_id
  JOIN unordered_users u ON u.user_id = gm.user_id
)
UPDATE public.group_members gm
SET sort_order = r.rn
FROM ranked r
WHERE gm.group_id = r.group_id AND gm.user_id = r.user_id
  AND gm.sort_order IS DISTINCT FROM r.rn::int;

-- 4) New rows go to the bottom of that user's order.
CREATE OR REPLACE FUNCTION public.set_list_sort_order() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
  NEW.sort_order := COALESCE((SELECT max(sort_order) FROM lists WHERE user_id = NEW.user_id), 0) + 1;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS lists_set_sort_order ON public.lists;
CREATE TRIGGER lists_set_sort_order
  BEFORE INSERT ON public.lists
  FOR EACH ROW EXECUTE FUNCTION public.set_list_sort_order();

CREATE OR REPLACE FUNCTION public.set_group_member_sort_order() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
  NEW.sort_order := COALESCE((SELECT max(sort_order) FROM group_members WHERE user_id = NEW.user_id), 0) + 1;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS group_members_set_sort_order ON public.group_members;
CREATE TRIGGER group_members_set_sort_order
  BEFORE INSERT ON public.group_members
  FOR EACH ROW EXECUTE FUNCTION public.set_group_member_sort_order();

-- 5) Save the caller's whole order in one call: position in the array
--    (1-based) becomes sort_order. Only the caller's own rows are written
--    (RLS applies too), and only rows whose position actually changed.
CREATE OR REPLACE FUNCTION public.save_list_order(_list_ids text[]) RETURNS void
  LANGUAGE sql SECURITY INVOKER SET search_path = public AS $$
  UPDATE lists l
  SET sort_order = o.ord::int
  FROM unnest(_list_ids) WITH ORDINALITY AS o(id, ord)
  WHERE l.id = o.id AND l.user_id = auth.uid()
    AND l.sort_order IS DISTINCT FROM o.ord::int;
$$;
REVOKE ALL ON FUNCTION public.save_list_order(text[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.save_list_order(text[]) TO authenticated;

CREATE OR REPLACE FUNCTION public.save_group_order(_group_ids uuid[]) RETURNS void
  LANGUAGE sql SECURITY INVOKER SET search_path = public AS $$
  UPDATE group_members gm
  SET sort_order = o.ord::int
  FROM unnest(_group_ids) WITH ORDINALITY AS o(id, ord)
  WHERE gm.group_id = o.id AND gm.user_id = auth.uid()
    AND gm.sort_order IS DISTINCT FROM o.ord::int;
$$;
REVOKE ALL ON FUNCTION public.save_group_order(uuid[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.save_group_order(uuid[]) TO authenticated;
