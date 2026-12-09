-- =====================================================================
-- 44a_am_enum.sql | Add the AM value to the user_role enum.
--
--   Run this file FIRST, on its own, and let it finish. It only adds
--   the 'AM' value — nothing else. PostgreSQL does not let a new enum
--   value be USED in the same transaction that added it, so this step
--   must commit before migration 44 runs (migration 44 compares
--   roles to 'AM' everywhere, which fails with error 55P04 if the
--   value is not committed yet).
--
--   After this finishes, run database/44_am_role_ranking_dedicated.sql.
-- Run once in the Supabase SQL editor (safe to re-run).
-- =====================================================================

alter type public.user_role add value if not exists 'AM';
