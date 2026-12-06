--
-- Let people sign up without a name. Safe to re-run.
--
-- Sign in with Apple does not put a name in the identity token, so raw_user_meta_data has none and
-- handle_new_user() inserted NULL into profiles.first_name / last_name, which are NOT NULL. The
-- insert failed ("Database error saving new user") and the person could not sign up. Store an empty
-- string instead; the app fills the name in right after sign-in when Apple provides one.
--
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER SET search_path = public
AS $$
begin
  insert into public.profiles (user_id, email, first_name, last_name, created_at)
  values (new.id, new.email,
		  coalesce((select get_name_from_json(cast(new.raw_user_meta_data as json), cast('first_name' as text), cast('name' as text), 1)), ''),
		  coalesce((select get_name_from_json(cast(new.raw_user_meta_data as json), cast('last_name' as text), cast('name' as text), 2)), ''),
		  new.created_at);
  insert into public.lists (id, user_id, name) values ('default', new.id, 'Default');

  INSERT INTO group_members (group_id, user_id, owner, invite)
    SELECT group_id, new.id as user_id, owner, false as invite FROM external_invites
    WHERE email = new.email;
  DELETE FROM external_invites WHERE email = new.email;

  return new;
end;
$$;
