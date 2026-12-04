-- =====================================================================
-- 42_store_type_dedicated.sql | Store type: "Exclusive" is renamed to
-- "Dedicated". A store is never "exclusive" — it is either Dedicated
-- (its own store) or Shared / co-located (shared with another store).
--
--   * Existing rows: store_type 'Exclusive' -> 'Dedicated'.
--   * Check constraint: ('Dedicated','Shared') instead of
--     ('Exclusive','Shared'). NULL stays allowed (unset type).
-- Run once in the Supabase SQL Editor (safe to re-run).
-- =====================================================================

update public.stores set store_type = 'Dedicated' where store_type = 'Exclusive';

alter table public.stores drop constraint if exists stores_store_type_check;
alter table public.stores add constraint stores_store_type_check
  check (store_type is null or store_type in ('Dedicated', 'Shared'));
