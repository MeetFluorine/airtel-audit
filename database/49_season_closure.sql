-- =====================================================================
-- 49_season_closure.sql | Season closure: freeze final standings,
-- announce the winner, Hall of Fame. Plus the tie-break rule.
--
--   FLOW (owner decision, 21 Dec 2026): a season is a calendar
--   quarter (9 weekly cycles). The last cycle of the season is
--   created in the season's last days (Q4 2026: created 25 Dec,
--   audit Fri-Mon first half). After that cycle's deadline there is a
--   3-day window to get every shortage remark updated and accepted.
--   Then the admin presses "Close Season" on the Ranking page:
--     * close_season() snapshots the final standings of every ranked
--       store into season_standings and records the closure in
--       season_closures. The snapshot is FROZEN - remarks accepted
--       later, reopened audits or rule changes never change a closed
--       season's winner.
--     * The Ranking page then shows the champion banner + Top 3
--       podium from the snapshot, and the season joins the Hall of
--       Fame permanently.
--     * The next season needs no action: cycles created from
--       1 Jan belong to Q1 2027 automatically and everyone starts at
--       zero. Cycle naming just continues (Cycle 10, 11, ...).
--
--   TIE-BREAK (new in this file, applies live immediately): equal
--   points -> more One-Shot goals (🎯) ranks higher -> then more
--   Clean Sweeps (🧹) -> then lower genuine shortage % (the old
--   rule). Applies to both India rank and circle rank.
--
--   Only the rank ORDER BY changes in _store_rank() (on top of
--   migration 48's version); points/bonus logic is untouched.
--   ORDERING: run after 48. If 36, 40, 41, 44, 47 or 48 is ever
--   re-run after this file, re-run 47, then 48, then this file.
-- Run once in the Supabase SQL Editor (safe to re-run; re-running
-- never touches already-closed seasons).
-- =====================================================================

-- ---------- 1) tie-break ordering in _store_rank ----------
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
  ), ht as (   -- migration 48: +10 for EVERY run of 3 consecutive One-Shot cycles
    select sid, coalesce(sum(floor(len / 3.0)), 0)::int * 10 as ht_pts from runs group by sid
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
           coalesce(ht.ht_pts, 0) as htb,
           coalesce(m.pre_pts, 0) as pre_pts, coalesce(m.pre_n, 0) as pre_n,
           case when coalesce(sn.s_ex, 0) - coalesce(sn.s_trs, 0) > 0 then round(100 * (coalesce(sn.s_ma, 0) + sn.s_acc) / (sn.s_ex - sn.s_trs), 4) end as mrate
      from public.stores s join public.circles c on c.id = s.circle_id
      left join agg a on a.sid = s.id left join snap sn on sn.sid = s.id left join ht on ht.sid = s.id left join missed m on m.sid = s.id
     where s.active and coalesce(s.store_type, 'Dedicated') = 'Dedicated'
  )
  select id, code, name, circle_id, circle, held::int, done_n::int, ex, ma, sh, trs, oth, acc, cpct, pts + htb + pre_pts, mrate, late_n::int,
         public._store_level(done_n::int, held::int, mrate, cpct, late_n::int),
         (dense_rank() over (order by pts + htb + pre_pts desc, os_n desc, cs_n desc, cpct asc nulls last))::int, (count(*) over ())::int,
         (dense_rank() over (partition by circle_id order by pts + htb + pre_pts desc, os_n desc, cs_n desc, cpct asc nulls last))::int, (count(*) over (partition by circle_id))::int,
         os_n::int, cs_n::int, htb::int, pre_pts, pre_n::int
    from base
$$;

revoke execute on function public._store_rank(timestamptz, timestamptz) from public, anon, authenticated;

-- ---------- 2) closure + frozen standings tables ----------
create table if not exists public.season_closures (
  season_key  text primary key,              -- e.g. '2026Q4'
  label       text not null,                 -- e.g. 'Q4 2026 (Oct – Dec)'
  season_from timestamptz not null,
  season_to   timestamptz not null,
  closed_at   timestamptz not null default now(),
  closed_by   uuid references public.profiles(id)
);

create table if not exists public.season_standings (
  season_key  text not null references public.season_closures(season_key),
  store_id    uuid not null,
  code        text not null,
  name        text,
  circle      text,
  pan_rank    int,
  circle_rank int,
  points      numeric,
  oneshot     int,
  cleansweep  int,
  hattrick    int,
  preapproved numeric,
  cycles_done int,
  cycles_held int,
  match_rate  numeric,
  level       text,
  primary key (season_key, store_id)
);

alter table public.season_closures enable row level security;
alter table public.season_standings enable row level security;

-- Everyone signed in can read closures/standings (winner banner, Hall
-- of Fame). No insert/update/delete policies: the only write path is
-- close_season() below (security definer), so a frozen result cannot
-- be edited from the client.
drop policy if exists season_closures_read on public.season_closures;
create policy season_closures_read on public.season_closures
  for select to authenticated using (true);
drop policy if exists season_standings_read on public.season_standings;
create policy season_standings_read on public.season_standings
  for select to authenticated using (true);
grant select on public.season_closures, public.season_standings to authenticated;

-- ---------- 3) close_season(): admin freezes a season ----------
create or replace function public.close_season(p_from timestamptz, p_to timestamptz, p_label text)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_key text;
  v_champ jsonb;
  v_n int;
begin
  if not public.is_admin() then
    raise exception 'You do not have permission to perform this action.' using errcode = '42501';
  end if;
  if p_from is null or p_to is null or p_to <= p_from then
    raise exception 'Invalid season window.' using errcode = 'P0001';
  end if;
  -- Season key from the window start, in IST (the app sends local
  -- midnight, which is the previous day in UTC).
  v_key := to_char(p_from at time zone 'Asia/Kolkata', 'YYYY')
           || 'Q' || extract(quarter from (p_from at time zone 'Asia/Kolkata'))::int;
  if exists (select 1 from public.season_closures where season_key = v_key) then
    raise exception 'This season is already closed and its result is frozen.' using errcode = 'P0001';
  end if;

  insert into public.season_closures (season_key, label, season_from, season_to, closed_by)
  values (v_key, coalesce(nullif(trim(p_label), ''), v_key), p_from, p_to, auth.uid());

  insert into public.season_standings
    (season_key, store_id, code, name, circle, pan_rank, circle_rank, points,
     oneshot, cleansweep, hattrick, preapproved, cycles_done, cycles_held, match_rate, level)
  select v_key, r.store_id, r.code, r.name, r.circle, r.pan_rank, r.circle_rank, r.points,
         r.oneshot, r.cleansweep, r.hattrick, r.preapproved, r.cycles_done, r.cycles_held,
         r.match_rate, r.level
    from public._store_rank(p_from, p_to) r
   where r.cycles_done > 0;
  get diagnostics v_n = row_count;
  if v_n = 0 then
    raise exception 'No store completed a cycle in this season, so there is nothing to close.' using errcode = 'P0001';
  end if;

  select jsonb_build_object('season_key', v_key, 'label', c.label, 'closed_at', c.closed_at,
                            'stores', v_n, 'champion', s.code, 'champion_name', s.name,
                            'points', s.points, 'oneshot', s.oneshot,
                            'cleansweep', s.cleansweep, 'hattrick', s.hattrick)
    into v_champ
    from public.season_closures c
    join public.season_standings s on s.season_key = c.season_key and s.pan_rank = 1
   where c.season_key = v_key
   order by s.points desc, s.oneshot desc, s.cleansweep desc
   limit 1;
  return v_champ;
end $$;

revoke execute on function public.close_season(timestamptz, timestamptz, text) from public, anon;
grant execute on function public.close_season(timestamptz, timestamptz, text) to authenticated;
