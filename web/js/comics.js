// Comics: catalog search, the reader (scroll / page / spread) and its chapter
// controls. Split out of media.js; shares its globals (comicPageSlots,
// comicGeneration, cxWatch, cxPages) and loads right after it.
// ── Comics: search → reader ──
// Pages come from /api/comics/page?i=N, which takes the token in the query
// because <img> cannot send an Authorization header (same as /poster).
function renderComicSources(d){
  const picker = $('cx-source'); if (!picker) return;
  const rows = d.sources || [{id:'all',name:'All sources'}];
  const markup = rows.map(r => `<option value="${esc(r.id)}">${esc(r.name)}</option>`).join('');
  if (picker.innerHTML !== markup) picker.innerHTML = markup;
  picker.value = rows.some(r => r.id === d.source) ? d.source : 'all';
  picker.hidden = rows.length === 1;
}
async function refreshComics(generation = comicSearchGeneration){
  const d = await api('/comics/results');
  if (generation !== comicSearchGeneration) return d;
  renderComicSources(d);
  renderComics(d.results || [], d.loading);
  $('cx-more').style.display = d.has_more ? '' : 'none';
  showComicCatalogStatus(d);
  return d;
}
function loadComics(){ pollComics(++comicSearchGeneration); loadComicShelf(); }

// ── Reading shelf: series read recently, what is new since the last read ──
// Same rules as services/comic_shelf.zig (caption, "N new"). `new`: chapters
// added since the series was last read; `unread`: listed after the last read.
function comicShelfCaption(item){
  if (item.finished && !(item.unread ?? item.new)) return 'Caught up';
  if (!item.last_title) return item.finished ? 'Read' : 'Reading';
  return `${item.finished ? 'Read' : 'On'} ${item.last_title}`;
}
let comicShelfGeneration = 0;
async function loadComicShelf(){
  const generation = ++comicShelfGeneration;
  let d;
  try { d = await api('/comics/shelf'); } catch { return; }
  if (generation === comicShelfGeneration) renderComicShelf(d.items || []);
}
function renderComicShelf(items){
  let shelf = $('cx-shelf');
  if (!shelf) {
    shelf = document.createElement('section');
    shelf.id = 'cx-shelf';
    shelf.className = 'cx-shelf';
    shelf.setAttribute('aria-label', 'Reading');
    $('cx-results').before(shelf);
  }
  shelf.hidden = items.length === 0;
  const html = items.length ? `<h3>Reading</h3><div class="cx-shelf-row">${items.map((item, i) => `
    <div class="card ${item.cover ? '' : 'poster-missing'}">
      ${item.cover ? `<img src="${esc(item.cover)}" alt="" loading="lazy" decoding="async">` : ''}
      ${item.new ? `<span class="cx-shelf-new">${esc(`${item.new} new`)}</span>` : ''}
      <div class="jf-card-actions"><button class="play" data-shelf-open="${i}" aria-label="Continue ${esc(item.title)}">Continue</button></div>
      <div class="cap" title="${esc(item.title)}">${esc(item.title || item.last_title)}</div>
      <div class="cx-shelf-meta"><span${item.new && item.finished ? ' class="cx-shelf-fresh"' : ''}>${esc(comicShelfCaption(item))}</span>
        <button class="more" data-shelf-hide="${i}" aria-label="Remove ${esc(item.title)} from Reading">Remove</button></div>
    </div>`).join('')}</div>` : '';
  if (shelf.dataset.signature === html) return;
  shelf.dataset.signature = html;
  shelf.innerHTML = html;
  shelf.querySelectorAll('[data-shelf-open]').forEach(button => {
    const item = items[Number(button.dataset.shelfOpen)];
    button.onclick = () => openComic(item.continue_url, false, item.title, item.cover);
  });
  shelf.querySelectorAll('[data-shelf-hide]').forEach(button => {
    const item = items[Number(button.dataset.shelfHide)];
    button.onclick = async () => {
      try { await api('/comics/shelf/hide?url=' + encodeURIComponent(item.url)); } catch {}
      loadComicShelf();
    };
  });
}
async function runComics(force = false){
  const q = $('cx-q').value.trim();
  const source = $('cx-source')?.value || 'all';
  if (!q && source === 'all' && force !== true) return;
  const generation = ++comicSearchGeneration;
  clearInterval(cxWatch);
  $('cx-hint').textContent = 'Searching…';
  renderComics([], true);
  try {
    await api('/comics/search?q=' + encodeURIComponent(q) + '&source=' + encodeURIComponent(source));
    if (generation === comicSearchGeneration) pollComics(generation);
  } catch { if (generation === comicSearchGeneration) failBrowse('cx-results', 'cx-hint', 'Could not search comics. Try again.'); }
}
function pollComics(generation){
  clearInterval(cxWatch);
  let ticks = 0;
  cxWatch = settledInterval(async () => {
    try {
      const d = await refreshComics(generation);
      if (generation !== comicSearchGeneration) return;
      if (!d.loading || ++ticks > BROWSE_POLL_LIMIT) {
        clearInterval(cxWatch);
        if (d.loading) failBrowse('cx-results', 'cx-hint', 'Still loading. Search again to retry.');
      }
    } catch { if (generation === comicSearchGeneration) { clearInterval(cxWatch); $('cx-hint').textContent = 'Could not load comics. Try again.'; } }
  }, BROWSE_POLL_MS, true);
}
function renderComics(rows, loading = false){
  setBrowseBusy('cx-results', loading);
  const html = rows.map((r, i) => `
    <div class="card ${r.cover ? '' : 'poster-missing'}">
      ${r.cover ? `<img src="${esc(r.cover)}" alt="" loading="lazy" decoding="async">` : ''}
      <div class="jf-card-actions">
        <button class="comic-details" data-details="${i}" aria-label="Details">${mediaIcon('info')}</button>
        <button class="play" data-cx="${encodeURIComponent(r.url)}" data-row="${i}" aria-label="Read ${esc(r.title)}">Read</button>
      </div>
      <div class="cap" title="${esc(r.title)}">${esc(r.title)}</div>
    </div>`).join('') || (loading ? browseLoadingHtml('poster') : '<div class="empty">No comics found. Try another title or source.</div>');
  if (html === lastHtml.comics) return;
  lastHtml.comics = html;
  $('cx-results').innerHTML = html;
  $('cx-results').querySelectorAll('button[data-cx]').forEach(b => {
    // A series read before continues where the reading stopped.
    b.onclick = () => openComic(decodeURIComponent(b.dataset.cx), true, rows[Number(b.dataset.row)]?.title || '', rows[Number(b.dataset.row)]?.cover || '');
  });
  $('cx-results').querySelectorAll('.comic-details').forEach(button => {
    const comic = rows[Number(button.dataset.details)] || {};
    button.onclick = () => openSourceDetails('Comic', {
      ...comic, name:comic.title, type:'Comic', artUrl:comic.cover || '', url:comic.url,
    }, button);
  });
}
function renderComicChapters(d){
  let controls = $('cx-chapter-controls');
  if (!controls) {
    controls = document.createElement('div');
    controls.id = 'cx-chapter-controls';
    controls.className = 'm';
    $('cx-pages').before(controls);
  }
  const chapters = d.chapters || [];
  const series = d.series;
  const stats = series && series.chapters ? `<span class="cx-series-stats">${comicSeriesStats(series)}</span>` : '';
  const html = `${d.prev_url ? '<button class="more" data-comic-prev>Previous chapter</button>' : ''}
    ${chapters.length ? `<label>Chapter <select data-comic-chapter aria-label="Choose chapter">${chapters.map(row => `<option value="${esc(row.url)}"${row.selected ? ' selected' : ''}>${esc(comicChapterLabel(row))}</option>`).join('')}</select></label>` : ''}
    ${d.next_url ? '<button class="more" data-comic-next>Next chapter</button>' : ''}${stats}
    ${series && series.chapters ? '<button class="more" data-comic-about aria-expanded="false">About this series</button>' : ''}`;
  if (controls.dataset.signature === html) return;
  controls.dataset.signature = html;
  controls.innerHTML = html;
  const previous = controls.querySelector('[data-comic-prev]');
  const next = controls.querySelector('[data-comic-next]');
  const select = controls.querySelector('[data-comic-chapter]');
  if (previous) previous.onclick = () => openComic(d.prev_url);
  if (next) next.onclick = () => openComic(d.next_url);
  if (select) select.onchange = () => openComic(select.value);
  const about = controls.querySelector('[data-comic-about]');
  if (about) about.onclick = () => toggleComicAbout(about);
}

// "About this series" (AniList, or ComicVine with a key), as the desktop drawer's.
async function toggleComicAbout(button){
  let panel = $('cx-about');
  if (panel && !panel.hidden) { panel.hidden = true; button.setAttribute('aria-expanded', 'false'); return; }
  if (!panel) {
    panel = document.createElement('section');
    panel.id = 'cx-about';
    panel.className = 'cx-about';
    panel.setAttribute('aria-label', 'About this series');
    $('cx-pages').before(panel);
  }
  panel.hidden = false;
  button.setAttribute('aria-expanded', 'true');
  const generation = comicGeneration;
  panel.textContent = 'Looking up this series…';
  for (let tries = 0; tries < 20; tries++) {
    let d;
    try { d = await api('/comics/info'); } catch { break; }
    if (generation !== comicGeneration) return;
    if (d.status === 'loading') { await new Promise(r => setTimeout(r, 700)); continue; }
    renderComicAbout(panel, d);
    return;
  }
  panel.textContent = 'Could not look up this series. Try again later.';
}
function renderComicAbout(panel, d){
  if (d.status !== 'found') { panel.textContent = 'No series by this name was found.'; return; }
  const meta = [d.series_status, d.year, d.chapters ? `${d.chapters} ${d.unit || 'chapters'}` : '', d.publisher, d.score ? `${d.score}% on ${d.provider || 'AniList'}` : ''].filter(Boolean).join(' · ');
  const row = (heading, rows, kind) => rows && rows.length ? `<h4>${esc(heading)}</h4><div class="cx-about-row">${rows.map((r, i) =>
    `<button class="more" data-about-${kind}="${i}">${esc(`${kind === 'related' ? `${r.relation}${r.anime ? ' (anime)' : ''}: ` : ''}${r.title}${kind !== 'related' && r.anime ? ' (anime)' : ''}`)}</button>`).join('')}</div>` : '';
  panel.innerHTML = `<h3>${esc(d.title)}</h3>${meta ? `<p class="cx-about-meta">${esc(meta)}</p>` : ''}
    ${d.genres ? `<p class="cx-about-meta">${esc(d.genres)}</p>` : ''}${d.coverage ? `<p class="cx-end-gap">${esc(d.coverage)}</p>` : ''}
    ${d.synopsis ? `<p class="cx-about-synopsis">${esc(d.synopsis)}</p>` : ''}
    ${row('Also known as', d.aliases, 'aliases')}${row('Related', d.related, 'related')}${row('Readers also like', d.recommended, 'recommended')}`;
  const pick = r => {
    if (r.anime) { closeComic(); openPage('search'); $('q').value = r.title; runSearch(); return; }
    closeComic(); $('cx-q').value = r.title; if ($('cx-source')) $('cx-source').value = 'all'; runComics(true);
  };
  panel.querySelectorAll('[data-about-related]').forEach(b => { b.onclick = () => pick(d.related[Number(b.dataset.aboutRelated)]); });
  panel.querySelectorAll('[data-about-recommended]').forEach(b => { b.onclick = () => pick(d.recommended[Number(b.dataset.aboutRecommended)]); });
  panel.querySelectorAll('[data-about-aliases]').forEach(b => { b.onclick = () => pick(d.aliases[Number(b.dataset.aboutAliases)]); });
}

// Same marks as the desktop drawer: "Ch. 6 · Read", "Ch. 7 · 12/40".
function comicChapterLabel(row){
  if (row.read === 'finished') return `${row.title} · Read`;
  if (row.read === 'started' && row.page_count > 0) return `${row.title} · ${Math.min(row.page + 1, row.page_count)}/${row.page_count}`;
  return row.title;
}
function comicSeriesStats(s){
  const place = s.position ? `Chapter ${s.position} of ${s.chapters}` : `${s.chapters} chapters`;
  return esc(`${place} · ${s.read} read${s.missing ? ` · ${s.missing} missing` : ''}`);
}
// The end of the pages: what comes next, chapters this source skips, the way on.
function renderComicEnd(d){
  let end = $('cx-end');
  if (!end) {
    end = document.createElement('section');
    end.id = 'cx-end';
    end.className = 'cx-end';
    end.setAttribute('aria-label', 'End of chapter');
    $('cx-pages').after(end);
  }
  const s = d.series;
  if (!d.pages || d.loading) { end.hidden = true; return; }
  const gap = s && s.gap_from ? (s.gap_from === s.gap_to ? `Chapter ${s.gap_from} is not on this source.` : `Chapters ${s.gap_from}–${s.gap_to} are not on this source.`) : '';
  const next = s && s.next_title ? `Next: ${s.next_title}` : (s ? "You're caught up: this is the newest chapter on this source." : '');
  const html = `<h3>${esc(s && s.chapter_title ? `End of ${s.chapter_title}` : 'End of this issue')}</h3>
    ${next ? `<p>${esc(next)}</p>` : ''}${gap ? `<p class="cx-end-gap">${esc(gap)}</p>` : ''}
    ${s && s.chapters ? `<p class="cx-series-stats">${comicSeriesStats(s)}</p>` : ''}
    <div class="cx-end-actions">${d.next_url ? `<button class="play" data-comic-end-next>${s ? 'Read next chapter' : 'Next issue'}</button>` : ''}
    ${s && s.find_chapter ? `<button class="more" data-comic-end-find>${esc(s.gap_from ? `Find Ch. ${s.find_chapter} on other sources` : 'Find newer chapters on other sources')}</button>` : ''}
    <button class="more" data-comic-end-close>Back to comics</button></div>`;
  end.hidden = false;
  if (end.dataset.signature === html) return;
  end.dataset.signature = html;
  end.innerHTML = html;
  const nextButton = end.querySelector('[data-comic-end-next]');
  if (nextButton) nextButton.onclick = () => openComic(d.next_url);
  end.querySelector('[data-comic-end-close]').onclick = () => closeComic();
  const find = end.querySelector('[data-comic-end-find]');
  if (find) find.onclick = () => findComicElsewhere(s.find_chapter);
}

// Search every source for the series being read (a chapter this one skips,
// newer chapters, or after a load failed). The host runs the search and
// opens the chosen series at `chapter`; here the reader gives way to results.
async function findComicElsewhere(chapter){
  let d;
  try { d = await api('/comics/find' + (chapter ? '?chapter=' + encodeURIComponent(chapter) : '')); }
  catch { $('cx-progress').textContent = 'Could not search other sources. Try again.'; return; }
  ++comicGeneration;
  clearInterval(cxPages);
  $('cx-pages').innerHTML = '';
  comicPageSlots.clear(); comicSeen.disconnect();
  $('cx-reader').style.display = 'none';
  $('cx-results').style.display = '';
  if ($('cx-shelf')) $('cx-shelf').style.display = '';
  $('cx-q').value = d.query || '';
  if ($('cx-source')) $('cx-source').value = 'all';
  renderComics([], true);
  $('cx-hint').textContent = d.chapter ? `Choose a source to read Ch. ${d.chapter}: ${d.query}` : `Choose a source for ${d.query}`;
  pollComics(++comicSearchGeneration);
}

async function openComic(url, resume = false, title = '', cover = ''){
  const generation = ++comicGeneration;
  clearInterval(cxPages);
  $('cx-pages').innerHTML = '';
  if ($('cx-end')) { $('cx-end').hidden = true; delete $('cx-end').dataset.signature; }
  if ($('cx-about')) $('cx-about').hidden = true;
  comicPageSlots.clear(); comicSeen.disconnect();
  comicView.synced = false;
  if ($('cx-chapter-controls')) { $('cx-chapter-controls').innerHTML = ''; delete $('cx-chapter-controls').dataset.signature; }
  try { await api('/comics/load?url=' + encodeURIComponent(url) + (resume ? '&continue=1' : '') + (title ? '&title=' + encodeURIComponent(title) : '') + (title && cover ? '&cover=' + encodeURIComponent(cover) : '')); }
  catch { if (generation === comicGeneration) $('cx-progress').textContent = 'Could not open comic. Try again.'; return; }
  if (generation !== comicGeneration) return;
  $('cx-results').style.display = 'none';
  if ($('cx-shelf')) $('cx-shelf').style.display = 'none';
  $('cx-more').style.display = 'none';
  $('cx-reader').style.display = '';
  $('cx-progress').innerHTML = '<span class="spin"></span> Loading pages…';
  clearInterval(cxPages);
  let ticks = 0;
  cxPages = settledInterval(async () => {
    ticks++;
    try {
      const d = await api('/comics');
      if (generation !== comicGeneration) return;
      if (showComicLoadFailure(d)) return clearInterval(cxPages);
      $('cx-progress').textContent = d.loading ? 'Loading chapter…' : d.pages
        ? `${d.title || 'Reading'} — ${d.downloaded}/${d.pages} pages`
        : 'Loading…';
      if (!d.loading) { renderComicChapters(d); renderComicEnd(d); }
      // Open on the page the desktop reader resumed to (server-side resume key).
      if (!d.loading && d.pages && !comicView.synced) { comicView.page = comicReported = Math.max(0, Number(d.current) || 0); comicView.url = d.url; comicView.jump = comicView.page > 0; comicView.synced = true; }
      if (d.pages && !d.loading) {
        // Preserve already loaded image nodes while later pages arrive.
        const pages = $('cx-pages');
        const count = Math.max(0, Math.min(400, Number(d.pages) || 0));
        for (let i = 0; i < count; i++) {
          if (comicPageSlots.has(i)) continue;
          const slot = document.createElement('div');
          slot.className = 'cx-page-slot cx-page-pending';
          slot.textContent = `Page ${i + 1} — waiting for download…`;
          slot.dataset.page = i;
          pages.appendChild(slot);
          comicPageSlots.set(i, slot); comicSeen.observe(slot);
        }
        applyComicView();
        if (comicView.jump && comicPageSlots.has(comicView.page)) { comicView.jump = false; comicPageSlots.get(comicView.page).scrollIntoView({block:'start'}); }
        const ready = d.ready_pages || Array.from({length:d.downloaded}, (_, i) => i);
        for (const i of ready) {
          const slot = comicPageSlots.get(i);
          if (!slot || slot.dataset.loaded) continue;
          slot.dataset.loaded = 'true';
          const image = document.createElement('img');
          image.className = 'cx-page';
          image.dataset.page = i;
          image.loading = 'lazy';
          image.alt = `Page ${i + 1}`;
          const pageURL = `${BASE}/api/comics/page?i=${i}&reader=${generation}`;
          let attempts = 0;
          image.onerror = () => {
            if (generation !== comicGeneration) return;
            image.alt = `Page ${i + 1} could not load — click to retry`;
            image.classList.add('cx-page-error');
            image.setAttribute('role', 'button');
            image.setAttribute('tabindex', '0');
            image.setAttribute('aria-label', `Retry page ${i + 1}`);
            image.onkeydown = event => {
              if (event.key === 'Enter' || event.key === ' ') { event.preventDefault(); image.onclick(); }
            };
            image.onclick = () => {
              if (generation !== comicGeneration) return;
              image.src = `${pageURL}&retry=${++attempts}`;
            };
          };
          image.onload = () => {
            image.alt = `Page ${i + 1}`;
            image.classList.remove('cx-page-error');
            slot.classList.remove('cx-page-pending');
            image.removeAttribute('role');
            image.removeAttribute('tabindex');
            image.removeAttribute('aria-label');
            image.onkeydown = null;
            image.onclick = null;
          };
          image.src = pageURL;
          slot.textContent = '';
          slot.appendChild(image);
        }
      }
      if ((d.pages && !d.loading && d.downloaded >= d.pages) || (!d.loading && !d.pages) || ticks > 90) {
        clearInterval(cxPages);
        if (!d.pages) $('cx-progress').textContent = 'No readable pages found. Try another source or issue.';
        else if (d.downloaded < d.pages) {
          for (const [i, slot] of comicPageSlots) {
            if (!slot.dataset.loaded) slot.textContent = `Page ${i + 1} could not download. Reopen this chapter to retry.`;
          }
          $('cx-progress').textContent = `${d.title || 'Reading'} — ${d.downloaded}/${d.pages} pages loaded. Some pages could not load; try reopening this chapter.`;
        }
      }
    } catch {
      if (generation !== comicGeneration) return;
      $('cx-progress').textContent = 'Connection interrupted. Retrying…';
      if (ticks > 90) {
        clearInterval(cxPages);
        $('cx-progress').textContent = 'Could not load the chapter. Reopen it to retry.';
      }
    }
  }, 1200);
}
// Reader layout: same rules as services/reader_pure.zig (cover alone, then
// pairs; RTL puts the later page left and the left arrow turns forward).
// tests/features/test_reader_quality.py checks parity with the Zig tests.
const comicView = {mode:'scroll', rtl:false, zoom:1, page:0, synced:false};
const COMIC_ZOOM_MIN = 0.5, COMIC_ZOOM_MAX = 4, COMIC_ZOOM_STEP = 1.25;
function comicSpreadAt(page, count){
  if (count <= 0) return [0, null];
  const p = Math.min(Math.max(0, page), count - 1), first = p === 0 ? 0 : (p % 2 === 1 ? p : p - 1);
  return [first, first > 0 && first + 1 < count ? first + 1 : null];
}
const comicDisplayOrder = ([first, second], rtl) => second === null ? [first] : rtl ? [second, first] : [first, second];
function comicStep(mode, page, count, dir){
  if (count <= 0) return null;
  const p = Math.min(Math.max(0, page), count - 1);
  if (mode !== 'spread') return dir === 'next' ? (p + 1 < count ? p + 1 : null) : (p > 0 ? p - 1 : null);
  const [first, second] = comicSpreadAt(p, count), last = second === null ? first : second;
  if (dir === 'next') return last + 1 < count ? last + 1 : null;
  return first === 0 ? null : comicSpreadAt(first - 1, count)[0];
}
const comicKeyDirection = (key, rtl) => ({ArrowLeft:rtl ? 'next' : 'previous', ArrowRight:rtl ? 'previous' : 'next', j:'previous', k:'next'})[key] || null;
const comicClampZoom = z => Number.isFinite(z) ? Math.min(COMIC_ZOOM_MAX, Math.max(COMIC_ZOOM_MIN, z)) : 1;
function applyComicView(){
  const pages = $('cx-pages'), count = comicPageSlots.size, v = comicView;
  pages.classList.toggle('cx-paged', v.mode !== 'scroll');
  pages.classList.toggle('cx-spread', v.mode === 'spread');
  pages.style.setProperty('--cx-zoom', String(comicClampZoom(v.zoom)));
  const shown = v.mode === 'scroll' ? null : v.mode === 'spread' ? comicDisplayOrder(comicSpreadAt(v.page, count), v.rtl) : [Math.min(v.page, Math.max(0, count - 1))];
  for (const [i, slot] of comicPageSlots) {
    const at = shown ? shown.indexOf(i) : 0;
    slot.hidden = at < 0;
    slot.style.order = shown && at >= 0 ? String(at) : '';
  }
  $('cx-mode').value = v.mode;
  $('cx-rtl').setAttribute('aria-pressed', String(v.rtl));
  for (const [id, key] of [['cx-page-left', 'ArrowLeft'], ['cx-page-right', 'ArrowRight']]) {
    const dir = comicKeyDirection(key, v.rtl);
    $(id).textContent = dir === 'next' ? 'Next page' : 'Previous page';
    $(id).disabled = v.mode === 'scroll' || comicStep(v.mode, v.page, count, dir) === null;
  }
}
// Tell the host which page is being read (debounced); it saves the resume point.
let comicReportTimer = 0, comicReported = -1;
function reportComicPage(){
  clearTimeout(comicReportTimer);
  comicReportTimer = setTimeout(() => { if (!comicView.synced || comicView.page === comicReported) return; comicReported = comicView.page;
    api('/comics/progress?page=' + comicReported + '&url=' + encodeURIComponent(comicView.url || '')).catch(()=>{}); }, 600);
}
const comicSeen = typeof IntersectionObserver !== 'function' ? {observe(){}, disconnect(){}} : new IntersectionObserver(seen => { for (const e of seen) if (e.isIntersecting && comicView.mode === 'scroll' && comicView.synced) { comicView.page = Number(e.target.dataset.page) || 0; reportComicPage(); } }, {rootMargin:'-45% 0px -45% 0px'});
function turnComicPage(dir){
  const target = comicStep(comicView.mode, comicView.page, comicPageSlots.size, dir);
  if (target === null) return false;
  comicView.page = target;
  applyComicView(); reportComicPage();
  (comicView.mode === 'scroll' ? comicPageSlots.get(target) : $('cx-pages'))?.scrollIntoView({block:'start'});
  return true;
}
$('cx-mode').onchange = () => { comicView.mode = $('cx-mode').value; if (comicView.mode === 'spread') comicView.page = comicSpreadAt(comicView.page, comicPageSlots.size)[0]; applyComicView(); };
$('cx-rtl').onclick = () => { comicView.rtl = !comicView.rtl; applyComicView(); };
$('cx-zoom-in').onclick = () => { comicView.zoom = comicClampZoom(comicView.zoom * COMIC_ZOOM_STEP); applyComicView(); };
$('cx-zoom-out').onclick = () => { comicView.zoom = comicClampZoom(comicView.zoom / COMIC_ZOOM_STEP); applyComicView(); };
$('cx-page-left').onclick = () => turnComicPage(comicKeyDirection('ArrowLeft', comicView.rtl));
$('cx-page-right').onclick = () => turnComicPage(comicKeyDirection('ArrowRight', comicView.rtl));
document.addEventListener('keydown', event => {
  if ($('cx-reader').style.display === 'none' || event.ctrlKey || event.metaKey || event.altKey) return;
  if (event.target instanceof HTMLElement && event.target.closest('input,select,textarea,[contenteditable="true"]')) return;
  const dir = comicKeyDirection(event.key, comicView.rtl);
  if (dir && turnComicPage(dir)) event.preventDefault();
});

function closeComic(){
  ++comicGeneration;
  clearInterval(cxPages);
  api('/comics/close').catch(()=>{});
  $('cx-pages').innerHTML = '';
  comicPageSlots.clear(); comicSeen.disconnect();
  $('cx-reader').style.display = 'none';
  $('cx-results').style.display = '';
  if ($('cx-shelf')) $('cx-shelf').style.display = '';
  refreshComics().catch(()=>{});
  loadComicShelf();
}

// Controls: wired here, after media.js has defined onGo / wireInfiniteBrowse.
onGo('cx-go', 'cx-q', runComics);
$('cx-close').onclick = () => closeComic();
wireInfiniteBrowse('comics', 'cx-more', '/comics/more', refreshComics, () => comicSearchGeneration);
if ($('cx-source')) $('cx-source').onchange = () => { runComics(); };
