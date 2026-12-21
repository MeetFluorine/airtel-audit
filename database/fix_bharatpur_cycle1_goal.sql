-- =====================================================================
-- fix_bharatpur_cycle1_goal.sql | One-time data correction (21 Dec 2026)
--
--   BTE_DS_Bharatpur Cycle 1 (17-Oct) was reopened by mistake
--   ("Exception Revision", 19 Oct 2026). The reopen disqualified the
--   cycle from any bonus even though its 3-unit shortage was fully
--   explained and accepted. This file:
--     1) clears the reopen mark on Bharatpur's sessions in Cycle 1
--     2) puts Cycle 1's shortage remarks in the 'Issued to FE'
--        category, so the cycle counts as One-Shot (goal, +10)
--        under migration 47 instead of Clean Sweep (+5)
--   Cycle 1 UID: febb983d-0b8b-463a-b1b7-0f63d9a479c7
--   Points recalculate live, so the ranking updates on next refresh.
--   Run once in the Supabase SQL Editor. Safe to re-run (no-op after).
-- =====================================================================

-- 1) undo the mistaken reopen for Bharatpur in Cycle 1
update public.audit_sessions a
set reopened_at = null,
    reopen_reason = null
from public.stores s
where s.id = a.store_id
  and s.code = 'BTE_DS_Bharatpur'
  and a.audit_cycle_id = 'febb983d-0b8b-463a-b1b7-0f63d9a479c7'
  and a.reopened_at is not null;

-- 2) mark Cycle 1 shortage remarks as 'Issued to FE'
update public.result_remarks rr
set category_id = (select id from public.remark_categories where name = 'Issued to FE')
from public.stores s
where s.id = rr.store_id
  and s.code = 'BTE_DS_Bharatpur'
  and rr.audit_cycle_id = 'febb983d-0b8b-463a-b1b7-0f63d9a479c7';

-- 3) verify: expect reopened_at = null and category = Issued to FE
select s.code, a.version, a.status, a.reopened_at
from public.audit_sessions a
join public.stores s on s.id = a.store_id
where s.code = 'BTE_DS_Bharatpur'
  and a.audit_cycle_id = 'febb983d-0b8b-463a-b1b7-0f63d9a479c7';

select rr.item_code, rr.remark, rr.status, rr.accepted_qty, cat.name as category
from public.result_remarks rr
join public.stores s on s.id = rr.store_id
left join public.remark_categories cat on cat.id = rr.category_id
where s.code = 'BTE_DS_Bharatpur'
  and rr.audit_cycle_id = 'febb983d-0b8b-463a-b1b7-0f63d9a479c7';
