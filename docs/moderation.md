# Moderation runbook

Giftamizer lets people report a user, an item, a list or a group (App Store
guideline 1.2). There is no admin screen and no email: reports land in the
`content_reports` table and are reviewed by hand in Supabase Studio. **Every
report must be acted on within 24 hours.** The schema is in
`volumes/db/giftamizer/0028-ugc-safety.sql`.

What already happened automatically when the report was made:
- The reported item or list is hidden from the person who reported it.
- Reporting a user also blocked them for the reporter: their items, lists and
  Feed activity are hidden from the reporter, and they can no longer invite
  the reporter or find them in search.
- Nobody else is affected yet. Everyone else still sees the content until you
  act on it.

## 1. Check the queue (daily)

Studio → SQL Editor:

```sql
SELECT * FROM open_reports;
```

One row per open report, oldest first. `act_by` is the 24-hour deadline.
Useful columns:

| column | meaning |
| --- | --- |
| `target_type`, `target_id` | `user` / `item` / `group`: the uuid. `list`: the list id, owned by `owner_id` (list ids are only unique per user). |
| `reason`, `details` | what the reporter picked and wrote |
| `reporter_name`, `reporter_email` | who reported it |
| `owner_id`, `owner_name`, `owner_email` | whose content it is (the reported person for `user`; empty for `group`) |
| `group_id`, `group_name` | the group it was seen in (for `group` reports, the group itself) |
| `open_reports_on_target` | how many people reported the same thing |
| `snapshot` | the text and image paths **at the time of the report**, so you can review it even if it was edited or deleted since |

Image paths in `snapshot` (`{ "bucket": ..., "path": ... }`) can be opened in
Studio → Storage. To see the content as it is now:

```sql
SELECT * FROM items WHERE id = '<target_id>';
SELECT * FROM lists WHERE id = '<target_id>' AND user_id = '<owner_id>';
SELECT * FROM profiles WHERE user_id = '<target_id>';
SELECT * FROM groups WHERE id = '<target_id>';
```

## 2. Decide

- **Not a violation** (a misunderstanding, a family joke, a gift idea
  that's fine): dismiss it (step 4). The reporter keeps it hidden for
  themselves.
- **Objectionable content** (offensive, hateful, sexual, harassment, spam):
  remove the content (step 3a).
- **Abusive user** (repeat reports, harassment, hate, a clearly malicious
  account): remove the content **and** eject the user (step 3b). Apple's
  guideline expects offending users to be removed, not just their posts.

When several reports point at the same target, deal with all of them at
once (step 4 closes them together).

## 3a. Remove the content

```sql
-- an item
DELETE FROM items WHERE id = '<target_id>';
-- a list (its items stay on the owner's other lists, or unlisted)
DELETE FROM lists WHERE id = '<target_id>' AND user_id = '<owner_id>';
-- a profile: clear the offending text instead of deleting the account
UPDATE profiles SET bio = '' WHERE user_id = '<target_id>';
UPDATE profiles SET first_name = 'Removed', last_name = '' WHERE user_id = '<target_id>';
-- a group name / Secret Santa name
UPDATE groups SET name = 'Renamed group' WHERE id = '<target_id>';
UPDATE groups SET secret_santa = jsonb_set(secret_santa, '{name}', '"Secret Santa"') WHERE id = '<target_id>';
```

Item and list photos are deleted with the row. A profile or group photo can be
removed in Studio → Storage (`avatars/<user id>`, `groups/<group id>`); also
set `profiles.avatar_token` / `groups.image_token` to `NULL` so the app stops
asking for it.

If the offending word wasn't caught by the filter, add it (applies to every
later save, for everyone):

```sql
INSERT INTO blocked_terms (term) VALUES ('<lowercase word>') ON CONFLICT DO NOTHING;
```

Only add words that have no innocent meaning: the filter matches whole words
in names, item ideas and descriptions, so a word like "cock" or "dyke" would
block gifts for a rooster lover or anyone named Van Dyke.

## 3b. Eject the user

Ban the account so they can't sign in again (Studio → Authentication → find
the user → **Ban user**, or):

```sql
UPDATE auth.users SET banned_until = 'infinity' WHERE id = '<owner_id>';
```

A signed-in session stops working when its access token expires (an hour at
most). To remove their content from every group right away:

```sql
DELETE FROM group_members WHERE user_id = '<owner_id>';
```

For a serious case, delete the account instead (Studio → Authentication →
**Delete user**). This removes their profile, items, lists and memberships.
Their reports about other people are deleted with them; reports about them are
kept.

## 4. Close the report

```sql
-- after acting on it
UPDATE content_reports SET status = 'actioned'
WHERE target_type = '<target_type>' AND target_id = '<target_id>' AND status = 'open';

-- not a violation
UPDATE content_reports SET status = 'dismissed'
WHERE id = '<report id>';
```

`reviewed_at` is filled in automatically. The report then drops out of
`open_reports`. If the same person reports it again, it reopens.

Optionally, tell the reporter in the app (shows in their notifications and on
their phone):

```sql
INSERT INTO notifications (user_id, title, body, icon)
VALUES ('<reporter_id>', 'Thanks for your report', 'We reviewed it and took action.', NULL);
```

## Reference

- Past reports: `SELECT * FROM content_reports ORDER BY created_at DESC;`
- Most-reported users:
  ```sql
  SELECT target_user_id, count(*) FROM content_reports
  GROUP BY target_user_id ORDER BY count(*) DESC LIMIT 20;
  ```
- People can report at most 30 things a day (`report_limit_reached`).
- Blocks are private to the person who made them; nothing needs reviewing.
  To see them: `SELECT * FROM user_blocks;`
