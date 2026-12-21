// Hall of Fame page: season champions, podium and frozen final standings for
// every closed season (migration 49 tables). Visible to all roles; what each
// role sees extra: store user = own finish card + highlighted row, circle
// head / AM = My Circle filter, admin = CSV export + close-season pointer.
// Reads fail soft before migration 49 runs (empty state, no crash).
async function hofStandings(key) {
  try {
    const { data, error } = await sb.from('season_standings')
      .select('code,name,circle,pan_rank,circle_rank,points,oneshot,cleansweep,hattrick,preapproved,cycles_done,cycles_held,match_rate,level')
      .eq('season_key', key).order('pan_rank').order('points', { ascending: false }).limit(2000);
    if (error) throw error;
    return data || [];
  } catch (e) { return []; }
}

PAGES.halloffame = async el => {
  const closures = await rkClosures();
  if (!closures.length) {
    const cur = rkSeasons().find(s => s.live);
    el.innerHTML = `<div class="card startcard"><h2>🏆 Hall of Fame</h2>
      <p class="muted">No season has been closed yet — the first champion will be announced after the current season ends.</p>
      ${cur ? `<p class="muted"><b>${esc(cur.label)}</b> is in progress now. After its last cycle, remarks get a 3-day window, then the standings freeze and the winner takes a permanent place here.</p>` : ''}
      <p><a class="btn" href="#/ranking">See the live ranking</a></p></div>`;
    return;
  }

  const role = S.profile.role;
  const myCode = role === 'STORE_USER' && S.store ? S.store.code : null;
  const myCircles = (role === 'CIRCLE_HEAD' || role === 'AM') ? (S.circles || []).map(c => c.code).filter(Boolean) : [];
  let sel = closures[0].season_key;          // latest closed season
  let showAll = false, circleFilter = false;
  const champs = {};                          // season_key -> champion row (past champions list)
  for (const c of closures) champs[c.season_key] = await rkChampOf(c.season_key);

  const draw = async () => {
    const closure = closures.find(c => c.season_key === sel) || closures[0];
    const rows = await hofStandings(closure.season_key);
    const mine = myCode ? rows.find(r => r.code === myCode) : null;
    const visible = circleFilter && myCircles.length ? rows.filter(r => myCircles.includes(r.circle)) : rows;
    const shown = showAll || circleFilter ? visible : visible.slice(0, 10);

    const seasonSel = `<div class="hof-bar"><label class="hof-sel-l">Season
      <select id="hof-season">${closures.map(c => `<option value="${esc(c.season_key)}" ${c.season_key === sel ? 'selected' : ''}>${esc(c.label)} — closed ${fdate(c.closed_at)}</option>`).join('')}</select></label>
      ${myCircles.length ? `<button type="button" class="btn sm ${circleFilter ? 'yel' : ''}" id="hof-mycircle">My Circle (${esc(myCircles.join(', '))})</button>` : ''}
      ${role === 'ADMIN' ? `<button type="button" class="btn sm" id="hof-csv">Export CSV</button>` : ''}
    </div>`;

    const myCard = myCode ? (mine
      ? `<div class="hof-mine">🏪 Your store <b>${esc(mine.code)}</b> finished <b>#${mine.pan_rank} in India</b> with <b>${rkPts(mine.points)} points</b>${mine.oneshot ? ` · 🎯×${mine.oneshot}` : ''}${mine.cleansweep ? ` · 🧹×${mine.cleansweep}` : ''}${mine.hattrick ? ` · ⭐ Hat-Trick +${mine.hattrick}` : ''} · ${mine.cycles_done}/${mine.cycles_held} cycles · ${esc(mine.level || 'Unranked')}</div>`
      : `<div class="hof-mine">🏪 Your store <b>${esc(myCode)}</b> did not complete a cycle in ${esc(closure.label)}, so it has no frozen rank this season.</div>`) : '';

    const adminNote = role === 'ADMIN'
      ? `<div class="hof-admin">Season closing is done from the <a href="#/ranking">Ranking page</a> (Close Season panel) after the 3-day remark window. Closed seasons here are frozen forever.</div>` : '';

    const table = rows.length ? `<section class="card hof-table-card"><div class="hof-t">Final standings — ${esc(closure.label)} <span class="muted">(frozen ${fdate(closure.closed_at)})</span></div>
      <div class="rk-twrap"><table class="hof-table"><thead><tr>
        <th>Rank</th><th>Store</th><th>Circle</th><th>Points</th><th>🎯</th><th>🧹</th><th>⭐</th><th>Cycles</th><th>Match</th><th>Level</th>
      </tr></thead><tbody>
      ${shown.map(r => `<tr class="${myCode && r.code === myCode ? 'hof-row-mine' : ''} ${myCircles.includes(r.circle) ? 'hof-row-circle' : ''}">
        <td><b>#${r.pan_rank}</b></td><td><b>${esc(r.code)}</b>${r.name && r.name !== r.code ? `<div class="muted hof-name">${esc(r.name)}</div>` : ''}</td>
        <td>${esc(r.circle || '—')}</td><td><b>${rkPts(r.points)}</b></td>
        <td>${r.oneshot || 0}</td><td>${r.cleansweep || 0}</td><td>${r.hattrick ? '+' + r.hattrick : '—'}</td>
        <td>${r.cycles_done}/${r.cycles_held}</td><td>${r.match_rate == null ? '—' : rkPct2(r.match_rate)}</td>
        <td>${rkLvlChip(r.level)}</td></tr>`).join('')}
      </tbody></table></div>
      ${!circleFilter && visible.length > 10 ? `<button type="button" class="btn sm" id="hof-all">${showAll ? 'Show top 10' : `View all ${visible.length} stores`}</button>` : ''}
      ${circleFilter ? `<div class="muted hof-note">Showing your circle stores with their original India ranks.</div>` : ''}
    </section>` : `<div class="card startcard"><p class="muted">No frozen standings found for this season.</p></div>`;

    const past = `<section class="card rk-hall"><div class="rk-hall-t">🏛️ Past Champions</div>
      ${closures.map(c => { const ch = champs[c.season_key]; return ch ? `<button type="button" class="rk-hall-row hof-past ${c.season_key === sel ? 'on' : ''}" data-season="${esc(c.season_key)}">
        <span class="rk-hall-season">${esc(c.label)}</span>
        <span class="rk-hall-champ">🏆 <b>${esc(ch.code)}</b>${ch.circle ? ` (${esc(ch.circle)})` : ''}</span>
        <span class="rk-hall-pts">${rkPts(ch.points)} pts${ch.oneshot ? ` · 🎯×${ch.oneshot}` : ''}${ch.hattrick ? ` · ⭐ +${ch.hattrick}` : ''}</span>
        <span class="rk-hall-date">frozen ${fdate(c.closed_at)}</span></button>` : ''; }).join('')}
    </section>`;

    el.innerHTML = seasonSel + rkChampionHtml(closure, rows.slice(0, 3)) + myCard + adminNote + table + past;

    const selEl = el.querySelector('#hof-season');
    if (selEl) selEl.onchange = () => { sel = selEl.value; showAll = false; draw(); };
    const allBtn = el.querySelector('#hof-all');
    if (allBtn) allBtn.onclick = () => { showAll = !showAll; draw(); };
    const mcBtn = el.querySelector('#hof-mycircle');
    if (mcBtn) mcBtn.onclick = () => { circleFilter = !circleFilter; draw(); };
    el.querySelectorAll('.hof-past').forEach(b => b.onclick = () => { sel = b.dataset.season; showAll = false; draw(); window.scrollTo({ top: 0, behavior: 'smooth' }); });
    const csvBtn = el.querySelector('#hof-csv');
    if (csvBtn) csvBtn.onclick = () => {
      const head = ['India Rank', 'Circle Rank', 'Store Code', 'Store Name', 'Circle', 'Points', 'One-Shot', 'Clean Sweep', 'Hat-Trick', 'Pre-approved', 'Cycles Done', 'Cycles Held', 'Match Rate %', 'Level'];
      const q = v => '"' + String(v == null ? '' : v).replace(/"/g, '""') + '"';
      const csv = [head.join(',')].concat(rows.map(r => [r.pan_rank, r.circle_rank, r.code, r.name, r.circle, r.points, r.oneshot, r.cleansweep, r.hattrick, r.preapproved, r.cycles_done, r.cycles_held, r.match_rate, r.level].map(q).join(','))).join('\n');
      const a = document.createElement('a');
      a.href = URL.createObjectURL(new Blob([csv], { type: 'text/csv' }));
      a.download = `HallOfFame_${closure.season_key}_final_standings.csv`;
      a.click(); URL.revokeObjectURL(a.href);
      toast('Frozen standings downloaded.', 'ok');
    };
  };
  await draw();
};
