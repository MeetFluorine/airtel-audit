-- =====================================================================
-- 43_public_store_list_type.sql | The signup store list now returns
-- the store's type and circle id as well, so the register page can
-- filter the store picker by store type (Dedicated / Shared) and by
-- circle. The new columns are appended at the end, so existing
-- callers (which read id, code, name, circle_code) are unaffected.
-- Run once in the Supabase SQL Editor (safe to re-run).
-- =====================================================================

create or replace function public.public_store_list()   -- for the signup dropdown (anon, pre-login)
returns table(id uuid, code text, name text, circle_code text, circle_id uuid, store_type text)
language sql stable security definer set search_path = '' as $$
  select s.id, s.code, s.name, c.code, c.id, s.store_type from public.stores s join public.circles c on c.id = s.circle_id
  where s.active order by c.code, s.code
$$;
