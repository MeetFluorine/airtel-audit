-- =====================================================================
-- 47_ranking_fe_oneshot.sql | 'Issued to FE' shortage counts as
-- One-Shot (+10), not Clean Sweep (+5).
--
--   Problem: material issued to the FE sometimes does not reflect in
--   the report (stock glitch after issuance), so the store shows
--   shortage for stock it actually issued. The store explains it with
--   'Issued to FE' remarks; when management accepts all of them the
--   store only got Clean Sweep +5, even though the shortage was never
--   the store's fault.
--
--   New rule:
--   * Shortage explained ONLY by 'Issued to FE' remarks, fully
--     accepted by Admin / Circle Head / AM, never reopened
--     -> One-Shot +10, same as a direct zero-shortage submission.
--   * If the store also has ANY other remark category on the
--     shortage (S2W Cancelled, S2S, Virtual Inward, Dummy SN,
--     IT Error, or a free-text remark with no category), the old
--     rule stays: fully accepted -> Clean Sweep +5, otherwise no
--     bonus.
--   * The category is matched by name ('Issued to FE'); renaming
--     that category in admin settings would break this rule.
--   * A cycle earned this way counts in the One-Shot season count
--     and in the Hat-Trick run, exactly like a zero-shortage cycle.
--
--   Only _store_rank() and rank_my_store() change, on top of
--   migration 44's versions. rank_staff() reads _store_rank(), so it
--   picks the new points up automatically.
--   ORDERING: run after 44 (and after 40/41 if those are still
--   pending — this file includes their hattrick / pre-approved logic
--   via 44). If 36, 40, 41 or 44 is ever re-run after this file,
--   re-run this file again, otherwise the FE One-Shot rule is lost.
--   RETROACTIVE: points are recalculated live from the audit and
--   remark data on every ranking call — nothing is stored. So the
--   moment this file runs, every past cycle of the season whose
--   shortage was only 'Issued to FE' remarks and fully accepted
--   immediately moves from Clean Sweep +5 to One-Shot +10. No
--   backfill or re-acceptance is needed.
-- Run once in the Supabase SQL Editor (safe to re-run).
-- =====================================================================

create or replace function public._store_rank(p_from timestamptz, p_to timestamptz) returns table(
  store_id uuid, code text, name text, circle_id uuid, circle text, cycles_held int, cycles_done int,
  expected numeric, matched numeric, short numeric, short_transit numeric, short_other numeric, short_explained numeric, counted_short_pct numeric, points numeric,
  match_rate numeric, late_count int, level text,
  pan_rank int, pan_total int, circle_rank int, circle_total int, oneshot int, cleansweep int, hattrick int, preapproved numeric, pre_cycles int)
language sql stable security definer set search_path = '' as $$
  with cyc as (
    select s.id as sid, c.id as cid, c.created_at as c_created, ls.id is not null as done, ls.expected_units as ex, ls.matched_units as ma, ls.short_units as sh, coalesce(tr.q, 0) as trs,
           coalesce(rv.q, 0) as acc, coalesce(rv.other_rem, false) as other_rem,
           (ls.id is not null and (c.deadline_at is null or ls.submitted_at is null or ls.submitted_at <= c.deadline_at)) as ontime,
           exists(select 1 from public.audit_sessions rx where rx.audit_cycle_id = c.id and rx.store_id = s.id and rx.reopened_at is not null) as reop
      from public.stores s
     cross join public.audit_cycles c
      left join lateral (select x.* from public.audit_sessions x where x.audit_cycle_id = c.id and x.store_id = s.id and x.status = 'LOCKED'
                          order by x.version desc limit 1) ls on true
      left join lateral (select sum(r.short_qty) as q from public.reconciliation_results r
                          where r.session_id = ls.id and r.result = 'SHORT' and r.inventory_status ilike '%transit%') tr on ls.id is not null
      left join lateral (select coalesce(sum(least(rr.accepted_qty, r.short_qty)) filter (where rr.status = 'REVIEWED' and coalesce(rr.accepted_qty, 0) > 0), 0) as q,
                                bool_or(coalesce(cat.name, '') not ilike 'Issued to FE') as other_rem
                           from public.reconciliation_results r
                           join public.result_remarks rr on rr.store_id = s.id and rr.audit_cycle_id = c.id
                             and rr.item_code = r.item_code and rr.inventory_status = coalesce(r.inventory_status, '')
                             and rr.item_quality = coalesce(r.item_quality, '') and rr.item_sno = coalesce(r.item_sno, '')
                           left join public.remark_categories cat on cat.id = rr.category_id
                          where r.session_id = ls.id and r.result = 'SHORT'
                            and not (coalesce(r.inventory_status, '') ilike '%transit%')) rv on ls.id is not null
     where s.active and coalesce(s.store_type, 'Dedicated') = 'Dedicated' and c.status <> 'DRAFT'
       and c.created_at >= coalesce(p_from, '-infinity'::timestamptz) and c.created_at < coalesce(p_to, 'infinity'::timestamptz)
       and (ls.id is not null or (c.status <> 'ACTIVE' and c.created_at >= s.created_at))
  ), cycb as (   -- the cycle's bonus award: 10 = One-Shot, 5 = Clean Sweep, 0 = neither.
    -- Migration 47: shortage explained ONLY by 'Issued to FE' remarks and fully
    -- accepted counts as One-Shot (+10), same as zero shortage — the stock was
    -- issued but did not reflect in the report, so it is not the store's fault.
    -- Any other remark category on the shortage keeps the Clean Sweep rule (+5).
    select *, case when not done or reop then 0
                   when coalesce(sh, 0) - trs <= 0 then 10
                   when acc >= coalesce(sh, 0) - trs and not other_rem then 10
                   when acc >= coalesce(sh, 0) - trs then 5
                   else 0 end as bon
      from cyc
  ), cycp as (   -- per-cycle points earned (20 + match rate + bonus) for completed cycles
    select *, case when done then public._rank_points(ex - trs, ma + acc) + bon else 0 end as pts
      from cycb
  ), topcyc as (   -- each cycle's topper points: the most any store earned in that cycle
    select cid, max(pts) as top_pts from cycp where done group by cid
  ), missed as (   -- cycles this store MISSED: closed before the store was created.
    -- An ACTIVE cycle is never missed (the store may still complete it).
    -- A cycle nobody completed grants 0, so the new store never outranks the topper.
    select s.id as sid, count(*)::int as pre_n, coalesce(sum(t.top_pts), 0) as pre_pts
      from public.stores s
      join public.audit_cycles c
        on c.status <> 'DRAFT' and c.status <> 'ACTIVE'
       and c.created_at >= coalesce(p_from, '-infinity'::timestamptz)
       and c.created_at < coalesce(p_to, 'infinity'::timestamptz)
       and c.created_at < s.created_at
      left join topcyc t on t.cid = c.id
     where s.active and coalesce(s.store_type, 'Dedicated') = 'Dedicated'
     group by s.id
  ), runs as (   -- longest run of CONSECUTIVE One-Shot cycles (bon = 10), by cycle creation order
    select sid, count(*) as len
      from (select sid, bon,
                   row_number() over (partition by sid order by c_created)
                     - row_number() over (partition by sid, (bon = 10) order by c_created) as grp
              from cycb) g
     where bon = 10
     group by sid, grp
  ), ht as (
    select sid, max(len)::int as maxrun from runs group by sid
  ), snap as (   -- the store's latest completed cycle in the window: the season's shortage position
    select distinct on (sid) sid, ex as s_ex, ma as s_ma, sh as s_sh, trs as s_trs, acc as s_acc
      from cycb where done order by sid, c_created desc
  ), agg as (
    select sid, count(*) as held, count(*) filter (where done) as done_n,
           coalesce(sum(ex) filter (where done), 0) as ex, coalesce(sum(ma) filter (where done), 0) as ma,
           coalesce(sum(sh) filter (where done), 0) as sh, coalesce(sum(trs) filter (where done), 0) as trs,
           coalesce(sum(acc) filter (where done), 0) as acc,
           count(*) filter (where done and not ontime) as late_n,
           coalesce(sum(public._rank_points(ex - trs, ma + acc) + bon) filter (where done), 0) as pts,
           count(*) filter (where done and bon = 10) as os_n,
           count(*) filter (where done and bon = 5) as cs_n
      from cycb group by sid
  ), base as (
    select s.id, s.code, s.name, c.id as circle_id, c.code as circle, coalesce(a.held, 0) as held, coalesce(a.done_n, 0) as done_n,
           coalesce(sn.s_ex, 0) as ex, coalesce(a.ma, 0) as ma, coalesce(sn.s_sh, 0) as sh, coalesce(sn.s_trs, 0) as trs, coalesce(sn.s_acc, 0) as acc,
           greatest(coalesce(sn.s_sh, 0) - coalesce(sn.s_trs, 0) - coalesce(sn.s_acc, 0), 0) as oth,
           case when coalesce(sn.s_ex, 0) > 0 then round(100 * greatest(coalesce(sn.s_sh, 0) - coalesce(sn.s_trs, 0) - coalesce(sn.s_acc, 0), 0) / sn.s_ex, 4) end as cpct,
           coalesce(a.pts, 0) as pts,
           coalesce(a.late_n, 0) as late_n,
           coalesce(a.os_n, 0) as os_n, coalesce(a.cs_n, 0) as cs_n,
           case when coalesce(a.cs_n, 0) = 0 and coalesce(ht.maxrun, 0) >= 3 then 10 else 0 end as htb,
           coalesce(m.pre_pts, 0) as pre_pts, coalesce(m.pre_n, 0) as pre_n,
           case when coalesce(sn.s_ex, 0) - coalesce(sn.s_trs, 0) > 0 then round(100 * (coalesce(sn.s_ma, 0) + sn.s_acc) / (sn.s_ex - sn.s_trs), 4) end as mrate
      from public.stores s join public.circles c on c.id = s.circle_id
      left join agg a on a.sid = s.id left join snap sn on sn.sid = s.id left join ht on ht.sid = s.id left join missed m on m.sid = s.id
     where s.active and coalesce(s.store_type, 'Dedicated') = 'Dedicated'
  )
  select id, code, name, circle_id, circle, held::int, done_n::int, ex, ma, sh, trs, oth, acc, cpct, pts + htb + pre_pts, mrate, late_n::int,
         public._store_level(done_n::int, held::int, mrate, cpct, late_n::int),
         (dense_rank() over (order by pts + htb + pre_pts desc, cpct asc nulls last))::int, (count(*) over ())::int,
         (dense_rank() over (partition by circle_id order by pts + htb + pre_pts desc, cpct asc nulls last))::int, (count(*) over (partition by circle_id))::int,
         os_n::int, cs_n::int, htb::int, pre_pts, pre_n::int
    from base
$$;

create or replace function public.rank_my_store(p_from timestamptz, p_to timestamptz) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_store uuid := public.my_store_id(); r record;
begin
  if public.app_role() is distinct from 'STORE_USER' or v_store is null then
    raise exception 'You do not have permission to perform this action.' using errcode = '42501'; end if;
  select * into r from public._store_rank(p_from, p_to) where store_id = v_store;
  if not found then return jsonb_build_object('ranked', false, 'store_type', (select store_type from public.stores where id = v_store)); end if;
  return jsonb_build_object('ranked', true, 'store', r.code, 'circle', r.circle, 'points', r.points, 'cycles_done', r.cycles_done, 'cycles_held', r.cycles_held,
    'short', r.short, 'short_transit', r.short_transit, 'short_other', r.short_other, 'short_explained', r.short_explained,
    'short_other_reported', r.short_other + r.short_explained, 'counted_short_pct', r.counted_short_pct,
    'match_rate', r.match_rate, 'level', r.level, 'late_count', r.late_count, 'oneshot', r.oneshot, 'cleansweep', r.cleansweep, 'hattrick', r.hattrick, 'preapproved', r.preapproved, 'pre_cycles', r.pre_cycles,
    'level_points', (select coalesce(jsonb_object_agg(t.level, t.mp), '{}'::jsonb)
                       from (select level, min(points) as mp from public._store_rank(p_from, p_to) where cycles_done > 0 group by level) t),
    'pan_rank', r.pan_rank, 'pan_total', r.pan_total, 'circle_rank', r.circle_rank, 'circle_total', r.circle_total,
    'cycles', (select coalesce(jsonb_agg(jsonb_build_object('name', c.name, 'status', c.status, 'done', ls.id is not null,
          'short', ls.short_units, 'short_transit', coalesce(tr.q, 0), 'short_other', (ls.short_units - coalesce(tr.q, 0)) - coalesce(rv.q, 0),
          'short_other_reported', ls.short_units - coalesce(tr.q, 0), 'explained', coalesce(rv.q, 0),
          'match_rate', case when ls.id is not null and coalesce(ls.expected_units - coalesce(tr.q, 0), 0) > 0 then round(100 * (ls.matched_units + coalesce(rv.q, 0)) / (ls.expected_units - coalesce(tr.q, 0)), 2) end,
          'points', case when ls.id is not null then public._rank_points(ls.expected_units - coalesce(tr.q, 0), ls.matched_units + coalesce(rv.q, 0)) + bx.bon else 0 end,
          'bonus', case when ls.id is not null then bx.bon else 0 end) order by c.created_at desc), '[]'::jsonb)
        from public.audit_cycles c
        left join lateral (select x.* from public.audit_sessions x where x.audit_cycle_id = c.id and x.store_id = v_store and x.status = 'LOCKED' order by x.version desc limit 1) ls on true
        left join lateral (select sum(r2.short_qty) as q from public.reconciliation_results r2 where r2.session_id = ls.id and r2.result = 'SHORT' and r2.inventory_status ilike '%transit%') tr on ls.id is not null
        left join lateral (select coalesce(sum(least(rr.accepted_qty, r2.short_qty)) filter (where rr.status = 'REVIEWED' and coalesce(rr.accepted_qty, 0) > 0), 0) as q,
                                  bool_or(coalesce(cat.name, '') not ilike 'Issued to FE') as other_rem
                             from public.reconciliation_results r2
                             join public.result_remarks rr on rr.store_id = v_store and rr.audit_cycle_id = c.id
                               and rr.item_code = r2.item_code and rr.inventory_status = coalesce(r2.inventory_status, '')
                               and rr.item_quality = coalesce(r2.item_quality, '') and rr.item_sno = coalesce(r2.item_sno, '')
                             left join public.remark_categories cat on cat.id = rr.category_id
                            where r2.session_id = ls.id and r2.result = 'SHORT'
                              and not (coalesce(r2.inventory_status, '') ilike '%transit%')) rv on ls.id is not null
        left join lateral (select case when exists(select 1 from public.audit_sessions rx where rx.audit_cycle_id = c.id and rx.store_id = v_store and rx.reopened_at is not null) then 0
                                       when (coalesce(ls.short_units, 0) - coalesce(tr.q, 0)) <= 0 then 10
                                       when coalesce(rv.q, 0) >= (coalesce(ls.short_units, 0) - coalesce(tr.q, 0)) and not coalesce(rv.other_rem, false) then 10
                                       when coalesce(rv.q, 0) >= (coalesce(ls.short_units, 0) - coalesce(tr.q, 0)) then 5
                                       else 0 end as bon) bx on ls.id is not null
       where c.status <> 'DRAFT'
         and c.created_at >= coalesce(p_from, '-infinity'::timestamptz) and c.created_at < coalesce(p_to, 'infinity'::timestamptz)
         and (ls.id is not null or (c.status <> 'ACTIVE' and c.created_at >= (select created_at from public.stores where id = v_store)))));
end $$;

revoke execute on function public._store_rank(timestamptz, timestamptz) from public, anon, authenticated;
revoke execute on function public.rank_my_store(timestamptz, timestamptz) from public, anon;
grant execute on function public.rank_my_store(timestamptz, timestamptz) to authenticated;
