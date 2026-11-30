-- Group visibility fixes for items, lists, item images and claims.
-- Safe to re-run: DROP POLICY IF EXISTS + CREATE POLICY, CREATE OR REPLACE FUNCTION.
--
-- 1) Lists were matched on list_id only. lists' primary key is
--    (id, user_id): list ids are only unique per user, and every user has a
--    list called 'default'. So anyone could create a group, share their own
--    'default' list with it, and then pass the group-member checks for every
--    item on *every* user's default list (plus its images, its claim status,
--    and the right to claim it). The joins now compare
--    (list_id, user_id), the way feed_events (0016) already does.
--
-- 2) Users with lists turned off (profiles.enable_lists = false, the
--    default) had every item visible to *every* signed-in user: that branch
--    of "Group members can select items" never checked group membership. It
--    now needs a group that both the viewer and the item owner have joined,
--    the same rule can_claim_item has always used for these users.
--
-- 3) Pending invitees (group_members.invite = true) passed every check, so
--    being invited was enough to see a group's lists before accepting. The
--    viewer's membership must now be accepted. (The frontend already hides
--    groups you have only been invited to, so nothing visible changes.)
--
-- 4) items_lists INSERT/UPDATE only checked the row's user_id, so a user
--    could put someone else's item on one of their own lists. Group members
--    of a group that list is shared with would then see that item. The caller
--    must now own the item. Rows like that which already exist are ignored by
--    the new SELECT policies, which also require the item's owner to match
--    the list's owner; see deploy.md for a query that finds them.
--
-- Item images (table and storage) now defer to items' RLS instead of
-- repeating its rules, so they can't drift apart again. items_lists must NOT
-- do the same: items' own policy reads items_lists, which would recurse.
--
-- Not changed here: list images are stored as lists/{list_id}, so every
-- user's 'default' list maps to the same object. That needs a path change,
-- not a policy change.

-- ---------------------------------------------------------------------------
-- items
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS "Group members can select items" ON items;
CREATE POLICY "Group members can select items"
  ON items FOR SELECT
  TO authenticated
  USING (
    -- owner has lists turned off: everything is visible to people they share
    -- an accepted group with
    (
      EXISTS (
        SELECT 1 FROM profiles
        WHERE profiles.user_id = items.user_id AND profiles.enable_lists = false
      )
      AND EXISTS (
        SELECT 1
        FROM group_members me
        JOIN group_members owner_gm
          ON owner_gm.group_id = me.group_id
          AND owner_gm.user_id = items.user_id
          AND owner_gm.invite = false
        WHERE me.user_id = auth.uid() AND me.invite = false
      )
    )
    -- otherwise: the item is on one of its owner's lists that is shared with
    -- a group the viewer has joined
    OR EXISTS (
      SELECT 1
      FROM group_members gm
      JOIN lists_groups lg ON lg.group_id = gm.group_id
      JOIN items_lists il ON il.list_id = lg.list_id AND il.user_id = lg.user_id
      WHERE gm.user_id = auth.uid()
        AND gm.invite = false
        AND il.item_id = items.id
        AND il.user_id = items.user_id
    )
  );

-- ---------------------------------------------------------------------------
-- lists
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS "Group members can select lists" ON lists;
CREATE POLICY "Group members can select lists"
  ON lists FOR SELECT
  TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM group_members gm
      JOIN lists_groups lg ON lg.group_id = gm.group_id
      WHERE gm.user_id = auth.uid()
        AND gm.invite = false
        AND lg.list_id = lists.id
        AND lg.user_id = lists.user_id
    )
  );

-- ---------------------------------------------------------------------------
-- items_lists
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS "Group members can select items_lists" ON items_lists;
CREATE POLICY "Group members can select items_lists"
  ON items_lists FOR SELECT
  TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM group_members gm
      JOIN lists_groups lg ON lg.group_id = gm.group_id
      WHERE gm.user_id = auth.uid()
        AND gm.invite = false
        AND lg.list_id = items_lists.list_id
        AND lg.user_id = items_lists.user_id
    )
    -- is_item_owner is SECURITY DEFINER, so this doesn't go through items' RLS
    -- (which reads items_lists and would recurse)
    AND is_item_owner(items_lists.item_id, items_lists.user_id)
  );

-- The list side is already enforced by the (list_id, user_id) foreign key to
-- lists. The item side wasn't checked at all.
DROP POLICY IF EXISTS "Users can add own items_lists" ON items_lists;
CREATE POLICY "Users can add own items_lists"
  ON items_lists FOR INSERT
  TO authenticated
  WITH CHECK (user_id = auth.uid() AND is_item_owner(item_id, auth.uid()));

-- Without a WITH CHECK, UPDATE reused USING for the new row, so an own row
-- could be repointed at someone else's item_id.
DROP POLICY IF EXISTS "Users can update own items_lists" ON items_lists;
CREATE POLICY "Users can update own items_lists"
  ON items_lists FOR UPDATE
  TO authenticated
  USING (user_id = auth.uid())
  WITH CHECK (user_id = auth.uid() AND is_item_owner(item_id, auth.uid()));

-- ---------------------------------------------------------------------------
-- item_images: visible to group members exactly when the item is
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS "Group members can select item_images" ON item_images;
CREATE POLICY "Group members can select item_images"
  ON item_images FOR SELECT
  TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM items
      WHERE items.id = item_images.item_id AND items.user_id = item_images.user_id
    )
  );

-- ---------------------------------------------------------------------------
-- Storage
-- ---------------------------------------------------------------------------
-- items bucket: objects are "{itemId}/{imageId}" (0014). Readable by the item
-- owner, or by anyone items' RLS lets see the item.
DROP POLICY IF EXISTS "allow item image select" ON storage.objects;
CREATE POLICY "allow item image select"
  ON storage.objects
  AS PERMISSIVE
  FOR SELECT
  TO authenticated
  USING (
    (bucket_id = 'items'::text)
    AND (
      is_item_owner(try_cast_uuid((storage.foldername(objects.name))[1]), auth.uid())
      OR EXISTS (
        -- objects.name must stay qualified: items has its own "name" column
        SELECT 1 FROM items
        WHERE items.id = try_cast_uuid((storage.foldername(objects.name))[1])
      )
    )
  );

-- lists bucket: objects are named after the list id alone, so there is no
-- owner to compare against (see the note at the top). Only the invite check
-- changes here.
DROP POLICY IF EXISTS "allow list image select" ON storage.objects;
CREATE POLICY "allow list image select"
  ON storage.objects
  AS PERMISSIVE
  FOR SELECT
  TO authenticated
  USING (
    (bucket_id = 'lists'::text)
    AND (
      is_list_owner(objects.name, auth.uid())
      OR EXISTS (
        SELECT 1
        FROM group_members gm
        JOIN lists_groups lg ON lg.group_id = gm.group_id
        WHERE gm.user_id = auth.uid()
          AND gm.invite = false
          AND lg.list_id = objects.name
      )
    )
  );

-- ---------------------------------------------------------------------------
-- Claims (items_status). Same joins as above. Otherwise unchanged from
-- can_claim_item in 0007 and can_view_item_status in 0012.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION can_claim_item (userid UUID, itemid UUID)
RETURNS BOOL AS $$
DECLARE
  item_row record;
  enable_lists boolean;
BEGIN
  SELECT * INTO item_row FROM items WHERE items.id = itemid;
  SELECT profiles.enable_lists INTO enable_lists FROM profiles WHERE profiles.user_id = item_row.user_id;

  IF item_row.shopping_item IS NOT NULL AND item_row.user_id = userid THEN
    RETURN true;
  END IF;

  IF item_row IS NULL OR item_row.user_id = userid THEN
    RETURN false;
  END IF;

  IF enable_lists = true THEN
    RETURN EXISTS (
      SELECT 1
      FROM group_members gm
      JOIN lists_groups lg ON lg.group_id = gm.group_id
      JOIN items_lists il ON il.list_id = lg.list_id AND il.user_id = lg.user_id
      WHERE
        gm.user_id = userid
        AND gm.invite = false
        AND il.item_id = itemid
        AND il.user_id = item_row.user_id
    );
  ELSE
    RETURN EXISTS (
      SELECT 1
      FROM group_members gm1
      JOIN group_members gm2 ON gm1.group_id = gm2.group_id
      WHERE
        gm1.user_id = userid AND gm1.invite = false
        AND gm2.user_id = item_row.user_id AND gm2.invite = false
    );
  END IF;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION can_view_item_status(userid UUID, itemid UUID)
RETURNS BOOL AS $$
DECLARE
  item_row record;
  enable_lists boolean;
BEGIN
  SELECT * INTO item_row FROM items WHERE items.id = itemid;
  SELECT profiles.enable_lists INTO enable_lists FROM profiles WHERE profiles.user_id = item_row.user_id;

  IF item_row.shopping_item IS NOT NULL AND item_row.user_id = userid THEN
    RETURN true;
  END IF;

  IF item_row IS NULL THEN
    RETURN false;
  END IF;

  IF item_row.user_id = userid THEN
    RETURN is_child_list_item(itemid, userid);
  END IF;

  IF enable_lists = true THEN
    RETURN EXISTS (
      SELECT 1
      FROM group_members gm
      JOIN lists_groups lg ON lg.group_id = gm.group_id
      JOIN items_lists il ON il.list_id = lg.list_id AND il.user_id = lg.user_id
      WHERE
        gm.user_id = userid
        AND gm.invite = false
        AND il.item_id = itemid
        AND il.user_id = item_row.user_id
    );
  ELSE
    RETURN EXISTS (
      SELECT 1
      FROM group_members gm1
      JOIN group_members gm2 ON gm1.group_id = gm2.group_id
      WHERE
        gm1.user_id = userid AND gm1.invite = false
        AND gm2.user_id = item_row.user_id AND gm2.invite = false
    );
  END IF;
END;
$$ LANGUAGE plpgsql;

-- Unused by any policy (items_status uses the two-argument version), kept in
-- step with it anyway.
CREATE OR REPLACE FUNCTION can_view_item_status(itemid UUID)
RETURNS BOOL AS $$
DECLARE
  item_row record;
  enable_lists boolean;
BEGIN
  SELECT * INTO item_row FROM items WHERE items.id = itemid;
  SELECT profiles.enable_lists INTO enable_lists FROM profiles WHERE profiles.user_id = item_row.user_id;

  IF item_row IS NULL THEN
    RETURN false;
  END IF;

  IF item_row.user_id = auth.uid() THEN
    RETURN is_child_list_item(itemid, auth.uid());
  END IF;

  IF enable_lists = true THEN
    RETURN EXISTS (
      SELECT 1
      FROM group_members gm
      JOIN lists_groups lg ON lg.group_id = gm.group_id
      JOIN items_lists il ON il.list_id = lg.list_id AND il.user_id = lg.user_id
      WHERE
        gm.user_id = auth.uid()
        AND gm.invite = false
        AND il.item_id = itemid
        AND il.user_id = item_row.user_id
    );
  ELSE
    RETURN EXISTS (
      SELECT 1
      FROM group_members gm1
      JOIN group_members gm2 ON gm1.group_id = gm2.group_id
      WHERE
        gm1.user_id = auth.uid() AND gm1.invite = false
        AND gm2.user_id = item_row.user_id AND gm2.invite = false
    );
  END IF;
END;
$$ LANGUAGE plpgsql;
