-- =====================================================================
-- 41_preapproved_new_stores.sql | Pre-approved points for NEW stores.
--
--   Problem: a store added mid-season starts at 0 points and ranks
--   last, even though it never had the chance to audit the cycles
--   that already closed before it was created. It fights the whole
--   season from behind for cycles it could never have done.
--
--   Fix: for every cycle of the season that CLOSED before the store
--   was created (a "missed" cycle), the store is given the TOPPER's
--   points for that cycle — the most any store earned in it. The
--   points are marked PRE-APPROVED, so the store can compete from the
--   day it joins. Cycles the store completes after joining earn their
--   own points as normal; the pre-approved grant only ever covers
--   cycles that closed before the store existed.
--
--   Why the topper's per-cycle points, not a flat grant: a flat grant
--   of the topper's season total would stack on top of the store's own
--   earned points and break the season maximum (660). Per-cycle grants
--   keep the total inside the season maximum: missed cycles at topper
--   level + completed cycles at earned level can reach, but never
--   exceed, 5 x 130 + 10 = 660.
--
--   Rules:
--   * A cycle counts as missed only when it CLOSED (not DRAFT, not
--     ACTIVE) before the store was created. An ACTIVE cycle is never
--     missed — the store may still complete it.
--   * A missed cycle with no completed store (nobody earned points in
--     it) grants 0 — the new store never outranks the topper.
--   * Levels are NOT changed: level gates use completed cycles, match
--     rate, shortage and on-time submission — all earned, never
--     pre-approved. Only points (and therefore ranks) move.
--   * _store_rank returns the grant (preapproved points, pre_cycles
--     count) and rank_my_store / rank_staff report it, so the app can
--     show the chip next to the points, like One-Shot / Clean Sweep.
--
--   ORDERING: run after 36, 37 AND 40. This file redefines
--   _store_rank() on top of 40's version and rank_staff() on top of
--   40's version — if 36, 37 or 40 is ever re-run after this file,
--   re-run this file again, otherwise the pre-approved grant is lost.
-- Run once in the Supabase SQL Editor (safe to re-run).
-- =====================================================================

drop function if exists public._store_rank(timestamptz, timestamptz);

create or replace function public._store_rank(p_from timestamptz, p_to timestamptz) returns table(
  store_id uuid, code text, name text, circle_id uuid, circle text, cycles_held int, cycles_done int,
  expected numeric, matched numeric, short numeric, short_transit numeric, short_other numeric, short_explained numeric, counted_short_pct numeric, points numeric,
  match_rate numeric, late_count int, level text,
  pan_rank int, pan_total int, circle_rank int, circle_total int, oneshot int, cleansweep int, hattrick int, preapproved numeric, pre_cycles int)
language sql stable security definer set search_path = '' as $$
  with cyc as (
    select s.id as sid, c.id as cid, c.created_at as c_created, ls.id is not null as done, ls.expected_units as ex, ls.matched_units as ma, ls.short_units as sh, coalesce(tr.q, 0) as trs,
           coalesce(rv.q, 0) as acc,
           (ls.id is not null and (c.deadline_at is null or ls.submitted_at is null or ls.submitted_at <= c.deadline_at)) as ontime,
           exists(select 1 from public.audit_sessions rx where rx.audit_cycle_id = c.id and rx.store_id = s.id and rx.reopened_at is not null) as reop
      from public.stores s
     cross join public.audit_cycles c
      left join lateral (select x.* from public.audit_sessions x where x.audit_cycle_id = c.id and x.store_id = s.id and x.status = 'LOCKED'
                          order by x.version desc limit 1) ls on true
      left join lateral (select sum(r.short_qty) as q from public.reconciliation_results r
                          where r.session_id = ls.id and r.result = 'SHORT' and r.inventory_status ilike '%transit%') tr on ls.id is not null
      left join lateral (select coalesce(sum(least(rr.accepted_qty, r.short_qty)), 0) as q
                           from public.reconciliation_results r
                           join public.result_remarks rr on rr.store_id = s.id and rr.audit_cycle_id = c.id
                             and rr.item_code = r.item_code and rr.inventory_status = coalesce(r.inventory_status, '')
                             and rr.item_quality = coalesce(r.item_quality, '') and rr.item_sno = coalesce(r.item_sno, '')
                          where r.session_id = ls.id and r.result = 'SHORT'
                            and not (coalesce(r.inventory_status, '') ilike '%transit%')
                            and rr.status = 'REVIEWED' and coalesce(rr.accepted_qty, 0) > 0) rv on ls.id is not null
     where s.active and c.status <> 'DRAFT'
       and c.created_at >= coalesce(p_from, '-infinity'::timestamptz) and c.created_at < coalesce(p_to, 'infinity'::timestamptz)
       and (ls.id is not null or (c.status <> 'ACTIVE' and c.created_at >= s.created_at))
  ), cycb as (   -- the cycle's bonus award: 10 = One-Shot, 5 = Clean Sweep, 0 = neither
    select *, case when not done or reop then 0
                   when coalesce(sh, 0) - trs <= 0 then 10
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
     where s.active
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
     where s.active
  )
  select id, code, name, circle_id, circle, held::int, done_n::int, ex, ma, sh, trs, oth, acc, cpct, pts + htb + pre_pts, mrate, late_n::int,
         public._store_level(done_n::int, held::int, mrate, cpct, late_n::int),
         (dense_rank() over (order by pts + htb + pre_pts desc, cpct asc nulls last))::int, (count(*) over ())::int,
         (dense_rank() over (partition by circle_id order by pts + htb + pre_pts desc, cpct asc nulls last))::int, (count(*) over (partition by circle_id))::int,
         os_n::int, cs_n::int, htb::int, pre_pts, pre_n::int
    from base
$$;

-- ---------- STORE USER: adds oneshot / cleansweep / hattrick season awards ----------
create or replace function public.rank_my_store(p_from timestamptz, p_to timestamptz) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_store uuid := public.my_store_id(); r record;
begin
  if public.app_role() is distinct from 'STORE_USER' or v_store is null then
    raise exception 'You do not have permission to perform this action.' using errcode = '42501'; end if;
  select * into r from public._store_rank(p_from, p_to) where store_id = v_store;
  if not found then return jsonb_build_object('ranked', false); end if;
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
        left join lateral (select coalesce(sum(least(rr.accepted_qty, r2.short_qty)), 0) as q
                             from public.reconciliation_results r2
                             join public.result_remarks rr on rr.store_id = v_store and rr.audit_cycle_id = c.id
                               and rr.item_code = r2.item_code and rr.inventory_status = coalesce(r2.inventory_status, '')
                               and rr.item_quality = coalesce(r2.item_quality, '') and rr.item_sno = coalesce(r2.item_sno, '')
                            where r2.session_id = ls.id and r2.result = 'SHORT'
                              and not (coalesce(r2.inventory_status, '') ilike '%transit%')
                              and rr.status = 'REVIEWED' and coalesce(rr.accepted_qty, 0) > 0) rv on ls.id is not null
        left join lateral (select case when exists(select 1 from public.audit_sessions rx where rx.audit_cycle_id = c.id and rx.store_id = v_store and rx.reopened_at is not null) then 0
                                       when (coalesce(ls.short_units, 0) - coalesce(tr.q, 0)) <= 0 then 10
                                       when coalesce(rv.q, 0) >= (coalesce(ls.short_units, 0) - coalesce(tr.q, 0)) then 5
                                       else 0 end as bon) bx on ls.id is not null
       where c.status <> 'DRAFT'
         and c.created_at >= coalesce(p_from, '-infinity'::timestamptz) and c.created_at < coalesce(p_to, 'infinity'::timestamptz)
         and (ls.id is not null or (c.status <> 'ACTIVE' and c.created_at >= (select created_at from public.stores where id = v_store)))));
end $$;

-- ---------- ADMIN / CIRCLE HEAD: 37's fast version + hattrick season award per store ----------
create or replace function public.rank_staff(p_from timestamptz, p_to timestamptz) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_role public.user_role := public.app_role();
        v_out jsonb;
begin
  if v_role is null or v_role not in ('ADMIN', 'CIRCLE_HEAD') then
    raise exception 'You do not have permission to perform this action.' using errcode = '42501'; end if;
  with r as materialized (
    select * from public._store_rank(p_from, p_to) where public.can_manage_store(store_id)
  ),
  g as (
    select circle_id, circle, count(*)::int as stores, sum(cycles_done)::int as done_n, sum(cycles_held)::int as held,
           round(avg(points), 4) as avg_pts, sum(short) as sh, sum(short_transit) as trs, sum(short_other) as oth,
           case when sum(expected) > 0 then round(100 * sum(short_other) / sum(expected), 4) end as cpct,
           case when sum(cycles_held) > 0 then round(100.0 * sum(cycles_done) / sum(cycles_held), 1) end as part_pct
      from r group by circle_id, circle
  ),
  cr as (
    select circle_id, circle, stores, done_n, held, avg_pts, sh, trs, oth, cpct, part_pct,
           (dense_rank() over (order by avg_pts desc, cpct asc nulls last))::int as circle_rank, (count(*) over ())::int as circle_total
      from g
  )
  select jsonb_build_object('role', v_role,
    'stores', (select coalesce(jsonb_agg(jsonb_build_object('id', store_id, 'code', code, 'name', name, 'circle', circle, 'points', points, 'cycles_done', cycles_done, 'cycles_held', cycles_held,
                 'short', short, 'short_transit', short_transit, 'short_other', short_other, 'counted_short_pct', counted_short_pct,
                 'match_rate', match_rate, 'level', level, 'late_count', late_count,
                 'oneshot', (to_jsonb(r2) ->> 'oneshot')::int, 'cleansweep', (to_jsonb(r2) ->> 'cleansweep')::int, 'hattrick', (to_jsonb(r2) ->> 'hattrick')::int,
                 'preapproved', (to_jsonb(r2) ->> 'preapproved')::numeric, 'pre_cycles', (to_jsonb(r2) ->> 'pre_cycles')::int,
                 'pan_rank', pan_rank, 'pan_total', pan_total, 'circle_rank', circle_rank, 'circle_total', circle_total) order by pan_rank, code), '[]'::jsonb)
                 from r r2),
    'circles', (select coalesce(jsonb_agg(jsonb_build_object('id', circle_id, 'circle', circle, 'stores', stores, 'cycles_done', done_n, 'cycles_held', held, 'avg_points', avg_pts,
                 'short', sh, 'short_transit', trs, 'short_other', oth, 'counted_short_pct', cpct, 'participation_pct', part_pct,
                 'circle_rank', circle_rank, 'circle_total', circle_total,
                 'top_store', (select t.code from r t where t.circle_id = cr.circle_id and t.points > 0 order by t.circle_rank, t.code limit 1),
                 'top_points', (select t.points from r t where t.circle_id = cr.circle_id and t.points > 0 order by t.circle_rank, t.code limit 1)) order by circle_rank, circle), '[]'::jsonb)
                 from cr
                where v_role = 'ADMIN' or exists (select 1 from public.circle_head_assignments a where a.user_id = auth.uid() and a.circle_id = cr.circle_id)))
    into v_out;
  return v_out;
end $$;

revoke execute on function public._store_rank(timestamptz, timestamptz) from public, anon, authenticated;
revoke execute on function public.rank_my_store(timestamptz, timestamptz), public.rank_staff(timestamptz, timestamptz) from public, anon;
grant execute on function public.rank_my_store(timestamptz, timestamptz), public.rank_staff(timestamptz, timestamptz) to authenticated;
