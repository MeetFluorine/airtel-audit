-- =====================================================================
-- 44_am_role_ranking_dedicated.sql | AM role + Dedicated-only ranking.
--
--   (1) RANKING IS DEDICATED-ONLY. Shared stores no longer fight the
--       ranking: _store_rank() now only counts stores whose store_type
--       is Dedicated (NULL counts as Dedicated — those are legacy
--       stores from before the type existed). Shared stores get no
--       points, no level, no rank, and no pre-approved grant. The
--       ranking page, Top 3, circles table and Excel export all read
--       _store_rank(), so they follow automatically. rank_my_store()
--       now also returns the store's type when it is not ranked, so
--       the app can tell a Shared store why it is not ranked.
--   (2) NEW ROLE AM (Assistant Manager). An AM is assigned to one or
--       more circles (am_assignments, same shape as
--       circle_head_assignments) and sees the Circle-Head view for
--       those circles — dashboard, stores, ranking, reports, shortage
--       review — exactly like a Circle Head. Admin-only actions
--       (approve users, change roles, manage circles/cycles, delete
--       users, category management) stay admin-only. AMs never appear
--       in the Circle Head Summary: that list is built only from
--       circle_head_assignments + role = CIRCLE_HEAD, so AMs are
--       excluded by construction. Circles with no Circle Head keep
--       showing as "Unassigned" cards, so the admin can see the gap.
--
--   ORDERING: run after 41 (it redefines _store_rank, rank_my_store
--   and rank_staff on top of 41's versions). If 36, 37, 40 or 41 is
--   ever re-run after this file, re-run this file again.
--   IMPORTANT — run database/44a_am_enum.sql FIRST, on its own, and
--   let it finish before running this file. The enum value 'AM' must
--   be committed before any statement here can use it; running this
--   file without 44a first fails with error 55P04 (unsafe use of new
--   enum value). The ALTER TYPE line is intentionally NOT in this
--   file — it lives in 44a.
-- Run once in the Supabase SQL editor (safe to re-run).
-- =====================================================================


-- ---------- (A) the AM role value lives in 44a_am_enum.sql — run it first ----------

-- ---------- (B) AM circle assignments (mirrors circle_head_assignments) ----------
create table if not exists public.am_assignments (
  user_id   uuid not null references public.profiles(id) on delete cascade,
  circle_id uuid not null references public.circles(id) on delete cascade,
  assigned_at timestamptz not null default now(),
  primary key (user_id, circle_id)
);
alter table public.am_assignments enable row level security;
drop policy if exists ama_read  on public.am_assignments;
drop policy if exists ama_admin on public.am_assignments;
create policy ama_read  on public.am_assignments for select to authenticated using (user_id = auth.uid() or public.is_admin());
create policy ama_admin on public.am_assignments for all to authenticated using (public.is_admin()) with check (public.is_admin());
grant select, insert, update, delete on public.am_assignments to authenticated;

-- ---------- (C) scope helpers: an AM manages the stores of their circles ----------
create or replace function public.can_manage_circle(p_circle uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select public.is_admin() or (
    (public.app_role() = 'CIRCLE_HEAD' and exists (
      select 1 from public.circle_head_assignments a where a.user_id = auth.uid() and a.circle_id = p_circle))
    or (public.app_role() = 'AM' and exists (
      select 1 from public.am_assignments a where a.user_id = auth.uid() and a.circle_id = p_circle)))
$$;

create or replace function public.can_manage_store(p_store uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce(public.is_admin() or (
    (public.app_role() = 'CIRCLE_HEAD' and exists (
      select 1 from public.stores s
      join public.circle_head_assignments a on a.circle_id = s.circle_id and a.user_id = auth.uid()
      where s.id = p_store))
    or (public.app_role() = 'AM' and exists (
      select 1 from public.stores s
      join public.am_assignments a on a.circle_id = s.circle_id and a.user_id = auth.uid()
      where s.id = p_store))), false)
$$;

-- ---------- (D) AM reads audit cycles (store users still only see their own) ----------
drop policy if exists cycles_read on public.audit_cycles;
create policy cycles_read on public.audit_cycles for select to authenticated using (
  public.app_role() in ('ADMIN','CIRCLE_HEAD','AM')
  or (status in ('ACTIVE','COMPLETED') and exists (
        select 1 from public.audit_cycle_stores s where s.audit_cycle_id = audit_cycles.id and s.store_id = public.my_store_id())));

-- ---------- (E) changing a role clears the AM assignment too ----------
create or replace function public.admin_set_role(p_user uuid, p_role public.user_role) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not public.is_admin() then raise exception 'You do not have permission to perform this action.' using errcode = '42501'; end if;
  if p_user = auth.uid() then raise exception 'You cannot change your own role.' using errcode = '42501'; end if;
  update public.profiles set role = p_role, status = 'APPROVED', reviewed_by = auth.uid(), reviewed_at = now() where id = p_user;
  if p_role <> 'STORE_USER' then delete from public.user_store_assignments where user_id = p_user; end if;
  if p_role <> 'CIRCLE_HEAD' then delete from public.circle_head_assignments where user_id = p_user; end if;
  if p_role <> 'AM' then delete from public.am_assignments where user_id = p_user; end if;
end $$;

-- ---------- (F) deleting a user wipes their AM assignment ----------
create or replace function public._erase_user(p_user uuid, p_by text) returns void
language plpgsql security definer set search_path = '' as $$
declare p public.profiles; v_store uuid;
begin
  select * into p from public.profiles where id = p_user for update;
  if not found or p.deleted_at is not null then raise exception 'User not found.' using errcode = 'P0002'; end if;
  select store_id into v_store from public.user_store_assignments where user_id = p_user;
  perform public.log_event('USER_DELETED', v_store, null, null, p_user, jsonb_build_object('deleted_role', p.role, 'by', p_by));
  delete from public.user_store_assignments where user_id = p_user;
  delete from public.circle_head_assignments where user_id = p_user;
  delete from public.am_assignments where user_id = p_user;
  update public.profiles
     set full_name = 'Deleted user', email = null, mobile = null, employee_id = null, requested_store_id = null,
         reject_reason = null, status = 'REJECTED', deleted_at = now()
   where id = p_user;
  delete from auth.users where id = p_user;
end $$;

-- ---------- (G) approving a management request: AM + their circles ----------
create or replace function public.admin_approve_management(p_user uuid, p_role public.user_role, p_circles uuid[]) returns void
language plpgsql security definer set search_path = '' as $$
declare v public.profiles;
begin
  if not public.is_admin() then raise exception 'You do not have permission to perform this action.' using errcode = '42501'; end if;
  if p_user = auth.uid() then raise exception 'You cannot change your own role.' using errcode = '42501'; end if;
  if p_role is null or p_role not in ('CIRCLE_HEAD', 'ADMIN', 'AM') then raise exception 'Choose Circle Head, Assistant Manager or Admin.' using errcode = 'P0001'; end if;
  select * into v from public.profiles where id = p_user and deleted_at is null for update;
  if not found then raise exception 'User not found.' using errcode = 'P0002'; end if;
  if v.status = 'APPROVED' then raise exception 'This user is already active. Use the Role button to change their role.' using errcode = 'P0001'; end if;
  if p_role in ('CIRCLE_HEAD', 'AM') and coalesce(array_length(p_circles, 1), 0) = 0 then raise exception 'Select at least one circle.' using errcode = 'P0001'; end if;
  update public.profiles
     set role = p_role, status = 'APPROVED', reviewed_by = auth.uid(), reviewed_at = now(), reject_reason = null,
         requested_role = null, requested_circles = null, requested_store_id = null
   where id = p_user;
  delete from public.user_store_assignments where user_id = p_user;
  delete from public.circle_head_assignments where user_id = p_user;
  delete from public.am_assignments where user_id = p_user;
  if p_role = 'CIRCLE_HEAD' then
    insert into public.circle_head_assignments(user_id, circle_id) select p_user, c from unnest(p_circles) c on conflict do nothing;
  elsif p_role = 'AM' then
    insert into public.am_assignments(user_id, circle_id) select p_user, c from unnest(p_circles) c on conflict do nothing;
  end if;
  perform public.log_event('USER_APPROVED', null, null, null, p_user, jsonb_build_object('role', p_role, 'circles', p_circles));
end $$;

-- ---------- (H) sign-up: an AM request records the role + circles ----------
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_store uuid := public.try_uuid(new.raw_user_meta_data->>'store_id');
  v_req public.user_role := case upper(btrim(coalesce(new.raw_user_meta_data->>'requested_role', ''))) when 'CIRCLE_HEAD' then 'CIRCLE_HEAD'::public.user_role when 'ADMIN' then 'ADMIN'::public.user_role when 'AM' then 'AM'::public.user_role else null end;
  v_circ text[] := null;
begin
  if v_req in ('CIRCLE_HEAD', 'AM') then       -- keep only circle codes that really exist
    select array_agg(c.code order by c.code) into v_circ from public.circles c
     where c.code in (select jsonb_array_elements_text(case when jsonb_typeof(new.raw_user_meta_data->'requested_circles') = 'array' then new.raw_user_meta_data->'requested_circles' else '[]'::jsonb end));
  end if;
  insert into public.profiles(id, full_name, employee_id, email, mobile, role, status, requested_store_id, requested_role, requested_circles)
  values (new.id,
          coalesce(nullif(btrim(new.raw_user_meta_data->>'full_name'), ''), split_part(new.email, '@', 1)),
          nullif(btrim(new.raw_user_meta_data->>'employee_id'), ''),
          new.email,
          nullif(btrim(new.raw_user_meta_data->>'mobile'), ''),
          'STORE_USER', 'PENDING',                       -- the role is NEVER taken from the sign-up form
          case when v_req is null then (select id from public.stores where id = v_store and active) else null end,
          v_req, v_circ);
  return new;
end $$;

alter table public.profiles drop constraint if exists profiles_requested_role_chk;
alter table public.profiles add constraint profiles_requested_role_chk check (requested_role is null or requested_role in ('CIRCLE_HEAD', 'ADMIN', 'AM'));

-- ---------- (I) ranking counts Dedicated stores only (Shared stores never rank) ----------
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
     where s.active and coalesce(s.store_type, 'Dedicated') = 'Dedicated' and c.status <> 'DRAFT'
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

-- ---------- (J) a store that is not ranked learns its type (Shared vs Dedicated) ----------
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

-- ---------- (K) ranking for staff: AM sees their circles (Dedicated stores only) ----------
create or replace function public.rank_staff(p_from timestamptz, p_to timestamptz) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_role public.user_role := public.app_role();
        v_out jsonb;
begin
  if v_role is null or v_role not in ('ADMIN', 'CIRCLE_HEAD', 'AM') then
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
                where v_role = 'ADMIN' or exists (select 1 from public.circle_head_assignments a where a.user_id = auth.uid() and a.circle_id = cr.circle_id)
                   or exists (select 1 from public.am_assignments a where a.user_id = auth.uid() and a.circle_id = cr.circle_id)))
    into v_out;
  return v_out;
end $$;

-- ---------- (L) dashboard / reports / review RPCs: AM passes the staff gate ----------
create or replace function public.dash_overview(p_cycle uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v jsonb;
begin
  if public.app_role() not in ('ADMIN','CIRCLE_HEAD','AM') then raise exception 'You do not have permission to perform this action.' using errcode = '42501'; end if;
  with r as (select * from public._dash_rows(p_cycle)),
  tot as (
    select count(*) as stores, count(*) filter (where audit_status = 'COMPLETED') as completed, count(*) filter (where audit_status = 'IN_PROGRESS') as in_progress,
           count(*) filter (where audit_status = 'NOT_STARTED') as not_started, count(*) filter (where base_frozen) as base_frozen,
           coalesce(sum(expected) filter (where audit_status = 'COMPLETED'), 0) as expected, coalesce(sum(physical) filter (where audit_status = 'COMPLETED'), 0) as physical,
           coalesce(sum(matched) filter (where audit_status = 'COMPLETED'), 0) as matched, coalesce(sum(short) filter (where audit_status = 'COMPLETED'), 0) as short,
           coalesce(sum(excess) filter (where audit_status = 'COMPLETED'), 0) as excess from r),
  grp as (
    select a.user_id::text as key, p.full_name as label, a.circle_id from public.circle_head_assignments a
      join public.profiles p on p.id = a.user_id and p.status = 'APPROVED' and p.role = 'CIRCLE_HEAD'
    union all
    select 'circle:' || c.code, 'Unassigned · ' || c.code, c.id from public.circles c
     where not exists (select 1 from public.circle_head_assignments a2 join public.profiles p2 on p2.id = a2.user_id and p2.status = 'APPROVED' and p2.role = 'CIRCLE_HEAD' where a2.circle_id = c.id)),
  heads as (
    select g.key, g.label, array_agg(distinct r.circle order by r.circle) as circles, count(*) as stores, count(*) filter (where r.audit_status = 'COMPLETED') as completed,
           coalesce(sum(r.expected) filter (where r.audit_status = 'COMPLETED'), 0) as expected, coalesce(sum(r.physical) filter (where r.audit_status = 'COMPLETED'), 0) as physical,
           coalesce(sum(r.matched) filter (where r.audit_status = 'COMPLETED'), 0) as matched, coalesce(sum(r.short) filter (where r.audit_status = 'COMPLETED'), 0) as short,
           coalesce(sum(r.excess) filter (where r.audit_status = 'COMPLETED'), 0) as excess
      from grp g join r on r.circle_id = g.circle_id group by g.key, g.label),
  integ as (
    select count(*) filter (where event_type = 'SERIAL_DUPLICATE') as duplicates, count(*) filter (where event_type = 'UNLISTED_SERIAL_ADDED') as unlisted,
           count(*) filter (where event_type = 'ENTRY_EDITED') as edited, count(*) filter (where event_type = 'AUDIT_REOPENED') as reopened,
           count(*) filter (where event_type in ('SERIAL_NOT_FOUND','VALIDATION_FAILED')) as failed_validation
      from public.audit_events where audit_cycle_id = p_cycle and store_id in (select store_id from public._scope())),
  act as (
    select e.id, e.event_type, e.created_at, e.store_id, s.code as store_code, pr.full_name as actor
      from public.audit_events e left join public.stores s on s.id = e.store_id left join public.profiles pr on pr.id = e.user_id
     where e.audit_cycle_id = p_cycle and e.store_id in (select store_id from public._scope())
       and e.event_type in ('AUDIT_STARTED','AUDIT_SUBMITTED','AUDIT_REOPENED','BASE_FROZEN')
     order by e.created_at desc limit 12)
  select jsonb_build_object(
    'totals', (select to_jsonb(tot) || jsonb_build_object('match_rate', case when tot.expected > 0 then round(100 * tot.matched / tot.expected, 1) end) from tot),
    'heads', (select coalesce(jsonb_agg(to_jsonb(h) || jsonb_build_object('match_rate', case when h.expected > 0 then round(100 * h.matched / h.expected, 1) end,
                'status', public._health(case when h.expected > 0 then round(100 * h.matched / h.expected, 1) end, h.completed)) order by h.label), '[]') from heads h),
    'integrity', (select to_jsonb(integ) from integ),
    'activity', (select coalesce(jsonb_agg(to_jsonb(act) order by act.created_at desc), '[]') from act)) into v;
  return v;
end $$;

create or replace function public.dash_stores(p_cycle uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if public.app_role() not in ('ADMIN','CIRCLE_HEAD','AM') then raise exception 'You do not have permission to perform this action.' using errcode = '42501'; end if;
  return (select coalesce(jsonb_agg(to_jsonb(r) order by r.circle, r.code), '[]') from public._dash_rows(p_cycle) r);
end $$;

create or replace function public.dash_search(p_cycle uuid, p_q text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v text := upper(btrim(coalesce(p_q, '')));
begin
  if public.app_role() not in ('ADMIN','CIRCLE_HEAD','AM') then raise exception 'You do not have permission to perform this action.' using errcode = '42501'; end if;
  if length(v) < 3 then return '[]'::jsonb; end if;
  return (select coalesce(jsonb_agg(to_jsonb(x)), '[]') from (
    (select 'Base stock'::text as source, s.id as store_id, s.code as store_code, b.item_code, b.item_sno as serial, b.item_description
       from public.base_stock b join public.audit_cycle_stores a on a.active_upload_id = b.upload_id and a.audit_cycle_id = p_cycle
       join public.stores s on s.id = b.store_id
      where b.store_id in (select store_id from public._scope()) and (starts_with(coalesce(b.item_sno, ''), v) or strpos(upper(b.item_code), v) > 0) limit 60)
    union all
    (select 'Scanned', s.id, s.code, sc.item_code, sc.item_sno, null::text
       from public.audit_serial_scans sc join public.stores s on s.id = sc.store_id
      where sc.audit_cycle_id = p_cycle and sc.store_id in (select store_id from public._scope()) and (starts_with(sc.item_sno, v) or strpos(upper(sc.item_code), v) > 0) limit 60)) x);
end $$;

create or replace function public.serial_cross_store(p_cycle uuid, p_store uuid, p_serials text[]) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if public.app_role() not in ('ADMIN','CIRCLE_HEAD','AM') or not public.can_manage_store(p_store) then
    raise exception 'You do not have permission to perform this action.' using errcode = '42501'; end if;
  return (select coalesce(jsonb_object_agg(t.serial, t.label), '{}') from (
    select b.item_sno as serial, case when public.can_manage_store(b.store_id) then s.code else 'Another circle' end as label
      from public.base_stock b join public.audit_cycle_stores a on a.active_upload_id = b.upload_id and a.audit_cycle_id = p_cycle
      join public.stores s on s.id = b.store_id
     where b.audit_cycle_id = p_cycle and b.store_id <> p_store and b.item_sno = any (p_serials)) t);
end $$;

create or replace function public.dash_trend(p_cycle uuid, p_limit int default 6) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if public.app_role() not in ('ADMIN','CIRCLE_HEAD','AM') then raise exception 'You do not have permission to perform this action.' using errcode = '42501'; end if;
  return (select coalesce(jsonb_agg(to_jsonb(t) order by t.created_at), '[]') from (
    select c.id, c.name, c.created_at, (select count(*) from public._scope()) as stores,
           count(ses.id) filter (where ses.status = 'LOCKED') as completed, count(ses.id) filter (where ses.status = 'IN_PROGRESS') as in_progress,
           coalesce(sum(ses.expected_units) filter (where ses.status = 'LOCKED'), 0) as expected, coalesce(sum(ses.matched_units) filter (where ses.status = 'LOCKED'), 0) as matched,
           coalesce(sum(ses.short_units) filter (where ses.status = 'LOCKED'), 0) as short, coalesce(sum(ses.excess_units) filter (where ses.status = 'LOCKED'), 0) as excess
      from (select * from public.audit_cycles where created_at <= (select created_at from public.audit_cycles where id = p_cycle) order by created_at desc limit greatest(p_limit, 1)) c
      left join lateral (select distinct on (s.store_id) s.* from public.audit_sessions s join public._scope() sc on sc.store_id = s.store_id
                          where s.audit_cycle_id = c.id and s.status in ('IN_PROGRESS','LOCKED') order by s.store_id, s.version desc) ses on true
     group by c.id, c.name, c.created_at) t);
end $$;

create or replace function public.dash_trend_circles(p_cycle uuid, p_limit int, p_circles text[]) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if public.app_role() not in ('ADMIN','CIRCLE_HEAD','AM') then raise exception 'You do not have permission to perform this action.' using errcode = '42501'; end if;
  return (
    with sc2 as (
      select sc.store_id from public._scope() sc
        join public.stores st on st.id = sc.store_id
        join public.circles ci on ci.id = st.circle_id
       where ci.code = any(p_circles))
    select coalesce(jsonb_agg(to_jsonb(t) order by t.created_at), '[]'::jsonb) from (
      select c.id, c.name, c.created_at, (select count(*) from sc2) as stores,
             count(ses.id) filter (where ses.status = 'LOCKED') as completed, count(ses.id) filter (where ses.status = 'IN_PROGRESS') as in_progress,
             coalesce(sum(ses.expected_units) filter (where ses.status = 'LOCKED'), 0) as expected, coalesce(sum(ses.matched_units) filter (where ses.status = 'LOCKED'), 0) as matched,
             coalesce(sum(ses.short_units) filter (where ses.status = 'LOCKED'), 0) as short, coalesce(sum(ses.excess_units) filter (where ses.status = 'LOCKED'), 0) as excess
        from (select * from public.audit_cycles where created_at <= (select created_at from public.audit_cycles where id = p_cycle) order by created_at desc limit greatest(p_limit, 1)) c
        left join lateral (select distinct on (s.store_id) s.* from public.audit_sessions s join sc2 on sc2.store_id = s.store_id
                            where s.audit_cycle_id = c.id and s.status in ('IN_PROGRESS','LOCKED') order by s.store_id, s.version desc) ses on true
       group by c.id, c.name, c.created_at) t);
end $$;

create or replace function public.audit_log(p_from date default null, p_to date default null, p_type text default null, p_store uuid default null, p_cycle uuid default null,
                                            p_q text default null, p_offset int default 0, p_limit int default 50) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v jsonb; v_q text := nullif(btrim(coalesce(p_q, '')), ''); v_limit int := least(greatest(coalesce(p_limit, 50), 1), 200); v_off int := greatest(coalesce(p_offset, 0), 0);
begin
  if public.app_role() not in ('ADMIN','CIRCLE_HEAD','AM') then raise exception 'You do not have permission to perform this action.' using errcode = '42501'; end if;
  if p_store is not null and not public.can_manage_store(p_store) then raise exception 'You do not have permission to perform this action.' using errcode = '42501'; end if;
  with sc as (select store_id from public._scope()),
  q as (
    select e.id, e.created_at, e.event_type, e.role, e.record_id, e.metadata, pr.full_name as user_name, pr.email as user_email, st.code as store_code, cy.name as cycle_name
      from public.audit_events e left join public.profiles pr on pr.id = e.user_id left join public.stores st on st.id = e.store_id left join public.audit_cycles cy on cy.id = e.audit_cycle_id
     where (e.store_id in (select store_id from sc) or (e.store_id is null and public.is_admin()))
       and (p_from is null or (e.created_at at time zone 'Asia/Kolkata')::date >= p_from) and (p_to is null or (e.created_at at time zone 'Asia/Kolkata')::date <= p_to)
       and (p_type is null or e.event_type = p_type) and (p_store is null or e.store_id = p_store) and (p_cycle is null or e.audit_cycle_id = p_cycle)
       and (v_q is null or pr.full_name ilike '%' || v_q || '%' or pr.email ilike '%' || v_q || '%' or st.code ilike '%' || v_q || '%' or e.metadata::text ilike '%' || v_q || '%'))
  select jsonb_build_object('total', (select count(*) from q),
    'rows', coalesce((select jsonb_agg(to_jsonb(x) order by x.created_at desc, x.id desc) from (select * from q order by created_at desc, id desc offset v_off limit v_limit) x), '[]')) into v;
  return v;
end $$;

create or replace function public.cycle_progress(p_cycle uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  if public.app_role() not in ('ADMIN','CIRCLE_HEAD','AM') then raise exception 'You do not have permission to perform this action.' using errcode = '42501'; end if;
  perform public._close_overdue_cycles();
  return (select jsonb_build_object('completed', count(*) filter (where audit_status = 'COMPLETED'), 'total', count(*),
            'overdue', count(*) filter (where audit_status <> 'COMPLETED' and (select deadline_at from public.audit_cycles where id = p_cycle) < now()))
            from public._dash_rows(p_cycle));
end $$;

create or replace function public.report_rows(p_report text, p_cycle uuid, p_circle uuid default null, p_store uuid default null,
                                              p_include_matched boolean default false, p_offset int default 0, p_limit int default 1000, p_export boolean default false,
                                              p_variance_type text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v jsonb; v_limit int := least(greatest(coalesce(p_limit, 1000), 1), 5000); v_off int := greatest(coalesce(p_offset, 0), 0);
begin
  if public.app_role() not in ('ADMIN','CIRCLE_HEAD','AM') then raise exception 'You do not have permission to perform this action.' using errcode = '42501'; end if;
  if p_store is not null and not public.can_manage_store(p_store) then raise exception 'You do not have permission to perform this action.' using errcode = '42501'; end if;
  if p_report not in ('variance','serial','nonserial','circle_summary',
                      'store_audit','pan_india','store_status','users') then raise exception 'Unknown report.' using errcode = 'P0001'; end if;

  if p_report in ('variance','serial','nonserial') then
    with sc as (select s.id from public._scope() x join public.stores s on s.id = x.store_id where (p_circle is null or s.circle_id = p_circle) and (p_store is null or s.id = p_store)),
    ses as (select distinct on (x.store_id) x.* from public.audit_sessions x join sc on sc.id = x.store_id where x.audit_cycle_id = p_cycle and x.status = 'LOCKED' order by x.store_id, x.version desc),
    q as (
      select cy.name as "Audit Cycle", c.code as "Circle", st.code as "Store", r.item_code as "Item Code", r.inventory_status as "Inventory Status", r.item_description as "Item Description",
             r.item_uom as "UOM", r.item_quality as "Quality",
             case when r.is_serialized and r.result = 'SHORT' then r.item_sno end as "System Serial", case when r.is_serialized and r.result = 'EXCESS' then r.item_sno end as "Physical Serial",
             r.expected_qty as "Expected Qty", r.physical_qty as "Physical Qty", r.matched_qty as "Matched Qty", r.short_qty as "Short Qty", r.excess_qty as "Excess Qty",
             case when r.result = 'MATCH' then 'MATCH' when r.result = 'SHORT' then 'SHORT' when r.is_unlisted then 'EXCESS (UNLISTED)' else 'EXCESS' end as "Variance Type",
             to_char(ses.submitted_at at time zone 'Asia/Kolkata', 'YYYY-MM-DD') as "Audit Date", pr.full_name as "Submitted By",
             case when r.is_serialized then 'Serialized' else 'Non-Serialized' end as "Type",
             case when r.inventory_status ilike '%transit%' then 'Yes' else 'No' end as "In Transit",
             case when r.result = 'SHORT' then rm.rm_text end as "Shortage Remark",
             case when r.result = 'SHORT' then coalesce(rm.acc, 0) end as "Accepted Qty",
             case when r.result = 'SHORT' then greatest(r.short_qty - coalesce(rm.acc, 0), 0) end as "Revised Genuine Qty"
        from public.reconciliation_results r join ses on ses.id = r.session_id join public.stores st on st.id = r.store_id join public.circles c on c.id = st.circle_id
        join public.audit_cycles cy on cy.id = r.audit_cycle_id left join public.profiles pr on pr.id = ses.submitted_by
        left join lateral (select rr.remark as rm_text,
                                  case when rr.status = 'REVIEWED' and coalesce(rr.accepted_qty, 0) > 0 then least(rr.accepted_qty, r.short_qty) else 0 end as acc
                             from public.result_remarks rr
                            where rr.store_id = r.store_id and rr.audit_cycle_id = r.audit_cycle_id and rr.item_code = r.item_code
                              and rr.inventory_status = coalesce(r.inventory_status, '') and rr.item_quality = coalesce(r.item_quality, '')
                              and rr.item_sno = coalesce(r.item_sno, '')) rm on r.result = 'SHORT'
       where (coalesce(p_include_matched, false) or r.result <> 'MATCH')
         and (p_report = 'variance' or (p_report = 'serial' and r.is_serialized) or (p_report = 'nonserial' and not r.is_serialized))
         and (p_variance_type is null or (p_variance_type = 'SHORT' and r.result = 'SHORT') or (p_variance_type = 'EXCESS' and r.result = 'EXCESS')))
    select jsonb_build_object('total', (select count(*) from q),
      'rows', coalesce((select jsonb_agg(to_jsonb(x)) from (select * from q order by "Circle", "Store", "Variance Type", "Item Code", coalesce("System Serial", "Physical Serial") offset v_off limit v_limit) x), '[]')) into v;

  elsif p_report = 'circle_summary' then
    with sc as (select s.id from public._scope() x join public.stores s on s.id = x.store_id where (p_circle is null or s.circle_id = p_circle) and (p_store is null or s.id = p_store)),
    d as (select r.* from public._dash_rows(p_cycle) r join sc on sc.id = r.store_id),
    g as (select d.circle_id, d.circle, count(*) as stores, count(*) filter (where audit_status = 'COMPLETED') as completed, count(*) filter (where audit_status = 'IN_PROGRESS') as in_progress,
                 count(*) filter (where audit_status = 'NOT_STARTED') as not_started, coalesce(sum(expected) filter (where audit_status = 'COMPLETED'), 0) as expected,
                 coalesce(sum(physical) filter (where audit_status = 'COMPLETED'), 0) as physical, coalesce(sum(matched) filter (where audit_status = 'COMPLETED'), 0) as matched,
                 coalesce(sum(short) filter (where audit_status = 'COMPLETED'), 0) as short, coalesce(sum(excess) filter (where audit_status = 'COMPLETED'), 0) as excess from d group by d.circle_id, d.circle),
    q as (
      select (select name from public.audit_cycles where id = p_cycle) as "Audit Cycle", g.circle as "Circle",
             (select string_agg(p.full_name, ', ' order by p.full_name) from public.circle_head_assignments a join public.profiles p on p.id = a.user_id and p.status = 'APPROVED' and p.role = 'CIRCLE_HEAD' where a.circle_id = g.circle_id) as "Circle Head",
             g.stores as "Stores", g.completed as "Completed", g.in_progress as "In Progress", g.not_started as "Not Started", g.expected as "Expected Units", g.physical as "Physical Units",
             g.matched as "Matched Units", g.short as "Short Units", g.excess as "Excess Units", case when g.expected > 0 then round(100 * g.matched / g.expected, 1) end as "Match Rate %",
             case public._health(case when g.expected > 0 then round(100 * g.matched / g.expected, 1) end, g.completed)
               when 'HEALTHY' then 'Healthy' when 'WARNING' then 'Warning' when 'CRITICAL' then 'Critical' when 'PENDING' then 'Pending' end as "Status" from g)
    select jsonb_build_object('total', (select count(*) from q),
      'rows', coalesce((select jsonb_agg(to_jsonb(x)) from (select * from q order by "Circle" offset v_off limit v_limit) x), '[]')) into v;

  elsif p_report = 'store_audit' then  -- one store: full reconciliation (overview + variance), serialized / non-serialized split
    if p_store is null then raise exception 'Select a store for this report.' using errcode = 'P0001'; end if;
    with ses as (select distinct on (x.store_id) x.* from public.audit_sessions x where x.audit_cycle_id = p_cycle and x.store_id = p_store and x.status = 'LOCKED' order by x.store_id, x.version desc),
    q as (
      select cy.name as "Audit Cycle", c.code as "Circle", st.code as "Store Code", st.name as "Store Name",
             r.item_code as "Item Code", r.item_description as "Item Description", r.inventory_status as "Inventory Status",
             r.item_uom as "UOM", r.item_quality as "Quality",
             case when r.is_serialized then 'Serialized' else 'Non-Serialized' end as "Type",
             case when r.is_serialized then r.item_sno end as "Serial No",
             r.expected_qty as "Expected Qty", r.physical_qty as "Physical Qty", r.matched_qty as "Matched Qty",
             r.short_qty as "Short Qty", r.excess_qty as "Excess Qty", r.result as "Result",
             case when r.inventory_status ilike '%transit%' then 'Yes' else 'No' end as "In Transit",
             to_char(ses.submitted_at at time zone 'Asia/Kolkata', 'YYYY-MM-DD') as "Audit Date", pr.full_name as "Submitted By",
             case when r.result = 'SHORT' then rm.rm_text end as "Shortage Remark",
             case when r.result = 'SHORT' then coalesce(rm.acc, 0) end as "Accepted Qty",
             case when r.result = 'SHORT' then greatest(r.short_qty - coalesce(rm.acc, 0), 0) end as "Revised Genuine Qty",
             case when r.result = 'MATCH' and coalesce(r.expected_qty, 0) = 0 and coalesce(r.physical_qty, 0) = 0 and coalesce(r.matched_qty, 0) = 0
                   and coalesce(r.short_qty, 0) = 0 and coalesce(r.excess_qty, 0) = 0 then 'Zero-qty MATCH (noise)' end as "Row Note"
        from public.reconciliation_results r join ses on ses.id = r.session_id join public.stores st on st.id = r.store_id join public.circles c on c.id = st.circle_id
        join public.audit_cycles cy on cy.id = r.audit_cycle_id left join public.profiles pr on pr.id = ses.submitted_by
        left join lateral (select rr.remark as rm_text,
                                  case when rr.status = 'REVIEWED' and coalesce(rr.accepted_qty, 0) > 0 then least(rr.accepted_qty, r.short_qty) else 0 end as acc
                             from public.result_remarks rr
                            where rr.store_id = r.store_id and rr.audit_cycle_id = r.audit_cycle_id and rr.item_code = r.item_code
                              and rr.inventory_status = coalesce(r.inventory_status, '') and rr.item_quality = coalesce(r.item_quality, '')
                              and rr.item_sno = coalesce(r.item_sno, '')) rm on r.result = 'SHORT')
    select jsonb_build_object('total', (select count(*) from q),
      'rows', coalesce((select jsonb_agg(to_jsonb(x)) from (select * from q order by "Type", "Result", "Item Code", "Serial No" offset v_off limit v_limit) x), '[]')) into v;

  elsif p_report = 'pan_india' then  -- one row per store: overview with shortage splits
    with sc as (select s.id from public._scope() x join public.stores s on s.id = x.store_id where (p_circle is null or s.circle_id = p_circle) and (p_store is null or s.id = p_store)),
    ses as (select distinct on (x.store_id) x.id, x.store_id, x.submitted_by from public.audit_sessions x join sc on sc.id = x.store_id where x.audit_cycle_id = p_cycle and x.status = 'LOCKED' order by x.store_id, x.version desc),
    agg as (
      select r.store_id,
             coalesce(sum(r.short_qty) filter (where r.inventory_status ilike '%transit%'), 0) as t_transit,
             coalesce(sum(r.short_qty) filter (where not (r.inventory_status ilike '%transit%')), 0) as t_other,
             coalesce(sum(r.short_qty) filter (where r.is_serialized), 0) as t_sser,
             coalesce(sum(r.short_qty) filter (where not r.is_serialized), 0) as t_snon
        from public.reconciliation_results r join ses on ses.id = r.session_id where r.result = 'SHORT' group by r.store_id),
    q as (
      select cy.name as "Audit Cycle", d.circle as "Circle", d.code as "Store Code", d.name as "Store Name",
             d.expected as "Expected Units", d.physical as "Physical Units", d.matched as "Matched Units", d.short as "Short Units",
             case when d.audit_status = 'COMPLETED' then coalesce(a.t_transit, 0) end as "Short In Transit",
             case when d.audit_status = 'COMPLETED' then coalesce(a.t_other, 0) end as "Short Other",
             case when d.audit_status = 'COMPLETED' then coalesce(a.t_sser, 0) end as "Short Serialized",
             case when d.audit_status = 'COMPLETED' then coalesce(a.t_snon, 0) end as "Short Non-Serialized",
             d.excess as "Excess Units", d.match_rate as "Match Rate %",
             case d.audit_status when 'COMPLETED' then 'Completed' when 'IN_PROGRESS' then 'In Progress' else 'Not Started' end as "Audit Status",
             pr.full_name as "Submitted By", d.version as "Version",
             to_char(d.last_updated at time zone 'Asia/Kolkata', 'YYYY-MM-DD HH24:MI') as "Last Updated"
        from public._dash_rows(p_cycle) d join sc on sc.id = d.store_id join public.audit_cycles cy on cy.id = p_cycle
        left join agg a on a.store_id = d.store_id left join ses s2 on s2.store_id = d.store_id left join public.profiles pr on pr.id = s2.submitted_by)
    select jsonb_build_object('total', (select count(*) from q),
      'rows', coalesce((select jsonb_agg(to_jsonb(x)) from (select * from q order by "Circle", "Store Code" offset v_off limit v_limit) x), '[]')) into v;

  elsif p_report = 'store_status' then  -- who completed, who is pending
    with sc as (select s.id from public._scope() x join public.stores s on s.id = x.store_id where (p_circle is null or s.circle_id = p_circle) and (p_store is null or s.id = p_store)),
    q as (
      select cy.name as "Audit Cycle", d.circle as "Circle", d.code as "Store Code", d.name as "Store Name",
             case d.audit_status when 'COMPLETED' then 'Completed' when 'IN_PROGRESS' then 'In Progress' else 'Not Started' end as "Audit Status",
             d.version as "Version",
             to_char(s.started_at at time zone 'Asia/Kolkata', 'YYYY-MM-DD HH24:MI') as "Started At",
             to_char(s.submitted_at at time zone 'Asia/Kolkata', 'YYYY-MM-DD HH24:MI') as "Submitted At",
             pr.full_name as "Submitted By", d.match_rate as "Match Rate %",
             to_char(cy.deadline_at at time zone 'Asia/Kolkata', 'YYYY-MM-DD') as "Deadline",
             case when cy.deadline_at is null then null else ceil(extract(epoch from (cy.deadline_at - now())) / 86400)::int end as "Days Left",
             p0.full_name as "Started By",
             p3.full_name as "Reopened By", to_char(s.reopened_at at time zone 'Asia/Kolkata', 'YYYY-MM-DD HH24:MI') as "Reopened At", s.reopen_reason as "Reopen Reason",
             (select string_agg(p.full_name, ', ' order by p.full_name) from public.circle_head_assignments a join public.profiles p on p.id = a.user_id and p.status = 'APPROVED' and p.role = 'CIRCLE_HEAD' where a.circle_id = d.circle_id) as "Circle Head",
             case when d.audit_status = 'COMPLETED' then 0 when cy.deadline_at is null then null
                  else greatest(0, ceil(extract(epoch from (now() - cy.deadline_at)) / 86400))::int end as "Overdue Days"
        from public._dash_rows(p_cycle) d join sc on sc.id = d.store_id join public.audit_cycles cy on cy.id = p_cycle
        left join public.audit_sessions s on s.id = d.session_id left join public.profiles pr on pr.id = s.submitted_by
        left join public.profiles p0 on p0.id = s.started_by left join public.profiles p3 on p3.id = s.reopened_by)
    select jsonb_build_object('total', (select count(*) from q),
      'rows', coalesce((select jsonb_agg(to_jsonb(x)) from (select * from q order by "Circle", "Store Code" offset v_off limit v_limit) x), '[]')) into v;

  else  -- users: user list (PAN India)
    with sc as (select store_id from public._scope()),
    q as (
      select p.full_name as "Full Name", p.employee_id as "Employee ID", p.email as "Email", p.mobile as "Mobile",
             case p.role when 'ADMIN' then 'Administrator' when 'CIRCLE_HEAD' then 'Circle Head' else 'Store User' end as "Role",
             case p.status when 'APPROVED' then 'Active' when 'REJECTED' then 'Rejected' else 'Pending Approval' end as "Status",
             st.code as "Store Code",
             (select string_agg(c.code, ', ' order by c.code) from public.circle_head_assignments a join public.circles c on c.id = a.circle_id where a.user_id = p.id) as "Circles",
             to_char(p.created_at at time zone 'Asia/Kolkata', 'YYYY-MM-DD') as "Registered On",
             nullif(concat_ws('; ',
               case when coalesce(btrim(p.employee_id), '') = '' then 'Employee ID missing' end,
               case when p.employee_id like '%@%' then 'Employee ID looks like an email' end,
               case when p.email is null or p.email not like '%@%.%' then 'Email looks incomplete' end,
               case when coalesce(btrim(p.mobile), '') = '' then 'Mobile missing' end), '') as "Data Flag"
        from public.profiles p
        left join public.user_store_assignments usa on usa.user_id = p.id
        left join public.stores st on st.id = usa.store_id
       where (public.is_admin() or p.id = auth.uid()
              or usa.store_id in (select store_id from sc)
              or exists (select 1 from public.circle_head_assignments a join public.stores s2 on s2.circle_id = a.circle_id where a.user_id = p.id and s2.id in (select store_id from sc)))
         and (p_store is null or usa.store_id = p_store)
         and (p_circle is null or st.circle_id = p_circle or exists (select 1 from public.circle_head_assignments a where a.user_id = p.id and a.circle_id = p_circle)))
    select jsonb_build_object('total', (select count(*) from q),
      'rows', coalesce((select jsonb_agg(to_jsonb(x)) from (select * from q order by "Role", "Full Name" offset v_off limit v_limit) x), '[]')) into v;
  end if;

  if p_export and v_off = 0 then
    perform public.log_event('REPORT_EXPORTED', p_store, p_cycle, null, null,
      jsonb_build_object('report', p_report, 'rows', (v->>'total')::int, 'circle_id', p_circle, 'include_matched', coalesce(p_include_matched, false)));
  end if;
  return v;
end $$;

create or replace function public.review_queue(p_cycle uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v jsonb;
begin
  if public.app_role() not in ('ADMIN','CIRCLE_HEAD','AM') then
    raise exception 'You do not have permission to perform this action.' using errcode = '42501'; end if;
  with latest as (
    select distinct on (s.store_id) s.id as session_id, s.store_id
      from public.audit_sessions s
     where s.audit_cycle_id = p_cycle and s.status = 'LOCKED'
       and s.store_id in (select store_id from public._scope())
     order by s.store_id, s.version desc
  ), rows_g as (
    select l.store_id, l.session_id, r.item_code, coalesce(r.inventory_status, '') as ist,
           coalesce(r.item_quality, '') as iq, coalesce(r.item_sno, '') as sno, r.short_qty
      from latest l join public.reconciliation_results r on r.session_id = l.session_id
     where r.result = 'SHORT' and not (coalesce(r.inventory_status, '') ilike '%transit%')
  ), ent as (
    select g.store_id, rr.category_id,
           least(coalesce(rr.qty, g.short_qty), g.short_qty) as eff_qty,
           case when rr.status = 'REVIEWED' then least(coalesce(rr.accepted_qty, 0), g.short_qty) else 0 end as acc_qty,
           rr.status
      from rows_g g
      join public.result_remarks rr on rr.store_id = g.store_id and rr.audit_cycle_id = p_cycle
       and rr.item_code = g.item_code and rr.inventory_status = g.ist and rr.item_quality = g.iq and rr.item_sno = g.sno
  ), per_store as (
    select l.store_id, l.session_id,
           (select coalesce(sum(short_qty), 0) from rows_g g where g.store_id = l.store_id) as reported,
           (select coalesce(sum(eff_qty), 0) from ent e where e.store_id = l.store_id) as claimed,
           (select coalesce(sum(acc_qty), 0) from ent e where e.store_id = l.store_id) as accepted,
           (select count(*)::int from ent e where e.store_id = l.store_id and e.status = 'PENDING') as pending_n,
           (select count(*)::int from ent e where e.store_id = l.store_id) as entries_n
      from latest l
  ), grp as (
    select e.store_id, e.category_id, coalesce(sum(e.eff_qty), 0) as claimed, coalesce(sum(e.acc_qty), 0) as accepted,
           count(*)::int as entries_n, count(*) filter (where e.status = 'PENDING')::int as pending_n
      from ent e group by e.store_id, e.category_id
  )
  select coalesce(jsonb_agg(x order by x->>'circle', x->>'code'), '[]'::jsonb) into v from (
    select jsonb_build_object(
      'session_id', p.session_id, 'store_id', p.store_id, 'code', st.code, 'name', st.name, 'circle', ci.code,
      'reported', p.reported, 'claimed', p.claimed, 'accepted', p.accepted,
      'revised', greatest(p.reported - p.accepted, 0), 'pending_entries', p.pending_n, 'entries', p.entries_n,
      'last_activity', coalesce((select max(rr.updated_at) from public.result_remarks rr where rr.store_id = p.store_id and rr.audit_cycle_id = p_cycle), (select s2.submitted_at from public.audit_sessions s2 where s2.id = p.session_id)),
      'groups', (select coalesce(jsonb_agg(jsonb_build_object('category_id', g.category_id, 'category', coalesce(cat.name, 'Free text only'),
                    'claimed', g.claimed, 'accepted', g.accepted, 'entries', g.entries_n, 'pending', g.pending_n)
                    order by cat.sort nulls last, coalesce(cat.name, 'Free text only')), '[]'::jsonb)
                   from grp g left join public.remark_categories cat on cat.id = g.category_id where g.store_id = p.store_id)
    ) as x
    from per_store p join public.stores st on st.id = p.store_id join public.circles ci on ci.id = st.circle_id
    where p.reported > 0 or p.entries_n > 0
  ) t;
  return jsonb_build_object('stores', coalesce(v, '[]'::jsonb));
end $$;

create or replace function public.review_entries(p_session uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_store uuid; v_cycle uuid; v_ls uuid; v jsonb;
begin
  if public.app_role() not in ('ADMIN','CIRCLE_HEAD','AM') then
    raise exception 'You do not have permission to perform this action.' using errcode = '42501'; end if;
  select store_id, audit_cycle_id into v_store, v_cycle from public.audit_sessions where id = p_session;
  if v_store is null then raise exception 'Session not found.' using errcode = 'P0002'; end if;
  if not public.can_see_store(v_store) then
    raise exception 'You do not have permission to perform this action.' using errcode = '42501'; end if;
  select id into v_ls from public.audit_sessions
   where audit_cycle_id = v_cycle and store_id = v_store and status = 'LOCKED' order by version desc limit 1;
  select coalesce(jsonb_agg(e order by e->>'category', e->>'item_code', e->>'item_sno'), '[]'::jsonb) into v from (
    select jsonb_build_object('id', rr.id, 'item_code', r.item_code, 'inventory_status', r.inventory_status, 'item_quality', r.item_quality,
      'item_sno', r.item_sno, 'is_serialized', r.is_serialized, 'short_qty', r.short_qty,
      'category_id', rr.category_id, 'category', cat.name, 'qty', least(coalesce(rr.qty, r.short_qty), r.short_qty),
      'reference', rr.reference, 'remark', rr.remark, 'status', rr.status, 'accepted_qty', rr.accepted_qty,
      'updated_at', rr.updated_at) as e
    from public.reconciliation_results r
    join public.result_remarks rr on rr.store_id = v_store and rr.audit_cycle_id = v_cycle
     and rr.item_code = r.item_code and rr.inventory_status = coalesce(r.inventory_status, '')
     and rr.item_quality = coalesce(r.item_quality, '') and rr.item_sno = coalesce(r.item_sno, '')
    left join public.remark_categories cat on cat.id = rr.category_id
    where r.session_id = v_ls and r.result = 'SHORT' and not (coalesce(r.inventory_status, '') ilike '%transit%')
  ) t;
  return jsonb_build_object('entries', coalesce(v, '[]'::jsonb));
end $$;

create or replace function public.review_remark_entry(p_remark uuid, p_accepted_qty numeric) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_store uuid; v_cycle uuid; v_ls uuid; v_cap numeric; v_acc numeric;
begin
  if public.app_role() not in ('ADMIN','CIRCLE_HEAD','AM') then
    raise exception 'You do not have permission to perform this action.' using errcode = '42501'; end if;
  select store_id, audit_cycle_id into v_store, v_cycle from public.result_remarks where id = p_remark;
  if v_store is null then raise exception 'Remark not found.' using errcode = 'P0002'; end if;
  if not public.can_see_store(v_store) then
    raise exception 'You do not have permission to perform this action.' using errcode = '42501'; end if;
  select id into v_ls from public.audit_sessions
   where audit_cycle_id = v_cycle and store_id = v_store and status = 'LOCKED' order by version desc limit 1;
  select least(coalesce(rr.qty, r.short_qty), r.short_qty) into v_cap
    from public.result_remarks rr
    join public.reconciliation_results r on r.session_id = v_ls and r.result = 'SHORT'
     and rr.item_code = r.item_code and rr.inventory_status = coalesce(r.inventory_status, '')
     and rr.item_quality = coalesce(r.item_quality, '') and rr.item_sno = coalesce(r.item_sno, '')
   where rr.id = p_remark and not (coalesce(r.inventory_status, '') ilike '%transit%');
  if v_cap is null then raise exception 'This remark no longer matches a short item.' using errcode = 'P0001'; end if;
  v_acc := greatest(0, least(coalesce(p_accepted_qty, 0), v_cap));
  update public.result_remarks set accepted_qty = v_acc, status = 'REVIEWED',
    reviewed_by = auth.uid(), reviewed_at = now() where id = p_remark;
  perform public.log_event('SHORTAGE_REVIEWED', v_store, v_cycle, v_ls, p_remark,
    jsonb_build_object('accepted_qty', v_acc));
  return jsonb_build_object('accepted', v_acc);
end $$;

create or replace function public.review_remark_group(p_session uuid, p_category uuid, p_accepted_total numeric) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_store uuid; v_cycle uuid; v_ls uuid; e record;
  v_rem numeric := greatest(coalesce(p_accepted_total, 0), 0); v_given numeric := 0; v_give numeric;
begin
  if public.app_role() not in ('ADMIN','CIRCLE_HEAD','AM') then
    raise exception 'You do not have permission to perform this action.' using errcode = '42501'; end if;
  select store_id, audit_cycle_id into v_store, v_cycle from public.audit_sessions where id = p_session;
  if v_store is null then raise exception 'Session not found.' using errcode = 'P0002'; end if;
  if not public.can_see_store(v_store) then
    raise exception 'You do not have permission to perform this action.' using errcode = '42501'; end if;
  select id into v_ls from public.audit_sessions
   where audit_cycle_id = v_cycle and store_id = v_store and status = 'LOCKED' order by version desc limit 1;
  if v_ls is null then raise exception 'No submitted audit for this store in this cycle.' using errcode = 'P0001'; end if;
  for e in
    select rr.id, least(coalesce(rr.qty, r.short_qty), r.short_qty) as cap
      from public.reconciliation_results r
      join public.result_remarks rr on rr.store_id = v_store and rr.audit_cycle_id = v_cycle
       and rr.item_code = r.item_code and rr.inventory_status = coalesce(r.inventory_status, '')
       and rr.item_quality = coalesce(r.item_quality, '') and rr.item_sno = coalesce(r.item_sno, '')
     where r.session_id = v_ls and r.result = 'SHORT' and not (coalesce(r.inventory_status, '') ilike '%transit%')
       and rr.category_id is not distinct from p_category
     order by rr.updated_at, rr.id
  loop
    v_give := least(e.cap, v_rem);
    update public.result_remarks set accepted_qty = v_give, status = 'REVIEWED',
      reviewed_by = auth.uid(), reviewed_at = now() where id = e.id;
    v_rem := v_rem - v_give; v_given := v_given + v_give;
  end loop;
  perform public.log_event('SHORTAGE_REVIEWED', v_store, v_cycle, v_ls, null,
    jsonb_build_object('category_id', p_category, 'accepted_total', v_given));
  return jsonb_build_object('accepted', v_given);
end $$;

create or replace function public.dash_shortage_breakdown(p_cycle uuid, p_circles text[] default null)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v jsonb;
begin
  if public.app_role() not in ('ADMIN','CIRCLE_HEAD','AM') then
    raise exception 'You do not have permission to perform this action.' using errcode = '42501';
  end if;
  with latest as (
    select distinct on (s.store_id) s.id, s.status
      from public.audit_sessions s
     where s.audit_cycle_id = p_cycle
       and s.status in ('IN_PROGRESS','LOCKED')
       and s.store_id in (select store_id from public._scope())
       and (p_circles is null or exists (
             select 1 from public.stores st
               join public.circles c on c.id = st.circle_id
              where st.id = s.store_id and c.code = any(p_circles)))
     order by s.store_id, s.version desc
  ), base as (
    select r.* from public.reconciliation_results r
      join latest l on l.id = r.session_id and l.status = 'LOCKED'
  ), expl as (
    select coalesce(sum(least(rr.accepted_qty, b.short_qty)) filter (where coalesce(b.is_serialized, false)), 0) as e_ser,
           coalesce(sum(least(rr.accepted_qty, b.short_qty)) filter (where not coalesce(b.is_serialized, false)), 0) as e_non
      from base b
      join public.result_remarks rr on rr.store_id = b.store_id and rr.audit_cycle_id = b.audit_cycle_id
       and rr.item_code = b.item_code and rr.inventory_status = coalesce(b.inventory_status, '')
       and rr.item_quality = coalesce(b.item_quality, '') and rr.item_sno = coalesce(b.item_sno, '')
     where b.result = 'SHORT' and not (coalesce(b.inventory_status, '') ilike '%transit%')
       and rr.status = 'REVIEWED' and coalesce(rr.accepted_qty, 0) > 0
  ), agg as (
    select coalesce(sum(short_qty) filter (where result = 'SHORT' and inventory_status ilike '%transit%'), 0) as t,
           coalesce(sum(short_qty) filter (where result = 'SHORT' and coalesce(is_serialized, false)
              and not (coalesce(inventory_status, '') ilike '%transit%')), 0) as ser,
           coalesce(sum(short_qty) filter (where result = 'SHORT' and not coalesce(is_serialized, false)
              and not (coalesce(inventory_status, '') ilike '%transit%')), 0) as non
      from base
  )
  select jsonb_build_object(
    'short_transit', agg.t, 'ser_short', agg.ser, 'non_short', agg.non,
    'short_explained', (select e_ser + e_non from expl),
    'ser_short_rev', agg.ser - (select e_ser from expl),
    'non_short_rev', agg.non - (select e_non from expl)
  ) into v from agg;
  return v;
end $$;

create or replace function public.shortage_remarks_rows(p_cycle uuid, p_circle uuid default null, p_store uuid default null,
                                                       p_offset int default 0, p_limit int default 1000, p_export boolean default false)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v jsonb; v_limit int := least(greatest(coalesce(p_limit, 1000), 1), 5000); v_off int := greatest(coalesce(p_offset, 0), 0);
begin
  if public.app_role() not in ('ADMIN','CIRCLE_HEAD','AM') then raise exception 'You do not have permission to perform this action.' using errcode = '42501'; end if;
  if p_store is not null and not public.can_manage_store(p_store) then raise exception 'You do not have permission to perform this action.' using errcode = '42501'; end if;

  with sc as (select s.id from public._scope() x join public.stores s on s.id = x.store_id where (p_circle is null or s.circle_id = p_circle) and (p_store is null or s.id = p_store)),
  ses as (select distinct on (x.store_id) x.* from public.audit_sessions x join sc on sc.id = x.store_id where x.audit_cycle_id = p_cycle and x.status = 'LOCKED' order by x.store_id, x.version desc),
  q as (
    select cy.name as "Audit Cycle", c.code as "Circle", st.code as "Store Code", st.name as "Store Name",
           r.item_code as "Item Code", r.item_description as "Item Description",
           case when r.is_serialized then 'Serialized' else 'Non-Serialized' end as "Type",
           case when r.is_serialized then r.item_sno else '—' end as "System Serial",
           r.short_qty as "Short Qty",
           case when rm.id is null then '—' else coalesce(cat.name, 'Free text only') end as "Remark Category",
           coalesce(rm.reference, '—') as "Reference",
           coalesce(rm.note, '—') as "Note",
           case when rm.id is null then null else least(coalesce(rm.qty, r.short_qty), r.short_qty) end as "Claimed Qty",
           rm.accepted as "Accepted Qty",
           case when rm.id is null then 'No Remark'
                when rm.status = 'PENDING' then 'Pending'
                when coalesce(rm.accepted, 0) = 0 then 'Not Accepted'
                when rm.accepted >= least(coalesce(rm.qty, r.short_qty), r.short_qty) then 'Accepted'
                else 'Partially Accepted' end as "Review Status",
           coalesce(rv.full_name, '—') as "Reviewed By",
           case rv.role::text when 'ADMIN' then 'Admin' when 'CIRCLE_HEAD' then 'Circle Head' else coalesce(rv.role::text, '—') end as "Reviewer Role",
           case when rm.reviewed_at is null then '—' else to_char(rm.reviewed_at at time zone 'Asia/Kolkata', 'YYYY-MM-DD') end as "Reviewed On",
           greatest(r.short_qty - case when rm.status = 'REVIEWED' then coalesce(rm.accepted, 0) else 0 end, 0) as "Revised Genuine Qty"
      from public.reconciliation_results r join ses on ses.id = r.session_id join public.stores st on st.id = r.store_id join public.circles c on c.id = st.circle_id
      join public.audit_cycles cy on cy.id = r.audit_cycle_id
      left join lateral (select rr.id, rr.category_id, rr.reference, rr.remark as note, rr.qty, rr.status, rr.accepted_qty as accepted, rr.reviewed_by, rr.reviewed_at
                           from public.result_remarks rr
                          where rr.store_id = r.store_id and rr.audit_cycle_id = r.audit_cycle_id and rr.item_code = r.item_code
                            and rr.inventory_status = coalesce(r.inventory_status, '') and rr.item_quality = coalesce(r.item_quality, '')
                            and rr.item_sno = coalesce(r.item_sno, '')) rm on true
      left join public.remark_categories cat on cat.id = rm.category_id
      left join public.profiles rv on rv.id = rm.reviewed_by
     where r.result = 'SHORT' and not (coalesce(r.inventory_status, '') ilike '%transit%'))
  select jsonb_build_object('total', (select count(*) from q),
    'rows', coalesce((select jsonb_agg(to_jsonb(x)) from (select * from q order by "Circle", "Store Code", "Item Code", "System Serial" offset v_off limit v_limit) x), '[]')) into v;

  if p_export and v_off = 0 then
    perform public.log_event('REPORT_EXPORTED', p_store, p_cycle, null, null,
      jsonb_build_object('report', 'shortage_remarks', 'rows', (v->>'total')::int, 'circle_id', p_circle));
  end if;
  return v;
end $$;

-- ---------- (M) grants ----------
revoke execute on function public._store_rank(timestamptz, timestamptz) from public, anon, authenticated;
revoke execute on function public.rank_my_store(timestamptz, timestamptz), public.rank_staff(timestamptz, timestamptz) from public, anon;
grant execute on function public.rank_my_store(timestamptz, timestamptz), public.rank_staff(timestamptz, timestamptz) to authenticated;
