-- =====================================================================
-- 46_sn_prefix_map.sql | SN prefix -> item code pre-list for excess
-- capture at store level.
--
--   BEFORE: when a store user scanned a serial that was not in the
--   store's base stock, the app showed a free-text "Please enter Item
--   Code" box. Store teams typed anything (model numbers, certificate
--   text, random words) and submitted it, so Excess rows landed with
--   garbage item codes and no description or UOM.
--
--   AFTER: a pre-list of serial-number prefixes mapped to item codes
--   (with description and UOM taken from base data). The scan page
--   matches the scanned serial's prefix (longest match, case
--   insensitive):
--     * prefix maps to exactly ONE item code -> the serial is auto-
--       added as Excess, no typing, with a distinct excess beep.
--     * prefix maps to MORE THAN ONE item code -> a popup lists the
--       candidate item codes to select from (no typing).
--     * prefix matches NOTHING in the pre-list -> a popup shows the
--       searchable pre-list of item codes, plus a free-text fallback
--       to type the item code. Free-text typing exists ONLY here.
--   Admins manage the pre-list from the "SN Prefix Map" page under
--   Management, so new prefixes and item codes can be added later
--   without a code change.
--
--   Run AFTER migration 45. No enum change, so no split file is
--   needed. Safe to re-run (seed uses ON CONFLICT DO NOTHING).
-- =====================================================================

create table if not exists public.sn_prefix_map (
  id bigint generated always as identity primary key,
  prefix text not null,
  item_code text not null,
  item_description text,
  item_uom text,
  sn_count integer not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint sn_prefix_map_prefix_item_code_key unique (prefix, item_code)
);
create index if not exists sn_prefix_map_prefix_idx on public.sn_prefix_map (prefix);

alter table public.sn_prefix_map enable row level security;
drop policy if exists snpm_read on public.sn_prefix_map;
drop policy if exists snpm_admin on public.sn_prefix_map;
-- every signed-in user can read the map: store users need it while scanning.
create policy snpm_read on public.sn_prefix_map for select to authenticated using (true);
-- only admins can change the pre-list.
create policy snpm_admin on public.sn_prefix_map for all to authenticated using (public.is_admin()) with check (public.is_admin());
grant select, insert, update, delete on public.sn_prefix_map to authenticated;

-- Seed: the 28 prefixes from the PAN-India base data, as 32 rows.
-- A prefix with one row auto-adds as Excess; a prefix with several
-- rows shows a popup to select. sn_count is the supporting SN count
-- from base data (ordering / display only).
-- NOTE: B0HONTVD8 and B0HONTCI2 are two DIFFERENT item codes (endings
-- VD8 vs CI2) — do not merge them. B0HSTBYT6 has sn_count 0 because
-- no SN in the data starts with it; the row stays so the item code
-- appears in the pre-list.
insert into public.sn_prefix_map (prefix, item_code, item_description, item_uom, sn_count) values
  ('B0HSTBYT5', 'B0HSTBYT5', 'Iptv', 'Number', 12541),
  ('ANKODA', 'NKHCPELM6', 'Modem Outdoor', 'Number', 9667),
  ('GNXSD6', 'B0HONTZF5', 'Ont', 'Number', 6615),
  ('AZYAPB', 'B0HROUHC8', 'Wifi Router', 'Number', 5454),
  ('AZYODC', 'B0HCPEHY4', 'Modem Outdoor', 'Number', 3828),
  ('ANKAPA', 'NKHROULM7', 'Wifi Router', 'Number', 3771),
  ('B0HSTBKI8', 'B0HSTBKI8', 'Iptv', 'Number', 2102),
  ('AZYODD', 'B0HCPERQ8', 'Modem Outdoor', 'Number', 2108),
  ('B0HSTBTU8', 'B0HSTBTU8', 'Iptv', 'Number', 1743),
  ('ZYXE', 'CPE000451', 'Ont', 'Number', 1563),
  ('DSNW', 'CPE000438', 'Ont', 'Number', 2226),
  ('AZYODB', 'B0HCPEKY5', 'Modem Outdoor', 'Number', 786),
  ('GNXS', 'CPE000446', 'Ont', 'Number', 1996),
  ('NKOT', 'B0HONTEU7', 'Ont', 'Number', 5159),
  ('ANKODE', 'B0HCPERQ9', 'Modem Outdoor', 'Number', 411),
  ('AZYAPC', 'B0HROUHC8', 'Wifi Router', 'Number', 408),
  ('SVME', 'CPE000424', 'Dual Band WiFi Mesh - Sercomm - Model No. AME-4221SR', 'Number', 473),
  ('DPDP', 'CPE000437', 'Ont', 'Number', 429),
  ('ZTEG', 'CPE000440', 'Ont', 'Number', 1021),
  ('RLGM', 'CPE000439', 'Ont', 'Number', 94),
  ('SROT', 'CPE000423', 'Ont', 'Number', 449),
  ('SVOT', 'CPE000423', 'Ont', 'Number', 784),
  ('ZYOTBE', 'B0HONTVD8', 'Ont', 'Number', 35),
  ('ZYOT1D', 'B0HONTAX6', 'Ont', 'Number', 1),
  ('B0HSTBYT6', 'B0HSTBYT6', 'Iptv', 'Number', 0),
  ('ALCL', 'NOKFTH300', 'Ont', 'Number', 2195),
  ('ALCL', 'NKHONTPU8', 'Ont', 'Number', 424),
  ('ALCL', 'NOKFTH202', 'Ont', 'Number', 49),
  ('ZYOTDU', 'B0HONTCI2', 'Ont', 'Number', 30),
  ('ZYOTDU', 'B0HONTVD8', 'Ont', 'Number', 9),
  ('DIXGD', 'B0HONTRQ4', 'Ont', 'Number', 65),
  ('DIXGD', 'CPE000440', 'Ont', 'Number', 5)
on conflict (prefix, item_code) do nothing;
