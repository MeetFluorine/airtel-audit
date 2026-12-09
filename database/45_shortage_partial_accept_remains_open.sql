-- =====================================================================
-- 45_shortage_partial_accept_remains_open.sql | A partially accepted
-- shortage remark stays open for its remainder.
--
--   BEFORE: when a group was partially accepted, every entry in the
--   group was stamped REVIEWED — even the entries that received 0.
--   Those entries counted as rejected and vanished from the review
--   queue, so management could never accept them afterwards. The same
--   happened to a single entry accepted for only part of its qty: the
--   row closed and the remainder was lost. A few entries from earlier
--   audits were rejected this way without anyone deciding on them.
--
--   AFTER: an entry is OPEN while it still has quantity left to
--   decide — PENDING, or REVIEWED with 0 < accepted < claimed. Only
--   a fully accepted entry (accepted >= claimed) or an explicitly
--   rejected one (REVIEWED, accepted 0) is closed.
--     * review_remark_group: the accepted total is shared only across
--       still-open entries, and it ADDS to what each entry already
--       accepted (clamped to its claimed qty). Entries that receive
--       nothing in a partial accept are left untouched — they stay
--       open. Passing 0 still rejects the whole group (open entries
--       close, keeping whatever was already accepted).
--     * review_remark_entry: the qty passed is ADDITIONAL — it adds
--       to the already accepted amount (clamped to claimed). Passing
--       0 rejects only the remainder. The row is marked REVIEWED so
--       the accepted part counts at once; it stays open for the
--       remainder while accepted is below claimed.
--     * review_queue: pending counts now use the open definition, so
--       partially accepted entries keep showing in the queue.
--   Counting is unchanged: ranking, dashboard and the Shortage
--   Remarks report already count accepted_qty on REVIEWED rows, and a
--   partially accepted row is REVIEWED — so the accepted part counts
--   the moment it is accepted, and the remainder stays decidable.
--   ORDERING: run after 44 (it redefines functions 44 touched). If
--   44 is ever re-run after this file, re-run this file again.
-- Run once in the Supabase SQL editor (safe to re-run).
-- =====================================================================

-- ---------- (A) group review: share the accepted total across open entries only ----------
create or replace function public.review_remark_group(p_session uuid, p_category uuid, p_accepted_total numeric) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_store uuid; v_cycle uuid; v_ls uuid; e record;
  v_rem numeric := greatest(coalesce(p_accepted_total, 0), 0); v_given numeric := 0; v_give numeric; v_remain numeric;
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
  -- Still-open entries only: pending ones, plus already partially
  -- accepted ones (0 < accepted < claimed) whose remainder is undecided.
  -- Fully accepted and rejected entries are never touched again.
  -- p_accepted_total is the ADDITIONAL quantity to accept now, shared
  -- across the open entries in order, on top of what each already has.
  for e in
    select rr.id, least(coalesce(rr.qty, r.short_qty), r.short_qty) as cap,
           coalesce(rr.accepted_qty, 0) as already
      from public.reconciliation_results r
      join public.result_remarks rr on rr.store_id = v_store and rr.audit_cycle_id = v_cycle
       and rr.item_code = r.item_code and rr.inventory_status = coalesce(r.inventory_status, '')
       and rr.item_quality = coalesce(r.item_quality, '') and rr.item_sno = coalesce(r.item_sno, '')
     where r.session_id = v_ls and r.result = 'SHORT' and not (coalesce(r.inventory_status, '') ilike '%transit%')
       and rr.category_id is not distinct from p_category
       and (rr.status <> 'REVIEWED'
            or (coalesce(rr.accepted_qty, 0) > 0
                and coalesce(rr.accepted_qty, 0) < least(coalesce(rr.qty, r.short_qty), r.short_qty)))
     order by rr.updated_at, rr.id
  loop
    v_remain := greatest(e.cap - e.already, 0);
    v_give := least(v_remain, v_rem);
    -- Accepting some (or all) of this entry's remainder: add to what is
    -- already accepted and mark reviewed, so the accepted part counts.
    -- Rejecting the whole group (total 0): close every open entry,
    -- keeping whatever was already accepted. A partial accept that runs
    -- out of quantity leaves the rest untouched — they stay open.
    if v_give > 0 or coalesce(p_accepted_total, 0) = 0 then
      update public.result_remarks set accepted_qty = e.already + v_give, status = 'REVIEWED',
        reviewed_by = auth.uid(), reviewed_at = now() where id = e.id;
    end if;
    v_rem := v_rem - v_give; v_given := v_given + v_give;
  end loop;
  perform public.log_event('SHORTAGE_REVIEWED', v_store, v_cycle, v_ls, null,
    jsonb_build_object('category_id', p_category, 'accepted_total', v_given));
  return jsonb_build_object('accepted', v_given);
end $$;
revoke execute on function public.review_remark_group(uuid, uuid, numeric) from public, anon;
grant execute on function public.review_remark_group(uuid, uuid, numeric) to authenticated;

-- ---------- (B) single-entry review: the qty passed is additional, on top of what is already accepted ----------
create or replace function public.review_remark_entry(p_remark uuid, p_accepted_qty numeric) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_store uuid; v_cycle uuid; v_ls uuid; v_cap numeric; v_already numeric; v_new numeric;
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
  select coalesce(accepted_qty, 0) into v_already from public.result_remarks where id = p_remark;
  -- p_accepted_qty is the ADDITIONAL quantity to accept now. It adds to
  -- whatever is already accepted (clamped to the claimed qty). Passing 0
  -- rejects only the remainder: whatever was already accepted stays, the
  -- rest closes as not accepted. The row is marked REVIEWED so the
  -- accepted part counts at once; it stays open for the remainder while
  -- accepted is still below the claimed qty (see review_queue).
  v_new := least(v_already + greatest(coalesce(p_accepted_qty, 0), 0), v_cap);
  update public.result_remarks set accepted_qty = v_new, status = 'REVIEWED',
    reviewed_by = auth.uid(), reviewed_at = now() where id = p_remark;
  perform public.log_event('SHORTAGE_REVIEWED', v_store, v_cycle, v_ls, p_remark,
    jsonb_build_object('accepted_qty', v_new));
  return jsonb_build_object('accepted', v_new);
end $$;
revoke execute on function public.review_remark_entry(uuid, numeric) from public, anon;
grant execute on function public.review_remark_entry(uuid, numeric) to authenticated;

-- ---------- (C) review queue: pending now means "still has quantity left to decide" ----------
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
           (select count(*)::int from ent e where e.store_id = l.store_id
              and (e.status = 'PENDING' or (e.status = 'REVIEWED' and e.acc_qty > 0 and e.acc_qty < e.eff_qty))) as pending_n,
           (select count(*)::int from ent e where e.store_id = l.store_id) as entries_n
      from latest l
  ), grp as (
    select e.store_id, e.category_id, coalesce(sum(e.eff_qty), 0) as claimed, coalesce(sum(e.acc_qty), 0) as accepted,
           count(*)::int as entries_n,
           count(*) filter (where e.status = 'PENDING' or (e.status = 'REVIEWED' and e.acc_qty > 0 and e.acc_qty < e.eff_qty))::int as pending_n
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
revoke execute on function public.review_queue(uuid) from public, anon;
grant execute on function public.review_queue(uuid) to authenticated;
