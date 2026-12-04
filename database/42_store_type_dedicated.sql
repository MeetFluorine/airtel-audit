-- =====================================================================
-- 42_store_type_dedicated.sql | Store type: "Exclusive" is renamed to
-- "Dedicated". A store is never "exclusive" — it is either Dedicated
-- (its own store) or Shared / co-located (shared with another store).
--
--   * Existing rows: store_type 'Exclusive' -> 'Dedicated'.
--   * Check constraint: ('Dedicated','Shared') instead of
--     ('Exclusive','Shared'). NULL stays allowed (unset type).
-- Run once in the Supabase SQL Editor (safe to re-run).
-- ORDER MATTERS: the old constraint only allows ('Exclusive','Shared'),
-- so the Exclusive -> Dedicated update would be REJECTED while it is still
-- in place. Drop it first, then convert, then add the new constraint.
-- =====================================================================

alter table public.stores drop constraint if exists stores_store_type_check;

update public.stores set store_type = 'Dedicated' where store_type = 'Exclusive';

alter table public.stores add constraint stores_store_type_check
  check (store_type is null or store_type in ('Dedicated', 'Shared'));
