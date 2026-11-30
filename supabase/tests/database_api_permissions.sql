-- Run as postgres against a migrated database. All fixtures and changes roll back.
begin;

create temporary table permission_fixture as
select gen_random_uuid() as buyer, gen_random_uuid() as other_buyer,
  gen_random_uuid() as owner, gen_random_uuid() as other_owner,
  gen_random_uuid() as admin, gen_random_uuid() as vendor,
  gen_random_uuid() as other_vendor, gen_random_uuid() as activity,
  gen_random_uuid() as draft_activity, gen_random_uuid() as other_activity,
  gen_random_uuid() as accommodation, gen_random_uuid() as draft_accommodation,
  gen_random_uuid() as slot, gen_random_uuid() as customer_order,
  gen_random_uuid() as other_order;
grant select on permission_fixture to anon, authenticated, service_role;

create function pg_temp.expect_permission_denied(p_sql text)
returns void language plpgsql as $$
begin
  execute p_sql;
  raise exception 'Expected permission denied: %', p_sql;
exception when insufficient_privilege then
  null;
end $$;

do $$
declare f record;
begin
  select * into f from permission_fixture;
  insert into auth.users (id, email) values
    (f.buyer, 'permissions-buyer@example.invalid'),
    (f.other_buyer, 'permissions-other-buyer@example.invalid'),
    (f.owner, 'permissions-owner@example.invalid'),
    (f.other_owner, 'permissions-other-owner@example.invalid'),
    (f.admin, 'permissions-admin@example.invalid');
  insert into public.site_admins (user_id) values (f.admin);
  insert into public.vendors (id, name, owner_user_id, personal_phone) values
    (f.vendor, 'Public test host', f.owner, 'private-phone'),
    (f.other_vendor, 'Other test host', f.other_owner, 'other-private-phone');
  insert into public.activities (id, vendor_id, title, category, status) values
    (f.activity, f.vendor, 'Public test activity', 'culture', 'published'),
    (f.draft_activity, f.vendor, 'Draft test activity', 'culture', 'draft'),
    (f.other_activity, f.other_vendor, 'Other draft activity', 'culture', 'draft');
  insert into public.accommodations (id, vendor_id, name, accommodation_type, status) values
    (f.accommodation, f.vendor, 'Public test stay', 'villa', 'published'),
    (f.draft_accommodation, f.vendor, 'Draft test stay', 'villa', 'draft');
  insert into public.activity_images (activity_id, image_url) values
    (f.activity, 'https://example.invalid/public.jpg'),
    (f.draft_activity, 'https://example.invalid/private.jpg');
  insert into public.accommodation_images (accommodation_id, image_url) values
    (f.accommodation, 'https://example.invalid/public-stay.jpg');
  insert into public.availability_slots
    (id, activity_id, vendor_id, starts_at, ends_at, max_capacity)
    values (f.slot, f.activity, f.vendor, now() + interval '30 days', now() + interval '31 days', 10);
  insert into public.orders (id, user_id, subtotal_cents, total_cents) values
    (f.customer_order, f.buyer, 1000, 1000), (f.other_order, f.other_buyer, 1000, 1000);
  insert into public.cart_lines
    (user_id, line_type, slot_id, participants, unit_price_cents, line_subtotal_cents, line_total_cents)
    values (f.buyer, 'activity', f.slot, 1, 1000, 1000, 1000),
      (f.other_buyer, 'activity', f.slot, 1, 1000, 1000, 1000);
  insert into public.activity_bookings
    (slot_id, activity_id, user_id, vendor_id, order_id, participants, unit_price_cents, subtotal_cents, total_cents)
    values (f.slot, f.activity, f.buyer, f.vendor, f.customer_order, 1, 1000, 1000, 1000);
  insert into public.accommodation_bookings
    (accommodation_id, user_id, vendor_id, order_id, check_in, check_out, guests,
      status, unit_price_cents, subtotal_cents, total_cents)
    values (f.accommodation, f.buyer, f.vendor, f.customer_order,
      current_date + 40, current_date + 42, 1, 'confirmed', 1000, 2000, 2000);
end $$;

set local role authenticated;
do $$
declare f record; changed integer;
begin
  select * into f from permission_fixture;
  perform set_config('request.jwt.claim.sub', f.buyer::text, true);
  assert not public.is_site_admin(), 'Regular-user admin checks terminate and return false';
  assert not exists (select 1 from public.site_admins), 'Admin memberships stay private';
  assert exists (select 1 from public.activities where id = f.activity), 'Users see published activities';
  assert not exists (select 1 from public.activities where id = f.draft_activity), 'Users cannot see drafts';
  assert exists (select 1 from public.profiles where id = f.buyer), 'Users see their own profile';
  assert not exists (select 1 from public.profiles where id = f.other_buyer), 'Other profiles stay private';
  assert exists (select 1 from public.orders where id = f.customer_order), 'Users see their own orders';
  assert not exists (select 1 from public.orders where id = f.other_order), 'Other orders stay private';
  assert not exists (select 1 from public.cart_lines where user_id = f.other_buyer), 'Other carts stay private';
  assert exists (select 1 from public.activity_bookings where order_id = f.customer_order), 'Users see their activity bookings';
  assert exists (select 1 from public.accommodation_bookings where order_id = f.customer_order), 'Users see their stay bookings';
  update public.profiles set display_name = 'Updated buyer' where id = f.buyer;
  get diagnostics changed = row_count;
  assert changed = 1, 'Users can update their own profile';
  insert into public.notification_preferences (user_id, email_enabled)
    values (f.buyer, false)
    on conflict (user_id) do update set email_enabled = false;
  assert exists (select 1 from public.notification_preferences where user_id = f.buyer and not email_enabled),
    'Users can maintain their notification preferences';
  perform pg_temp.expect_permission_denied(format(
    'update public.notification_preferences set email_suppressed_at = now() where user_id = %L', f.buyer));
  update public.cart_lines set participants = 2 where user_id = f.buyer;
  get diagnostics changed = row_count;
  assert changed = 1, 'Users can update their own cart';
  update public.cart_lines set participants = 2 where user_id = f.other_buyer;
  get diagnostics changed = row_count;
  assert changed = 0, 'Users cannot update another cart';
  update public.activities set title = 'Not allowed' where id = f.activity;
  get diagnostics changed = row_count;
  assert changed = 0, 'Regular users cannot edit vendor listings';
  perform pg_temp.expect_permission_denied(format('insert into public.site_admins (user_id) values (%L)', f.buyer));
  perform pg_temp.expect_permission_denied(format(
    'insert into public.vendors (owner_user_id, name) values (%L, %L)', f.buyer, 'Self promotion'));
  perform pg_temp.expect_permission_denied('select * from public.stripe_webhook_events');
  perform pg_temp.expect_permission_denied('select * from public.notification_events');
  perform pg_temp.expect_permission_denied('insert into public.activity_bookings default values');
  perform pg_temp.expect_permission_denied('insert into public.accommodation_bookings default values');
  perform pg_temp.expect_permission_denied(format(
    'insert into storage.objects (bucket_id, name) values (%L, %L)',
    'activity-images', f.vendor::text || '/regular-user-upload.jpg'));
end $$;

reset role;
set local role anon;
do $$
declare f record;
begin
  select * into f from permission_fixture;
  perform set_config('request.jwt.claim.sub', '', true);
  assert not public.is_site_admin(), 'Guest admin checks terminate';
  assert exists (
    select 1 from public.activities a join public.vendors v on v.id = a.vendor_id
    where a.id = f.activity and v.name = 'Public test host'
  ), 'Guests can load listings joined to public vendor names';
  assert exists (select 1 from public.accommodations where id = f.accommodation), 'Guests see published stays';
  assert not exists (select 1 from public.activities where id = f.draft_activity), 'Guest activity reads exclude drafts';
  assert not exists (select 1 from public.accommodations where id = f.draft_accommodation), 'Guest stay reads exclude drafts';
  assert exists (select 1 from public.activity_images where activity_id = f.activity), 'Guests see published images';
  assert not exists (select 1 from public.activity_images where activity_id = f.draft_activity), 'Draft images stay private';
  assert exists (select 1 from public.accommodation_images where accommodation_id = f.accommodation), 'Guests see stay images';
  assert exists (select 1 from public.availability_slots where id = f.slot), 'Guests see public availability';
  perform pg_temp.expect_permission_denied('select personal_phone from public.vendors');
  perform pg_temp.expect_permission_denied('select owner_user_id from public.vendors');
  perform pg_temp.expect_permission_denied('select * from public.profiles');
  perform pg_temp.expect_permission_denied('select * from public.orders');
  perform pg_temp.expect_permission_denied('select * from public.site_admins');
end $$;

reset role;
set local role authenticated;
do $$
declare f record; changed integer;
begin
  select * into f from permission_fixture;
  perform set_config('request.jwt.claim.sub', f.owner::text, true);
  assert not public.is_site_admin(), 'A vendor does not become an admin';
  assert exists (select 1 from public.activities where id = f.draft_activity), 'Owners see their drafts';
  assert not exists (select 1 from public.activities where id = f.other_activity), 'Other vendors drafts stay private';
  assert exists (select 1 from public.activity_bookings where vendor_id = f.vendor), 'Vendors see their bookings';
  assert not exists (select 1 from public.vendors where id = f.other_vendor), 'Vendor private records stay isolated';
  update public.activities set title = 'Updated draft' where id = f.draft_activity;
  get diagnostics changed = row_count;
  assert changed = 1, 'Vendors can edit their own listings';
  update public.activities set title = 'Not allowed' where id = f.other_activity;
  get diagnostics changed = row_count;
  assert changed = 0, 'Vendors cannot edit another vendor listing';
  perform pg_temp.expect_permission_denied(format('update public.activities set rating = 5 where id = %L', f.activity));
  perform pg_temp.expect_permission_denied(format('update public.accommodations set price_min_usd = 1 where id = %L', f.accommodation));
  perform pg_temp.expect_permission_denied(format('insert into public.site_admins (user_id) values (%L)', f.owner));
  insert into storage.objects (bucket_id, name)
    values ('activity-images', f.vendor::text || '/vendor-upload.jpg');
  perform pg_temp.expect_permission_denied(format(
    'insert into storage.objects (bucket_id, name) values (%L, %L)',
    'activity-images', f.other_vendor::text || '/cross-vendor-upload.jpg'));
end $$;

do $$
declare f record; changed integer;
begin
  select * into f from permission_fixture;
  perform set_config('request.jwt.claim.sub', f.admin::text, true);
  assert public.is_site_admin(), 'Admin checks terminate and recognize membership';
  perform pg_temp.expect_permission_denied(format(
    'update public.activity_bookings set status = %L where order_id = %L', 'completed', f.customer_order));
  assert exists (select 1 from public.profiles where id = f.buyer), 'Admins can manage the user directory';
  assert exists (select 1 from public.activities where id = f.other_activity), 'Admins see all listing drafts';
  insert into public.site_admins (user_id) values (f.other_buyer);
  delete from public.site_admins where user_id = f.other_buyer;
  get diagnostics changed = row_count;
  assert changed = 1, 'Admins can assign and remove admin membership';
  insert into public.vendors (owner_user_id, name) values (f.other_buyer, 'Admin assigned vendor');
  delete from public.vendors where owner_user_id = f.other_buyer;
  get diagnostics changed = row_count;
  assert changed = 1, 'Admins can assign and remove vendor membership';
  insert into storage.objects (bucket_id, name)
    values ('activity-images', f.other_vendor::text || '/admin-upload.jpg');
end $$;

reset role;
set local role service_role;
do $$
declare f record; changed integer;
begin
  select * into f from permission_fixture;
  perform set_config('request.jwt.claim.sub', '', true);
  assert exists (select 1 from public.orders where id = f.other_order), 'Server can access orders across users';
  assert exists (select 1 from public.activities where id = f.other_activity), 'Server can access unpublished listings';
  update public.activity_bookings set status = 'completed' where order_id = f.customer_order;
  get diagnostics changed = row_count;
  assert changed = 1, 'Authorized server paths can mark activity bookings completed';
  insert into public.stripe_webhook_events (stripe_event_id) values ('permissions-test-' || f.customer_order);
  insert into public.notification_events (user_id, event_type, dedupe_key)
    values (f.buyer, 'order_receipt', 'permissions-test-' || f.customer_order);
end $$;

reset role;
do $$
declare v_table text; v_role text;
begin
  assert exists (select 1 from storage.buckets where id = 'activity-images' and public),
    'The activity image bucket is restored';
  assert exists (select 1 from storage.buckets where id = 'accommodation-images' and public),
    'The accommodation image bucket stays available';
  foreach v_table in array array[
    'profiles', 'vendors', 'site_admins', 'activities', 'accommodations',
    'activity_images', 'accommodation_images', 'availability_slots',
    'activity_bookings', 'accommodation_bookings', 'orders', 'cart_lines',
    'stripe_webhook_events', 'order_settlement_mismatches', 'notification_preferences',
    'notification_events', 'notification_deliveries', 'email_delivery_events',
    'accommodation_nights', 'itinerary_generations'
  ] loop
    assert has_table_privilege('service_role', 'public.' || v_table, 'SELECT')
      and has_table_privilege('service_role', 'public.' || v_table, 'INSERT')
      and has_table_privilege('service_role', 'public.' || v_table, 'UPDATE')
      and has_table_privilege('service_role', 'public.' || v_table, 'DELETE'),
      'Server CRUD permissions must be explicit for ' || v_table;
    assert (select relrowsecurity from pg_class where oid = ('public.' || v_table)::regclass),
      'RLS stays enabled for ' || v_table;
    foreach v_role in array array['anon', 'authenticated'] loop
      assert not has_table_privilege(v_role, 'public.' || v_table, 'TRUNCATE'),
        'Client roles cannot bypass RLS with TRUNCATE on ' || v_table;
    end loop;
  end loop;
  assert not has_column_privilege('authenticated', 'public.notification_preferences', 'email_suppressed_at', 'UPDATE'),
    'Provider email suppression stays server-managed';
  assert not has_function_privilege('authenticated', 'public.cancel_accommodation_booking(uuid)', 'EXECUTE'),
    'The disabled direct stay-cancellation bypass stays disabled';
  assert not has_function_privilege('authenticated',
    'public.create_activity_booking_after_payment(uuid,uuid,uuid,uuid,uuid,integer,integer,integer,integer,integer,text,timestamptz)', 'EXECUTE'),
    'Clients cannot invoke payment fulfillment';
end $$;

rollback;
