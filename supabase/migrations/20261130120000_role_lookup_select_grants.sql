-- Role lookups need explicit grants on projects without automatic API table privileges.
-- Existing RLS policies still restrict reads to the owner or a site admin.
grant select on table public.site_admins, public.vendors to authenticated;
