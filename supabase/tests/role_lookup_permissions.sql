-- Run as postgres against a migrated local database. Every fixture rolls back.
begin;

do $$
declare
  v_user uuid := gen_random_uuid();
  v_owner uuid := gen_random_uuid();
  v_admin uuid := gen_random_uuid();
begin
  insert into auth.users (id, email) values
    (v_user, 'role-user@example.invalid'),
    (v_owner, 'role-owner@example.invalid'),
    (v_admin, 'role-admin@example.invalid');
  insert into public.vendors (name, owner_user_id) values ('Role lookup host', v_owner);
  insert into public.site_admins (user_id) values (v_admin);
  perform set_config('test.role_user', v_user::text, true);
  perform set_config('test.role_owner', v_owner::text, true);
  perform set_config('test.role_admin', v_admin::text, true);
end $$;

-- Switch the database role as well as the JWT claims so grants and RLS are exercised.
set local role authenticated;

do $$
begin
  perform set_config('request.jwt.claim.sub', current_setting('test.role_user'), true);
  assert not exists (select user_id from public.site_admins where user_id = auth.uid()),
    'A regular user has no admin row and the lookup succeeds';
  assert not exists (select id from public.vendors where owner_user_id = auth.uid()),
    'A regular user has no vendor row and the lookup succeeds';
  assert not exists (select user_id from public.site_admins),
    'Regular users cannot read other admin memberships';
  assert not exists (
    select id from public.vendors where owner_user_id = current_setting('test.role_owner')::uuid
  ), 'Regular users cannot read another vendor owner''s row';
  begin
    insert into public.site_admins (user_id) values (auth.uid());
    raise exception 'A regular user must not be able to grant themselves admin access';
  exception when insufficient_privilege then
    null;
  end;

  perform set_config('request.jwt.claim.sub', current_setting('test.role_owner'), true);
  assert exists (select id from public.vendors where owner_user_id = auth.uid()),
    'A vendor owner can read their own vendor row';
  assert not exists (select user_id from public.site_admins),
    'Vendor owners cannot read admin memberships';
  begin
    insert into public.site_admins (user_id) values (auth.uid());
    raise exception 'A vendor must not be able to grant themselves admin access';
  exception when insufficient_privilege then
    null;
  end;

  perform set_config('request.jwt.claim.sub', current_setting('test.role_admin'), true);
  assert exists (select user_id from public.site_admins where user_id = auth.uid()),
    'An admin can read their own membership';
end $$;

rollback;
