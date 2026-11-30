-- Recreated databases may retain schema/history without Supabase's old API grants.
-- Enumerate application tables so extension tables and future tables stay untouched.
grant usage on schema public to anon, authenticated, service_role;

revoke all on table
  public.profiles, public.vendors, public.site_admins,
  public.activities, public.accommodations,
  public.activity_images, public.accommodation_images, public.availability_slots,
  public.activity_bookings, public.accommodation_bookings,
  public.orders, public.cart_lines, public.stripe_webhook_events,
  public.order_settlement_mismatches, public.notification_preferences,
  public.notification_events, public.notification_deliveries,
  public.email_delivery_events, public.accommodation_nights,
  public.itinerary_generations
from public, anon, authenticated;

-- Restore column allowlists too: table-level REVOKE also removes column grants.
-- System-managed listing and email-suppression columns are intentionally excluded.
grant insert (
  vendor_id, title, description, location, category, duration_hours,
  price_per_person, max_capacity, image_url, status
) on public.activities to authenticated;
grant update (
  title, description, location, category, duration_hours,
  price_per_person, max_capacity, image_url, status
) on public.activities to authenticated;

grant insert (
  name, owner_user_id, owner_full_name, business_phone, personal_phone,
  contact_email, is_incorporated, country_of_incorporation, business_registration_number
) on public.vendors to authenticated;
grant update (
  name, owner_full_name, business_phone, personal_phone, contact_email,
  is_incorporated, country_of_incorporation, business_registration_number
) on public.vendors to authenticated;

grant insert (
  vendor_id, name, accommodation_type, bedroom_count, bed_count, bathroom_count,
  max_guest_capacity, check_in_time, check_out_time, suitable_for_children,
  wheelchair_accessible, smoking_allowed, pets_allowed, beach_access_or_view,
  transportation_provided, amenities_complete, amenities, address, parish,
  transportation_notes, pickup_notes, image_url, status
) on public.accommodations to authenticated;
grant update (
  name, accommodation_type, bedroom_count, bed_count, bathroom_count,
  max_guest_capacity, check_in_time, check_out_time, suitable_for_children,
  wheelchair_accessible, smoking_allowed, pets_allowed, beach_access_or_view,
  transportation_provided, amenities_complete, amenities, address, parish,
  transportation_notes, pickup_notes, image_url, status
) on public.accommodations to authenticated;

grant insert (
  user_id, email_enabled, disabled_reason, daily_digest_enabled,
  booking_updates_enabled, provider_updates_enabled
) on public.notification_preferences to authenticated;
grant update (
  user_id, email_enabled, disabled_reason, daily_digest_enabled,
  booking_updates_enabled, provider_updates_enabled
) on public.notification_preferences to authenticated;

grant select on table
  public.activities, public.accommodations,
  public.activity_images, public.accommodation_images, public.availability_slots
to anon, authenticated;

grant select (id, name) on table public.vendors to anon;

grant select on table
  public.profiles, public.vendors, public.site_admins,
  public.activity_bookings, public.accommodation_bookings,
  public.orders, public.cart_lines, public.notification_preferences,
  public.accommodation_nights, public.itinerary_generations
to authenticated;

grant insert (id, display_name, avatar_url, bio) on table public.profiles to authenticated;
grant update (display_name, avatar_url, bio) on table public.profiles to authenticated;

grant insert, delete on table public.site_admins to authenticated;
grant delete on table public.vendors, public.activities, public.accommodations to authenticated;
grant insert, update, delete on table
  public.activity_images, public.accommodation_images,
  public.availability_slots, public.cart_lines
to authenticated;
grant insert, update on table public.orders to authenticated;

-- Server access must not depend on default grants either; RLS alone is not a grant.
grant select, insert, update, delete on table
  public.profiles, public.vendors, public.site_admins,
  public.activities, public.accommodations,
  public.activity_images, public.accommodation_images, public.availability_slots,
  public.activity_bookings, public.accommodation_bookings,
  public.orders, public.cart_lines, public.stripe_webhook_events,
  public.order_settlement_mismatches, public.notification_preferences,
  public.notification_events, public.notification_deliveries,
  public.email_delivery_events, public.accommodation_nights,
  public.itinerary_generations
to service_role;

-- The membership table's policy calls this helper. Invoker mode re-enters itself.
create or replace function public.is_site_admin()
returns boolean
language sql stable
security definer
set search_path = pg_catalog, public
as $$
  select exists (
    select 1 from public.site_admins where user_id = (select auth.uid())
  );
$$;
alter function public.is_site_admin() owner to postgres;
revoke all on function public.is_site_admin() from public;
grant execute on function public.is_site_admin() to anon, authenticated, service_role;

-- Restore the helper present in the original schema if a copy omitted it.
create or replace function public.is_vendor_user()
returns boolean
language sql stable
security definer
set search_path = pg_catalog, public
as $$
  select exists (
    select 1 from public.vendors where owner_user_id = (select auth.uid())
  );
$$;
alter function public.is_vendor_user() owner to postgres;
revoke all on function public.is_vendor_user() from public;
grant execute on function public.is_vendor_user() to anon, authenticated, service_role;

drop policy if exists "Site admins can read self" on public.site_admins;
create policy "Site admins can read self" on public.site_admins
for select to authenticated using (user_id = (select auth.uid()));

drop policy if exists "Site admins can view all profiles" on public.profiles;
create policy "Site admins can view all profiles" on public.profiles
for select to authenticated using (public.is_site_admin());

-- Vendor assignment is admin-only, including direct requests to the Data API.
drop policy if exists "Vendors insert (admins only)" on public.vendors;
create policy "Vendors insert (admins only)" on public.vendors
for insert to authenticated with check (public.is_site_admin());

-- Anonymous listing joins expose business names, never private intake fields.
drop policy if exists "Public vendor names" on public.vendors;
create policy "Public vendor names" on public.vendors
for select to anon using (true);

-- Guest image reads must not evaluate management policies that need private fields.
alter policy "Vendors can manage own activity images" on public.activity_images to authenticated;
alter policy "Admins can manage all activity images" on public.activity_images to authenticated;
alter policy "Vendors can manage own accommodation images" on public.accommodation_images to authenticated;
alter policy "Admins can manage all accommodation images" on public.accommodation_images to authenticated;

-- Restore bucket configuration and activity-upload policies omitted by the copy.
insert into storage.buckets (id, name, public) values
  ('activity-images', 'activity-images', true),
  ('accommodation-images', 'accommodation-images', true)
on conflict (id) do update set public = true;

drop policy if exists "Activity images public read" on storage.objects;
drop policy if exists "Activity images upload" on storage.objects;
drop policy if exists "Activity images update" on storage.objects;
drop policy if exists "Activity images delete" on storage.objects;
drop policy if exists "Activity images vendor management" on storage.objects;
create policy "Activity images public read" on storage.objects
for select to anon, authenticated using (bucket_id = 'activity-images');
create policy "Activity images vendor management" on storage.objects
for all to authenticated
using (
  bucket_id = 'activity-images' and (
    public.is_site_admin() or (
      public.vendor_id_for_user() is not null
      and name like (public.vendor_id_for_user()::text || '/%')
    )
  )
)
with check (
  bucket_id = 'activity-images' and (
    public.is_site_admin() or (
      public.vendor_id_for_user() is not null
      and name like (public.vendor_id_for_user()::text || '/%')
    )
  )
);

-- Do not grant client writes on bookings, inventory, outbox, or webhook tables.
-- Normalize RPC grants too: older projects can have direct default EXECUTE grants
-- that survive a REVOKE from PUBLIC alone. These lists exclude trigger functions.
do $$
declare v_rpc regprocedure;
begin
  foreach v_rpc in array array[
    'public.create_activity_booking_after_payment(uuid,uuid,uuid,uuid,uuid,integer,integer,integer,integer,integer,text,timestamptz)',
    'public.create_accommodation_booking_after_setup(uuid,uuid,uuid,uuid,date,date,integer,integer,integer,integer,integer,text,timestamptz)',
    'public.cancel_activity_bookings_for_order(uuid)',
    'public.cancel_accommodation_booking(uuid)',
    'public.cancel_accommodation_bookings_for_order(uuid)',
    'public.confirm_pending_activity_booking_for_vendor(uuid,uuid)',
    'public.confirm_pending_activity_booking_as_admin(uuid)',
    'public.confirm_all_pending_activity_bookings_for_order(uuid)',
    'public.confirm_pending_accommodation_booking_for_vendor(uuid,uuid)',
    'public.confirm_pending_accommodation_booking_as_admin(uuid)',
    'public.decline_activity_bookings_for_order(uuid)',
    'public.decline_accommodation_bookings_for_order(uuid)',
    'public.decline_pending_activity_bookings_for_vendor_on_order(uuid,uuid)',
    'public.decline_pending_accommodation_bookings_for_vendor_on_order(uuid,uuid)',
    'public.decline_pending_activity_booking_for_vendor(uuid,uuid)',
    'public.decline_pending_activity_booking_as_admin(uuid)',
    'public.decline_pending_accommodation_booking_for_vendor(uuid,uuid)',
    'public.decline_pending_accommodation_booking_as_admin(uuid)',
    'public.expire_pending_activity_bookings()',
    'public.expire_pending_accommodation_bookings()',
    'public.reopen_confirmed_accommodation_bookings_for_order(uuid,timestamptz)',
    'public.claim_notification_events(integer,uuid,uuid,integer)'
  ]::regprocedure[] loop
    execute format('revoke all on function %s from public, anon, authenticated', v_rpc);
    execute format('grant execute on function %s to service_role', v_rpc);
  end loop;

  foreach v_rpc in array array[
    'public.record_itinerary_generation()',
    'public.set_activity_location_point(uuid,double precision,double precision)',
    'public.set_accommodation_location_point(uuid,double precision,double precision)',
    'public.set_accommodation_nights(uuid,date,date,boolean,integer)',
    'public.get_accommodation_calendar(uuid,date,date)'
  ]::regprocedure[] loop
    execute format('revoke all on function %s from public, anon, authenticated, service_role', v_rpc);
    execute format('grant execute on function %s to authenticated', v_rpc);
  end loop;

  foreach v_rpc in array array[
    'public.is_site_admin()', 'public.is_vendor_owner(uuid)',
    'public.is_vendor_user()', 'public.vendor_id_for_user()',
    'public.accommodation_bookable_price_ranges(uuid[])',
    'public.accommodation_booking_calendar(uuid,date,date)',
    'public.accommodation_stay_is_held(uuid,date,date)',
    'public.accommodation_stay_quote(uuid,date,date)',
    'public.slot_platform_participants_booked(uuid[])'
  ]::regprocedure[] loop
    execute format('revoke all on function %s from public', v_rpc);
    execute format('grant execute on function %s to anon, authenticated, service_role', v_rpc);
  end loop;
end $$;

revoke all on function public.confirm_pending_accommodation_booking_locked(uuid, uuid)
from public, anon, authenticated, service_role;
revoke all on function public.cancel_activity_booking(uuid) from public, anon;
grant execute on function public.cancel_activity_booking(uuid) to authenticated, service_role;
