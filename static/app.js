/* MangaDL v3 — Frontend */

const $ = s => document.querySelector(s);
const $$ = s => document.querySelectorAll(s);
let currentManga = null, sortAsc = true, chapterFilter = 'all', dlPoll = null;

// Nav
let _navHistory = ['search'];   // 导航历史栈
$$('.nav-btn').forEach(b => b.onclick = () => navigate(b.dataset.page));
function navigate(p, skipPush) {
    $$('.nav-btn').forEach(b => b.classList.toggle('active', b.dataset.page === p));
    $$('.page').forEach(pg => pg.classList.toggle('active', pg.id === `page-${p}`));
    if (p === 'favorites') loadFavorites();
    if (p === 'popular') loadPopular();
    if (p === 'latest') loadLatest();
    if (p === 'downloads') startPoll(); else stopPoll();
    if (p === 'history') loadReadingHistoryPage();
    if (p === 'settings') loadConfig();
    if (!skipPush) {
        _navHistory.push(p);
        history.pushState({ page: p }, '', '#' + p);
    }
}
// 鼠标侧键 / 浏览器后退
window.addEventListener('popstate', () => {
    _navHistory.pop();
    const prev = _navHistory[_navHistory.length - 1] || 'search';
    navigate(prev, true);
});
// 页面加载时恢复hash对应的页面
(function restoreFromHash() {
    const hash = location.hash.replace('#', '');
    const validPages = ['search', 'popular', 'latest', 'favorites', 'downloads', 'history', 'settings'];
    if (hash && validPages.includes(hash)) {
        _navHistory = [hash];
        navigate(hash, true);
    } else if (hash === 'detail') {
        // 恢复详情页
        try {
            const saved = sessionStorage.getItem('lastDetailManga');
            if (saved) {
                const m = JSON.parse(saved);
                const readerState = sessionStorage.getItem('lastReaderChapter');
                // 如果之前在阅读器里, 立刻显示阅读器overlay, 避免闪烁详情页
                if (readerState) {
                    $('#readerOverlay').style.display = 'flex';
                    document.body.style.overflow = 'hidden';
                }
                openDetail(m).then(() => {
                    if (readerState) {
                        const rs = JSON.parse(readerState);
                        if (rs.url) openReader(rs.url, rs.title);
                    }
                });
            }
        } catch (e) { /* ignore */ }
    }
})();

// Custom Dropdown helper
function closeAllDropdowns(except) {
    $$('.dropdown.open').forEach(d => {
        if (except && d === except) return;
        d.classList.remove('open');
        const t = d.querySelector('.dropdown-trigger');
        if (t) t.setAttribute('aria-expanded', 'false');
    });
}

function getDropdownValue(containerId) {
    const trigger = document.querySelector('#' + containerId + ' .dropdown-trigger');
    return trigger ? (trigger.dataset.value || '') : '';
}

function setDropdownValue(containerId, value) {
    const wrap = $('#' + containerId);
    if (!wrap) return;
    const trigger = wrap.querySelector('.dropdown-trigger');
    const menu = wrap.querySelector('.dropdown-menu');
    if (!trigger || !menu) return;
    let target = null;
    menu.querySelectorAll('.dropdown-item').forEach(b => {
        if (b.dataset.value === String(value)) target = b;
    });
    if (!target) return;
    trigger.textContent = target.textContent;
    trigger.dataset.value = target.dataset.value;
    menu.querySelectorAll('.dropdown-item').forEach(b => b.classList.remove('active'));
    target.classList.add('active');
}

function bindDropdown(wrap, onSelect) {
    const trigger = wrap.querySelector('.dropdown-trigger');
    const menu = wrap.querySelector('.dropdown-menu');
    if (!trigger || !menu) return;
    trigger.onclick = (e) => {
        e.stopPropagation();
        const willOpen = !wrap.classList.contains('open');
        closeAllDropdowns(wrap);
        wrap.classList.toggle('open', willOpen);
        trigger.setAttribute('aria-expanded', willOpen ? 'true' : 'false');
    };
    menu.querySelectorAll('.dropdown-item').forEach(btn => {
        btn.onclick = (e) => {
            e.stopPropagation();
            trigger.textContent = btn.textContent;
            trigger.dataset.value = btn.dataset.value;
            menu.querySelectorAll('.dropdown-item').forEach(b => b.classList.remove('active'));
            btn.classList.add('active');
            wrap.classList.remove('open');
            trigger.setAttribute('aria-expanded', 'false');
            if (onSelect) onSelect(btn.dataset.value);
        };
    });
}

function fillDropdown(containerId, items, opts = {}) {
    const wrap = $('#' + containerId);
    if (!wrap) return () => '';
    const menu = wrap.querySelector('.dropdown-menu');
    const trigger = wrap.querySelector('.dropdown-trigger');
    const current = opts.value != null ? String(opts.value)
        : (trigger.dataset.value != null ? trigger.dataset.value : '');
    menu.innerHTML = items.map(it => {
        const v = String(it.value);
        const active = v === current ? ' active' : '';
        return `<button type="button" class="dropdown-item${active}" role="option" data-value="${escA(v)}">${esc(it.label)}</button>`;
    }).join('');
    // Sync trigger label to current
    const curItem = items.find(it => String(it.value) === current) || items[0];
    if (curItem) {
        trigger.textContent = curItem.label;
        trigger.dataset.value = String(curItem.value);
    }
    bindDropdown(wrap, opts.onSelect);
    return () => getDropdownValue(containerId);
}

function initDropdown(containerId, items, onSelect) {
    // Source filters: prepend "全部来源"
    const list = Array.isArray(items) ? items : [];
    const allItems = [{ value: '', label: '全部来源' }, ...list.map(s => ({ value: s.name, label: s.name }))];
    return fillDropdown(containerId, allItems, { value: '', onSelect });
}

// Close dropdowns on outside click
document.addEventListener('click', () => closeAllDropdowns());
// Esc closes open dropdown
document.addEventListener('keydown', (e) => {
    if (e.key === 'Escape') closeAllDropdowns();
});

let getSourceFilter, getPopularFilter, getLatestFilter;

// Init
(async () => {
    // 失败时至少留下「全部来源」，避免菜单空白
    const emptySrc = () => {
        getSourceFilter = initDropdown('sourceFilterDropdown', []);
        getPopularFilter = initDropdown('popularSourceFilterDropdown', [], () => { _popularCache = {}; _popularPage = 1; loadPopular(1); });
        getLatestFilter = initDropdown('latestSourceFilterDropdown', [], () => { _latestCache = {}; _latestPage = 1; loadLatest(1); });
    };
    try {
        const src = await api('/api/sources');
        const list = Array.isArray(src) ? src : [];
        if (!list.length) {
            emptySrc();
        } else {
            getSourceFilter = initDropdown('sourceFilterDropdown', list);
            getPopularFilter = initDropdown('popularSourceFilterDropdown', list, () => { _popularCache = {}; _popularPage = 1; loadPopular(1); });
            getLatestFilter = initDropdown('latestSourceFilterDropdown', list, () => { _latestCache = {}; _latestPage = 1; loadLatest(1); });
        }
    } catch (e) {
        emptySrc();
    }
    try {
        const c = await api('/api/config');
        // 与 config.py DEFAULTS 对齐：缺省/未知主题按 dark；仅显式 light/auto 切换
        const theme = c.theme === 'auto' ? 'auto' : (c.theme === 'light' ? 'light' : 'dark');
        _applyTheme(theme);
        renderHistory(c.search_history || []);
    } catch (e) {
        _applyTheme('dark');
    }
    loadStats();
    // Static dropdowns (HTML options already present)
    const proxyWrap = $('#cfgProxyMode');
    if (proxyWrap) bindDropdown(proxyWrap);
    // Fav group initial empty menu — filled on first loadFavorites
    fillDropdown('favGroup', [{ value: 'All', label: '全部分组' }], {
        value: 'All',
        onSelect: () => loadFavorites(),
    });
})();

async function loadStats() {
    try {
        const s = await api('/api/stats');
        const size = s.total_size_mb >= 1024
            ? (s.total_size_mb / 1024).toFixed(1) + 'GB'
            : (s.total_size_mb || 0) + 'MB';
        const set = (id, v) => { const el = $(id); if (el) el.textContent = v; };
        set('#navStatManga', String(s.manga_count ?? 0));
        set('#navStatSize', size);
        set('#navStatFav', String(s.favorites_count ?? 0));
    } catch (e) { }
}
function iconSvg(name) {
    // 详情动作按钮统一线框图标
    const map = {
        heart: '<path d="M12 20.5S4.5 15.6 4.5 9.9A4.4 4.4 0 0 1 12 6.6a4.4 4.4 0 0 1 7.5 3.3c0 5.7-7.5 10.6-7.5 10.6z" fill="none" stroke="currentColor" stroke-width="2" stroke-linejoin="round"/>',
        heartFill: '<path d="M12 20.5S4.5 15.6 4.5 9.9A4.4 4.4 0 0 1 12 6.6a4.4 4.4 0 0 1 7.5 3.3c0 5.7-7.5 10.6-7.5 10.6z" fill="currentColor" stroke="currentColor" stroke-width="2" stroke-linejoin="round"/>',
        download: '<path d="M12 4v10m0 0 4-4m-4 4-4-4M5 18h14" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/>',
        zip: '<path d="M7 8h10l2 3v7a1 1 0 0 1-1 1H6a1 1 0 0 1-1-1v-7l2-3z" fill="none" stroke="currentColor" stroke-width="2" stroke-linejoin="round"/><path d="M9 8V6a3 3 0 0 1 6 0v2" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"/><path d="M12 13v4m0 0 2-2m-2 2-2-2" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/>',
        play: '<path d="M5 5.5v13l12.5-6.5L5 5.5z" fill="none" stroke="currentColor" stroke-width="2" stroke-linejoin="round"/>',
        spin: '<circle cx="12" cy="12" r="8" fill="none" stroke="currentColor" stroke-width="2" opacity=".25"/><path d="M12 4a8 8 0 0 1 8 8" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"/>',
    };
    return `<svg class="btn-ico" viewBox="0 0 24 24" aria-hidden="true">${map[name] || ''}</svg>`;
}

function setActionBtn(el, { icon, label, fav }) {
    if (!el) return;
    el.innerHTML = `${iconSvg(icon)}<span class="btn-label">${esc(label)}</span>`;
    if (typeof fav === 'boolean') el.classList.toggle('is-fav', fav);
}

function setFavBtn(isFav) {
    setActionBtn($('#favBtn'), {
        icon: isFav ? 'heartFill' : 'heart',
        label: isFav ? '取消收藏' : '收藏',
        fav: !!isFav,
    });
}

async function api(url, opts) {
    const resp = await fetch(url, opts);
    const ctype = (resp.headers.get('content-type') || '').toLowerCase();
    if (!ctype.includes('application/json')) {
        const status = resp.status;
        if (status === 404) throw new Error('API 404');
        throw new Error(`非 JSON 响应 (${status})，请重启服务后刷新`);
    }
    const data = await resp.json();
    if (!resp.ok) {
        const msg = (data && (data.error || data.message)) || `HTTP ${resp.status}`;
        throw new Error(msg);
    }
    return data;
}

// 空状态：几何符号 + 标题 + 说明（二级文字），色盲安全的纯几何/文字符号，无 emoji
function emptyHtml(glyph, title, desc) {
    return `<div class="empty"><div class="empty-glyph">${glyph}</div><p class="empty-title">${title}</p>${desc ? `<p class="empty-desc">${desc}</p>` : ''}</div>`;
}

// ═══ SEARCH ═══
$('#searchBtn').onclick = doSearch;
$('#searchInput').onkeydown = e => { if (e.key === 'Enter') doSearch(); };

async function doSearch() {
    const kw = $('#searchInput').value.trim();
    if (!kw) return;
    $('#searchLoading').style.display = 'flex';
    $('#searchResults').innerHTML = '';
    try {
        const r = await api(`/api/search?q=${encodeURIComponent(kw)}&source=${encodeURIComponent(getSourceFilter ? getSourceFilter() : '')}`);
        renderResults(r);
        renderHistory((await api('/api/config')).search_history || []);
    } catch (e) { $('#searchResults').innerHTML = emptyHtml('&#8855;', '搜索失败', '请检查网络后重试'); }
    $('#searchLoading').style.display = 'none';
}

function renderHistory(items) {
    const el = $('#searchHistory'); el.innerHTML = '';
    const label = $('#searchHistoryLabel');
    if (label) label.style.display = items.length ? '' : 'none';
    items.slice(0, 8).forEach(h => {
        const b = document.createElement('button'); b.className = 'history-tag'; b.textContent = h;
        b.onclick = () => { $('#searchInput').value = h; doSearch(); }; el.appendChild(b);
    });
}

function proxyUrl(url, source) {
    if (!url || url.startsWith('data:') || url.startsWith('/')) return url;
    // Same-origin or localhost — no proxy needed
    if (url.startsWith(location.origin)) return url;
    // Always proxy (CDN 常拦直连)；带 source 让服务端用对 Referer/连接池
    let q = `/api/img-proxy?url=${encodeURIComponent(url)}`;
    const src = source || (currentManga && currentManga.source) || '';
    if (src) q += `&source=${encodeURIComponent(src)}`;
    return q;
}

function renderResults(results) {
    const g = $('#searchResults');
    if (!results.length) { g.innerHTML = emptyHtml('&#8855;', '无结果', '换个关键词，或切换来源试试'); return; }
    const placeholder = "data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 3 4'%3E%3Crect fill='%23f1f5f9' width='3' height='4'/%3E%3Ctext x='1.5' y='2.3' text-anchor='middle' font-size='.4' fill='%2394a3b8'%3EManga%3C/text%3E%3C/svg%3E";
    g.innerHTML = results.map((r, i) => `
    <div class="manga-card" data-i="${i}">
      <img src="${proxyUrl(r.cover) || placeholder}" alt="" loading="lazy" onerror="this.src='${placeholder}'">
      <div class="card-body">
        <div class="card-title">${esc(r.title)}</div>
        <span class="badge badge-source card-source">${esc(r._source || '')}</span>
      </div>
    </div>`).join('');
    g.querySelectorAll('.manga-card').forEach((c, i) => { c.onclick = () => openDetail(results[i]); });
}

function renderCardsTo(gridSel, results) {
    const g = $(gridSel);
    if (!results.length) { g.innerHTML = emptyHtml('&#8855;', '无结果', '换个关键词，或切换来源试试'); return; }
    const placeholder = "data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 3 4'%3E%3Crect fill='%23f1f5f9' width='3' height='4'/%3E%3Ctext x='1.5' y='2.3' text-anchor='middle' font-size='.4' fill='%2394a3b8'%3EManga%3C/text%3E%3C/svg%3E";
    g.innerHTML = results.map((r, i) => `
    <div class="manga-card" data-i="${i}">
      <img src="${proxyUrl(r.cover) || placeholder}" alt="" loading="lazy" onerror="this.src='${placeholder}'">
      <div class="card-body">
        <div class="card-title">${esc(r.title)}</div>
        <span class="badge badge-source card-source">${esc(r._source || '')}</span>
      </div>
    </div>`).join('');
    g.querySelectorAll('.manga-card').forEach((c, i) => { c.onclick = () => openDetail(results[i]); });
}

// ═══ POPULAR / LATEST (paginated) ═══
let _popularPage = 1, _latestPage = 1;
let _popularCache = {}, _latestCache = {};
let _popularTs = {}, _latestTs = {};
let _popularInflight = {}, _latestInflight = {};
const _FRONT_CACHE_TTL = 300000;       // 新鲜：5 分钟直接用
const _FRONT_STALE_TTL = 24 * 3600000; // 过期但仍可先展示：24 小时

function _listingCacheGet(cache, tsMap, key, now) {
    const hit = cache[key];
    if (!hit) return null;
    const age = now - (tsMap[key] || 0);
    if (age < _FRONT_CACHE_TTL) return { data: hit, stale: false };
    if (age < _FRONT_STALE_TTL && hit.items && hit.items.length) return { data: hit, stale: true };
    return null;
}

async function loadPopular(page) {
    if (page !== undefined) _popularPage = page;
    const p = _popularPage;
    const now = Date.now();
    const src = getPopularFilter ? getPopularFilter() : '';
    const cacheKey = `${src}:${p}`;
    const cached = _listingCacheGet(_popularCache, _popularTs, cacheKey, now);
    if (cached && !cached.stale) {
        renderCardsTo('#popularGrid', cached.data.items);
        renderPager('popularPager', cached.data, loadPopular);
        return;
    }
    // 有旧数据：先渲染再后台刷新，避免白屏
    if (cached && cached.stale) {
        renderCardsTo('#popularGrid', cached.data.items);
        renderPager('popularPager', cached.data, loadPopular);
    } else {
        $('#popularLoading').style.display = 'flex';
        $('#popularGrid').innerHTML = '';
        $('#popularPager').innerHTML = '';
    }
    if (_popularInflight[cacheKey]) return;
    _popularInflight[cacheKey] = true;
    try {
        const r = await api(`/api/popular?source=${encodeURIComponent(src)}&page=${p}`);
        if ((!r.items || !r.items.length) && p > 1 && r.total_pages < p) {
            _popularPage = r.total_pages;
            delete _popularInflight[cacheKey];
            loadPopular(_popularPage);
            return;
        }
        _popularCache[cacheKey] = r;
        _popularTs[cacheKey] = Date.now();
        // 仅在仍停留在该页时刷新 UI
        if (_popularPage === p && (getPopularFilter ? getPopularFilter() : '') === src) {
            renderCardsTo('#popularGrid', r.items || []);
            renderPager('popularPager', r, loadPopular);
        }
    } catch (e) {
        if (!cached) $('#popularGrid').innerHTML = emptyHtml('&#8855;', '加载失败', '请检查网络后重试');
    } finally {
        delete _popularInflight[cacheKey];
        $('#popularLoading').style.display = 'none';
    }
}

async function loadLatest(page) {
    if (page !== undefined) _latestPage = page;
    const p = _latestPage;
    const now = Date.now();
    const src = getLatestFilter ? getLatestFilter() : '';
    const cacheKey = `${src}:${p}`;
    const cached = _listingCacheGet(_latestCache, _latestTs, cacheKey, now);
    if (cached && !cached.stale) {
        renderCardsTo('#latestGrid', cached.data.items);
        renderPager('latestPager', cached.data, loadLatest);
        return;
    }
    if (cached && cached.stale) {
        renderCardsTo('#latestGrid', cached.data.items);
        renderPager('latestPager', cached.data, loadLatest);
    } else {
        $('#latestLoading').style.display = 'flex';
        $('#latestGrid').innerHTML = '';
        $('#latestPager').innerHTML = '';
    }
    if (_latestInflight[cacheKey]) return;
    _latestInflight[cacheKey] = true;
    try {
        const r = await api(`/api/latest?source=${encodeURIComponent(src)}&page=${p}`);
        if ((!r.items || !r.items.length) && p > 1 && r.total_pages < p) {
            _latestPage = r.total_pages;
            delete _latestInflight[cacheKey];
            loadLatest(_latestPage);
            return;
        }
        _latestCache[cacheKey] = r;
        _latestTs[cacheKey] = Date.now();
        if (_latestPage === p && (getLatestFilter ? getLatestFilter() : '') === src) {
            renderCardsTo('#latestGrid', r.items || []);
            renderPager('latestPager', r, loadLatest);
        }
    } catch (e) {
        if (!cached) $('#latestGrid').innerHTML = emptyHtml('&#8855;', '加载失败', '请检查网络后重试');
    } finally {
        delete _latestInflight[cacheKey];
        $('#latestLoading').style.display = 'none';
    }
}

function renderPager(containerId, data, loadFn, opts) {
    const el = document.getElementById(containerId);
    if (!el) return;
    const cur = data.page || 1;
    const total = data.total_pages || 1;
    const hasNext = !!data.has_next;
    const noScroll = opts && opts.noScroll;
    if (total <= 1 && !hasNext) { el.innerHTML = ''; return; }

    const totalLabel = hasNext && cur >= total ? `${total}+` : `${total}`;
    let html = `<span class="page-info">第 ${cur}/${totalLabel} 页</span>`;

    // Prev
    html += `<span class="page-btn${cur <= 1 ? ' disabled' : ''}" data-p="${cur - 1}">«</span>`;

    // Smart page numbers
    const pages = new Set();
    pages.add(1);
    pages.add(total);
    for (let i = Math.max(2, cur - 2); i <= Math.min(total - 1, cur + 2); i++) pages.add(i);
    const sorted = [...pages].sort((a, b) => a - b);

    let prev = 0;
    for (const p of sorted) {
        if (p - prev > 1) html += '<span class="page-dots">…</span>';
        html += `<span class="page-btn${p === cur ? ' active' : ''}" data-p="${p}">${p}</span>`;
        prev = p;
    }

    // Next — use has_next, not total
    html += `<span class="page-btn${!hasNext ? ' disabled' : ''}" data-p="${cur + 1}">»</span>`;

    // Jump
    html += `<span class="page-jump">跳转 <input type="number" min="1" value="${cur}"> 页 <button>GO</button></span>`;

    el.innerHTML = html;

    const go = (p) => {
        if (p < 1) return;
        if (!noScroll) window.scrollTo({ top: 0, behavior: 'smooth' });
        loadFn(p);
    };

    el.querySelectorAll('.page-btn').forEach(btn => {
        btn.onclick = () => {
            if (btn.classList.contains('disabled') || btn.classList.contains('active')) return;
            const p = parseInt(btn.dataset.p, 10);
            if (p >= 1) go(p);
        };
    });

    const jumpInput = el.querySelector('.page-jump input');
    const jumpBtn = el.querySelector('.page-jump button');
    const doJump = () => {
        let p = parseInt(jumpInput.value, 10);
        if (p < 1) p = 1;
        if (!hasNext && p > total) p = total;
        if (p !== cur) go(p);
    };
    jumpBtn.onclick = doJump;
    jumpInput.onkeydown = e => { if (e.key === 'Enter') doJump(); };
}

// ═══ DETAIL ═══
$('#backBtn').onclick = () => navigate('search');

async function openDetail(m) {
    const alreadyOnDetail = $('#page-detail').classList.contains('active');
    $$('.page').forEach(p => p.classList.remove('active'));
    $('#page-detail').classList.add('active');
    $$('.nav-btn').forEach(b => b.classList.remove('active'));
    if (alreadyOnDetail) {
        // 切换源: 替换当前历史，不新增
        history.replaceState({ page: 'detail' }, '', '#detail');
    } else {
        // 首次进入详情
        _navHistory.push('detail');
        history.pushState({ page: 'detail' }, '', '#detail');
    }
    $('#detailTitle').textContent = m.title;
    $('#detailCover').src = proxyUrl(m.cover) || '';
    $('#detailMeta').textContent = '加载中...';
    $('#chaptersGrid').innerHTML = '';
    $('#detailLoading').style.display = 'flex';
    chapterFilter = 'all';
    $$('.chapter-toolbar .toolbar-group:first-child .pill').forEach(p => p.classList.remove('active'));
    $('#filterAll').classList.add('active');
    try {
        const d = await api(`/api/detail?url=${encodeURIComponent(m.url)}&source=${encodeURIComponent(m._source || '')}`);
        currentManga = d;
        currentManga._url = m.url;
        currentManga._sourceObj = m;
        // 保存到sessionStorage以支持刷新恢复
        try { sessionStorage.setItem('lastDetailManga', JSON.stringify({ title: m.title, url: m.url, cover: m.cover, _source: m._source })); } catch (e) { }
        const info = d.info;
        let meta = [];
        if (info.author) meta.push('作者: ' + info.author);
        if (info.status) meta.push('状态: ' + info.status);
        if (info.genres) meta.push('标签: ' + info.genres);
        if (info.description) meta.push(info.description.substring(0, 200));
        $('#detailMeta').textContent = meta.join(' · ') || '暂无信息';
        renderChapters(d.chapters);
        const fav = await api(`/api/favorites/check?url=${encodeURIComponent(m.url)}`);
        setFavBtn(!!fav.favorited);
        $('#favBtn').onclick = () => toggleFav(m, fav.favorited);
        // 源站跳转按钮
        const srcBtn = $('#viewSourceBtn');
        srcBtn.href = m.url;
        srcBtn.textContent = `🔗 ${m._source || '源站'} ↗`;
        srcBtn.style.display = '';
        // 异步启动跨源检测 (章节数去重: RAW+翻译同章号只算一次)
        const uniqueChNums = new Set((d.chapters || []).map(c => { const m = c.title?.match(/(\d+(?:\.\d+)?)/); return m ? m[1] : c.title; }));
        loadCrossSource(m.title || d.info.title || '', d.source, uniqueChNums.size);
        // 详情就绪后预热续读/最新章，点开阅读更快
        _warmDetailReading(d.chapters || []);
    } catch (e) { $('#detailMeta').textContent = '加载失败'; }
    $('#detailLoading').style.display = 'none';
}

function renderChapters(chapters) {
    let list = [...chapters];
    if (chapterFilter === 'translated') list = list.filter(c => !isRaw(c));
    else if (chapterFilter === 'raw') list = list.filter(c => isRaw(c));
    if (!sortAsc) list = list.reverse();
    const g = $('#chaptersGrid');
    $('#chapterCount').textContent = `${list.length} 章节`;
    const playIco = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M5 5.5v13l12.5-6.5L5 5.5z" fill="none" stroke="currentColor" stroke-width="2" stroke-linejoin="round"/></svg>';
    g.innerHTML = list.map((ch, i) => {
        const raw = isRaw(ch);
        const num = parseNum(ch.title);
        const hasNum = ch.title.match(/\d/);
        const label = hasNum ? `#${String(Math.floor(num)).padStart(2, '0')}${num % 1 !== 0 ? '.' + String(num).split('.')[1] : ''}` : esc(ch.title);
        return `<div class="ch-item" data-i="${i}">
      <input type="checkbox" data-url="${escA(ch.url)}" data-title="${escA(ch.title)}" aria-label="选择章节">
      <span class="ch-label">${label}</span>
      ${raw ? '<span class="badge badge-raw">RAW</span>' : ''}
      <button type="button" class="ch-read-btn" data-url="${escA(ch.url)}" data-title="${escA(ch.title)}" title="在线阅读" aria-label="在线阅读">${playIco}</button>
    </div>`;
    }).join('');
    g.querySelectorAll('.ch-item').forEach(item => {
        item.onclick = e => {
            if (e.target.closest('.ch-read-btn') || e.target.tagName === 'INPUT') return;
            const cb = item.querySelector('input');
            cb.checked = !cb.checked;
            item.classList.toggle('selected', cb.checked);
        };
        item.querySelector('input').onchange = function () { item.classList.toggle('selected', this.checked); };
        const rb = item.querySelector('.ch-read-btn');
        if (rb) rb.onclick = e => { e.stopPropagation(); openReader(rb.dataset.url, rb.dataset.title); };
    });
}


function isRaw(ch) { return (ch.title || '').toLowerCase().includes('raw'); }
function parseNum(t) { const m = t.match(/(\d+(?:\.\d+)?)/); return m ? parseFloat(m[1]) : 0; }

$('#filterAll').onclick = () => setFilter('all');
$('#filterTranslated').onclick = () => setFilter('translated');
$('#filterRaw').onclick = () => setFilter('raw');
function setFilter(f) {
    chapterFilter = f;
    $$('.chapter-toolbar .toolbar-group:first-child .pill').forEach(p => p.classList.remove('active'));
    $({ all: '#filterAll', translated: '#filterTranslated', raw: '#filterRaw' }[f]).classList.add('active');
    if (currentManga) renderChapters(currentManga.chapters);
}
$('#sortToggle').onclick = () => { sortAsc = !sortAsc; $('#sortToggle').textContent = sortAsc ? '排序 ↑' : '排序 ↓'; if (currentManga) renderChapters(currentManga.chapters); };
$('#selectAll').onclick = () => checkAll(true);
$('#deselectAll').onclick = () => checkAll(false);
$('#invertSelect').onclick = () => { $$('#chaptersGrid input[type="checkbox"]').forEach(cb => { cb.checked = !cb.checked; cb.closest('.ch-item').classList.toggle('selected', cb.checked); }); };
$('#rangeSelect').onclick = () => {
    const f = parseInt(prompt('起始编号:')), t = parseInt(prompt('结束编号:'));
    if (isNaN(f) || isNaN(t)) return;
    $$('#chaptersGrid .ch-item').forEach(item => { const n = parseNum(item.querySelector('input').dataset.title); const s = n >= f && n <= t; item.querySelector('input').checked = s; item.classList.toggle('selected', s); });
};
function checkAll(v) { $$('#chaptersGrid input[type="checkbox"]').forEach(cb => { cb.checked = v; cb.closest('.ch-item').classList.toggle('selected', v); }); }

$('#downloadSelectedBtn').onclick = async () => {
    if (!currentManga) return;
    const sel = []; $$('#chaptersGrid input:checked').forEach(cb => sel.push({ url: cb.dataset.url, title: cb.dataset.title }));
    if (!sel.length) { alert('请先选择章节'); return; }
    await api('/api/download', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ chapters: sel, title: currentManga.info.title || 'Unknown', source: currentManga.source }) });
    navigate('downloads');
};

// ═══ 浏览器下载 (流式ZIP) ═══
$('#browserDownloadBtn').onclick = async () => {
    if (!currentManga) return;
    const sel = [];
    $$('#chaptersGrid input:checked').forEach(cb => sel.push({ url: cb.dataset.url, title: cb.dataset.title }));
    if (!sel.length) { alert('请先选择章节'); return; }

    const btn = $('#browserDownloadBtn');
    const restoreBtn = () => setActionBtn(btn, { icon: 'zip', label: '浏览器下载' });
    btn.disabled = true;
    setActionBtn(btn, { icon: 'spin', label: '打包中...' });
    btn.classList.add('downloading');

    try {
        const resp = await fetch('/api/download/zip', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({
                chapters: sel,
                title: currentManga.info.title || 'Unknown',
                source: currentManga.source,
                manga_url: currentManga._url || ''
            })
        });

        if (!resp.ok) {
            const err = await resp.json().catch(() => ({}));
            throw new Error(err.error || `HTTP ${resp.status}`);
        }

        // 读取流式响应
        const reader = resp.body.getReader();
        const chunks = [];
        let received = 0;

        while (true) {
            const { done, value } = await reader.read();
            if (done) break;
            chunks.push(value);
            received += value.length;
            const mb = (received / 1024 / 1024).toFixed(1);
            setActionBtn(btn, { icon: 'spin', label: `已接收 ${mb} MB` });
        }

        // 合并chunks → blob → 触发下载
        const blob = new Blob(chunks, { type: 'application/zip' });
        const url = URL.createObjectURL(blob);
        const a = document.createElement('a');
        a.href = url;
        a.download = (currentManga.info.title || 'manga').replace(/[\\/:*?"<>|]/g, '_') + '.zip';
        document.body.appendChild(a);
        a.click();
        document.body.removeChild(a);
        URL.revokeObjectURL(url);

        setActionBtn(btn, { icon: 'zip', label: '下载完成' });
        setTimeout(() => { restoreBtn(); btn.classList.remove('downloading'); }, 3000);
    } catch (e) {
        alert('下载失败: ' + e.message);
        restoreBtn();
        btn.classList.remove('downloading');
    } finally {
        btn.disabled = false;
    }
};

async function toggleFav(m, isFav) {
    if (isFav) {
        await api('/api/favorites/remove', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ url: m.url }) });
        setFavBtn(false);
        $('#favBtn').onclick = () => toggleFav(m, false);
    } else {
        await api('/api/favorites/add', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ title: m.title, url: m.url, cover: m.cover || '', source: m._source || '' }) });
        setFavBtn(true);
        $('#favBtn').onclick = () => toggleFav(m, true);
    }
    loadStats();
}

// ═══ FAVORITES + 一键追更 ═══
let _favChecked = new Set();
let _favItems = [];
let _updatePreferRaw = null;  // null=未选, true=raw, false=翻译, "auto"=自动
let _lastUpdateResults = null;

async function loadFavorites() {
    const group = getDropdownValue('favGroup') || 'All';
    try {
        const d = await api(`/api/favorites?group=${encodeURIComponent(group)}`);
        const groups = d.groups || [];
        const items = [{ value: 'All', label: '全部分组' }, ...groups.map(g => ({ value: g, label: g }))];
        const cur = items.some(it => String(it.value) === group) ? group : 'All';
        fillDropdown('favGroup', items, { value: cur, onSelect: () => loadFavorites() });
        _favItems = d.items || [];
        const grid = $('#favGrid');
        const countChip = $('#favCountChip');
        if (countChip) countChip.textContent = `${_favItems.length} 部`;
        if (!_favItems.length) {
            grid.innerHTML = emptyHtml(
                '<svg viewBox="0 0 24 24" width="48" height="48"><path d="M12 20.5S4.5 15.6 4.5 9.9A4.4 4.4 0 0 1 12 6.6a4.4 4.4 0 0 1 7.5 3.3c0 5.7-7.5 10.6-7.5 10.6z" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linejoin="round"/></svg>',
                '暂无收藏',
                '在详情页点「收藏」，或从搜索结果加入'
            );
            _updateSelectedCount();
            loadUpdateTimeline();
            return;
        }
        grid.innerHTML = _favItems.map(f => {
            const hist = f.download_history;
            const hasHist = hist && hist.chapters && hist.chapters.length > 0;
            const statusHtml = hasHist
                ? `<span class="fav-dl-status has-history">已至 ${esc(hist.last_chapter)} 章</span>`
                : `<span class="fav-dl-status no-history">未下载</span>`;
            const checked = _favChecked.has(f.url) ? 'checked' : '';
            const selected = checked ? ' is-selected' : '';
            const group = f.group ? `<span class="fav-group-tag">${esc(f.group)}</span>` : '';
            return `<div class="manga-card result-card fav-card${selected}" data-url="${escA(f.url)}" data-source="${escA(f.source)}">
                <input type="checkbox" class="fav-card-check" data-fav-url="${escA(f.url)}" ${checked} aria-label="选择 ${escA(f.title)}">
                <img src="${proxyUrl(f.cover)}" alt="" loading="lazy">
                <div class="card-body">
                    <div class="card-title">${esc(f.title)}</div>
                    <div class="card-badges">
                        <span class="badge badge-source">${esc(f.source)}</span>
                        ${statusHtml}
                    </div>
                    ${group}
                </div>
            </div>`;
        }).join('');

        // Card click → open detail (not on checkbox)
        grid.querySelectorAll('.manga-card').forEach(c => {
            c.addEventListener('click', (e) => {
                if (e.target.classList.contains('fav-card-check')) return;
                openDetail({ title: c.querySelector('.card-title').textContent, url: c.dataset.url, cover: c.querySelector('img').src, _source: c.dataset.source });
            });
        });

        // Checkbox change
        grid.querySelectorAll('.fav-card-check').forEach(cb => {
            cb.onchange = () => {
                if (cb.checked) _favChecked.add(cb.dataset.favUrl);
                else _favChecked.delete(cb.dataset.favUrl);
                const card = cb.closest('.manga-card');
                if (card) card.classList.toggle('is-selected', cb.checked);
                _updateSelectedCount();
            };
        });

        // Load timeline
        loadUpdateTimeline();
    } catch (e) { }
}
// favGroup uses fillDropdown onSelect; no native select onchange

function _updateSelectedCount() {
    const n = _favChecked.size;
    const selLabel = $('#updateSelectedLabel');
    const unfavLabel = $('#unfavSelectedLabel');
    if (selLabel) selLabel.textContent = n ? `追更选中 (${n})` : '追更选中';
    if (unfavLabel) unfavLabel.textContent = n ? `取消收藏 (${n})` : '取消收藏';
    const unfavBtn = $('#unfavSelectedBtn');
    if (unfavBtn) unfavBtn.disabled = n === 0;
    const hint = $('#favSelectedHint');
    if (hint) hint.textContent = n ? `已选 ${n} 部` : '未选中';
    _syncUpdateBtns();
}

function _syncUpdateBtns() {
    const versionPicked = _updatePreferRaw !== null;
    const sel = $('#updateSelectedBtn');
    const all = $('#updateAllBtn');
    if (sel) sel.disabled = !versionPicked || _favChecked.size === 0;
    if (all) all.disabled = !versionPicked;
    const tip = $('#favToolbarTip');
    if (tip) {
        if (!versionPicked) tip.textContent = '先选版本偏好，再追更；未选版本时追更按钮不可用';
        else if (_updatePreferRaw === true) tip.textContent = '当前偏好：Raw 版（仅追生肉章节）';
        else if (_updatePreferRaw === false) tip.textContent = '当前偏好：翻译版（跳过 Raw）';
        else tip.textContent = '当前偏好：自动（沿用上次下载版本）';
    }
}

// Version toggle
$('#verRawBtn').onclick = () => {
    _updatePreferRaw = true;
    $('#verRawBtn').classList.add('active');
    $('#verAutoBtn').classList.remove('active');
    $('#verTransBtn').classList.remove('active');
    _syncUpdateBtns();
};
$('#verTransBtn').onclick = () => {
    _updatePreferRaw = false;
    $('#verTransBtn').classList.add('active');
    $('#verAutoBtn').classList.remove('active');
    $('#verRawBtn').classList.remove('active');
    _syncUpdateBtns();
};
$('#verAutoBtn').onclick = () => {
    _updatePreferRaw = 'auto';
    $('#verAutoBtn').classList.add('active');
    $('#verRawBtn').classList.remove('active');
    $('#verTransBtn').classList.remove('active');
    _syncUpdateBtns();
};

// Check all
$('#favCheckAll').onchange = () => {
    const checked = $('#favCheckAll').checked;
    _favChecked.clear();
    document.querySelectorAll('.fav-card-check').forEach(cb => {
        cb.checked = checked;
        if (checked) _favChecked.add(cb.dataset.favUrl);
        const card = cb.closest('.manga-card');
        if (card) card.classList.toggle('is-selected', checked);
    });
    _updateSelectedCount();
};

// Batch update buttons
$('#updateSelectedBtn').onclick = () => doBatchUpdate([..._favChecked]);
$('#updateAllBtn').onclick = () => doBatchUpdate([]);
$('#unfavSelectedBtn').onclick = async () => {
    const urls = [..._favChecked];
    if (!urls.length) return;
    if (!confirm(`确定要取消收藏这 ${urls.length} 部漫画吗？`)) return;
    for (const url of urls) {
        await api('/api/favorites/remove', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ url }) });
    }
    _favChecked.clear();
    loadFavorites();
    loadStats();
};

async function doBatchUpdate(urls) {
    if (_updatePreferRaw === null) { alert('请先选择版本：Raw版、自动 或 翻译版'); return; }

    const btn = urls.length ? $('#updateSelectedBtn') : $('#updateAllBtn');
    const label = btn.querySelector('span:last-child') || btn;
    const origText = label.textContent;
    label.textContent = '检测中...';
    btn.disabled = true;

    try {
        // First scan history to backfill
        await api('/api/favorites/scan-history', { method: 'POST' });

        const data = await api('/api/favorites/batch-update', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({ urls, prefer_raw: _updatePreferRaw })
        });

        _lastUpdateResults = data;
        showUpdateModal(data);
    } catch (e) {
        alert('追更检测失败: ' + (e.message || e));
    } finally {
        label.textContent = origText;
        _syncUpdateBtns();
    }
}

function showUpdateModal(data) {
    const modal = $('#updateModal');
    const verLabel = _updatePreferRaw === 'auto' ? '自动版本' : (_updatePreferRaw ? 'Raw版' : '翻译版');
    $('#updateModalTitle').textContent = `📊 追更检测完成 (${verLabel})`;

    const body = $('#updateModalBody');
    body.innerHTML = (data.results || []).map(r => {
        if (r.status === 'has_updates') {
            return `<div class="update-modal-item has-new">
                <span class="um-icon">📥</span>
                <span class="um-title">${esc(r.title)}</span>
                <span class="um-info">${r.new_chapters.length} 个新章节</span>
            </div>`;
        } else if (r.status === 'up_to_date') {
            return `<div class="update-modal-item">
                <span class="um-icon">✅</span>
                <span class="um-title">${esc(r.title)}</span>
                <span class="um-info">已是最新 (${esc(r.last_chapter || '')}章)</span>
            </div>`;
        } else {
            return `<div class="update-modal-item is-error">
                <span class="um-icon">❌</span>
                <span class="um-title">${esc(r.title)}</span>
                <span class="um-info">${esc(r.message || '错误')}</span>
            </div>`;
        }
    }).join('');

    const s = data.summary || {};
    const hasNew = s.has_updates || 0;
    const totalNew = s.new_chapters || 0;
    $('#updateModalSummary').textContent = hasNew > 0
        ? `共 ${hasNew} 部需更新，${totalNew} 个新章节`
        : '所有漫画均已是最新';
    $('#updateModalConfirm').style.display = hasNew > 0 ? '' : 'none';
    $('#updateModalBrowserDl').style.display = hasNew > 0 ? '' : 'none';
    modal.style.display = 'flex';
}

$('#updateModalCancel').onclick = () => { $('#updateModal').style.display = 'none'; };
$('#updateModal').onclick = (e) => { if (e.target === $('#updateModal')) $('#updateModal').style.display = 'none'; };

$('#updateModalConfirm').onclick = async () => {
    if (!_lastUpdateResults) return;
    const items = (_lastUpdateResults.results || [])
        .filter(r => r.status === 'has_updates' && r.new_chapters.length > 0)
        .map(r => ({
            title: r.title,
            url: r.url,
            source: r.source,
            chapters: r.new_chapters
        }));

    if (!items.length) return;
    try {
        await api('/api/favorites/start-update', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({ items })
        });
        $('#updateModal').style.display = 'none';
        navigate('downloads');
    } catch (e) { alert('启动下载失败: ' + (e.message || e)); }
};

// ═══ 浏览器追更下载 (流式ZIP) ═══
$('#updateModalBrowserDl').onclick = async () => {
    if (!_lastUpdateResults) return;
    const items = (_lastUpdateResults.results || [])
        .filter(r => r.status === 'has_updates' && r.new_chapters.length > 0)
        .map(r => ({
            title: r.title,
            url: r.url,
            source: r.source,
            chapters: r.new_chapters
        }));

    if (!items.length) return;

    const btn = $('#updateModalBrowserDl');
    const origText = btn.textContent;
    btn.disabled = true;
    btn.textContent = '打包中...';
    btn.classList.add('downloading');

    try {
        const resp = await fetch('/api/favorites/start-update-zip', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({ items })
        });

        if (!resp.ok) {
            const err = await resp.json().catch(() => ({}));
            throw new Error(err.error || `HTTP ${resp.status}`);
        }

        const reader = resp.body.getReader();
        const chunks = [];
        let received = 0;

        while (true) {
            const { done, value } = await reader.read();
            if (done) break;
            chunks.push(value);
            received += value.length;
            const mb = (received / 1024 / 1024).toFixed(1);
            btn.textContent = `已接收 ${mb} MB`;
        }

        const blob = new Blob(chunks, { type: 'application/zip' });
        const url = URL.createObjectURL(blob);
        const a = document.createElement('a');
        a.href = url;
        const today = new Date().toISOString().slice(0, 10);
        a.download = `追更_${today}.zip`;
        document.body.appendChild(a);
        a.click();
        document.body.removeChild(a);
        URL.revokeObjectURL(url);

        btn.textContent = '下载完成';
        setTimeout(() => {
            btn.textContent = origText;
            btn.classList.remove('downloading');
        }, 3000);
        $('#updateModal').style.display = 'none';
    } catch (e) {
        alert('浏览器下载失败: ' + e.message);
        btn.textContent = origText;
        btn.classList.remove('downloading');
    } finally {
        btn.disabled = false;
    }
};

// Update timeline
async function loadUpdateTimeline() {
    try {
        const log = await api('/api/favorites/update-log');
        const container = $('#updateTimeline');
        const list = $('#updateTimelineList');
        if (!log || !log.length) { container.style.display = 'none'; return; }
        container.style.display = '';
        const SHOW_N = 3;
        const allHtml = log.slice(0, 20).map((e, idx) => {
            let detailsHtml = '';
            if (e.chapter_details && e.chapter_details.length) {
                detailsHtml = '<div class="timeline-details">' + e.chapter_details.map(d => {
                    let rangeText;
                    if (d.count === 1) {
                        rangeText = `\u4e0b\u8f7d\u4e86\u7b2c${esc(d.from)}\u8bdd (1\u7ae0)`;
                    } else {
                        rangeText = `\u7b2c${esc(d.from)}\u8bdd \u2192 \u7b2c${esc(d.to)}\u8bdd (${d.count}\u7ae0)`;
                    }
                    return `<div class="timeline-detail-item">
                        <span class="timeline-detail-title">${esc(d.title)}</span>
                        <span class="timeline-detail-range">${rangeText}</span>
                    </div>`;
                }).join('') + '</div>';
            } else {
                const titles = (e.titles || []).map(t => `<b>${esc(t)}</b>`).join('\u3001');
                detailsHtml = `<span class="timeline-info-legacy">\u2014 ${titles || '\u672a\u77e5'}</span>`;
            }
            const hidden = idx >= SHOW_N ? ' style="display:none"' : '';
            return `<div class="timeline-item" data-collapse-item${hidden}>
                <div class="timeline-row">
                    <span class="timeline-time">${esc(e.time)}</span>
                    <span class="timeline-info">\u8ffd\u66f4 ${e.manga_count} \u90e8\uff0c\u5171 ${e.chapter_count} \u7ae0</span>
                </div>
                ${detailsHtml}
            </div>`;
        }).join('');
        const toggleBtn = log.length > SHOW_N ? `<div class="collapse-toggle" id="timelineToggle">\u5c55\u5f00\u5168\u90e8 (${log.length}\u6761)</div>` : '';
        list.innerHTML = allHtml + toggleBtn;
        const toggle = document.getElementById('timelineToggle');
        if (toggle) {
            let expanded = false;
            toggle.onclick = () => {
                expanded = !expanded;
                list.querySelectorAll('[data-collapse-item]').forEach((el, i) => {
                    if (i >= SHOW_N) el.style.display = expanded ? '' : 'none';
                });
                toggle.textContent = expanded ? '\u6536\u8d77' : `\u5c55\u5f00\u5168\u90e8 (${log.length}\u6761)`;
            };
        }
    } catch (e) { }
}

// Nav badge — check on startup
(async () => {
    try {
        const d = await api('/api/favorites/check-new');
        const badge = $('#favBadge');
        if (d.count > 0) {
            badge.textContent = d.count;
            badge.style.display = '';
        } else {
            badge.style.display = 'none';
        }
    } catch (e) { }
})();

// ═══ DOWNLOADS + READING HISTORY ═══
let _histCache = [];
let _histFilter = 'all';
let _histQuery = '';
let _analyticsTick = 0;
let _readHistCache = [];
let _readHistQuery = '';

function startPoll() {
    stopPoll();
    poll();
    loadDownloadAnalytics();
    loadDownloadHistoryPage();
    dlPoll = setInterval(poll, 1200);
}
function stopPoll() { if (dlPoll) { clearInterval(dlPoll); dlPoll = null; } }

const SL = { Waiting: '等待', Downloading: '下载中', Completed: '完成', Failed: '失败', Paused: '暂停', Cancelled: '取消' };

function _fmtDisk(mb) {
    if (mb == null) return '0';
    if (mb >= 1024) return (mb / 1024).toFixed(1) + ' GB';
    return Math.round(mb) + ' MB';
}
function _fmtSpeed(kbs) {
    if (!kbs || kbs <= 0) return '空闲';
    if (kbs >= 1024) return (kbs / 1024).toFixed(1) + ' MB/s';
    return Math.round(kbs) + ' KB/s';
}

async function poll() {
    try {
        const d = await api('/api/download/status');
        const el = $('#dlTaskList');
        const hint = $('#dlTaskHint');
        if (hint) {
            if (!d.total) hint.textContent = '空闲';
            else hint.textContent = `${d.done || 0} / ${d.total}`;
        }
        if (!d.tasks?.length) {
            el.innerHTML = emptyHtml('&#9647;', '暂无下载任务', '前往漫画详情页选择章节开始下载');
        } else {
            el.innerHTML = d.tasks.map((t, i) => {
                const pct = t.total > 0 ? Math.round(t.progress / t.total * 100) : 0;
                const spd = t.speed > 1024 ? (t.speed / 1024).toFixed(1) + ' MB/s' : (t.speed > 0 ? Math.round(t.speed) + ' KB/s' : '');
                return `<div class="dl-item">
                  <div class="dl-item-main">
                    <span class="dl-name">${esc(t.title)}</span>
                    <span class="dl-status st-${t.status}">${SL[t.status] || t.status}</span>
                  </div>
                  <div class="dl-item-bar">
                    <div class="dl-bar-wrap"><div class="dl-bar" style="width:${pct}%"></div></div>
                    <span class="dl-speed">${spd || (pct + '%')}</span>
                  </div>
                  <div class="dl-actions">${t.status === 'Downloading' ? `<button onclick="pauseTask(${i})" aria-label="暂停" title="暂停">⏸</button>` : ''}${t.status === 'Paused' ? `<button onclick="resumeTask(${i})" aria-label="继续" title="继续">▶</button>` : ''}${['Waiting', 'Downloading', 'Paused'].includes(t.status) ? `<button onclick="cancelTask(${i})" aria-label="取消" title="取消">✕</button>` : ''}</div>
                </div>`;
            }).join('');
        }
        const logs = await api('/api/download/logs');
        renderDlLog(logs || []);
        _analyticsTick = (_analyticsTick + 1) % 5;
        if (_analyticsTick === 0) loadDownloadAnalytics();
        if (d.total > 0 && d.done >= d.total) {
            stopPoll();
            dlPoll = setInterval(poll, 5000);
            loadDownloadAnalytics();
            loadDownloadHistoryPage();
        }
    } catch (e) { /* silent */ }
}

let _dlLogAutoScroll = true;
let _dlLogCache = [];

function renderDlLog(logs) {
    const le = $('#dlLog');
    if (!le) return;
    _dlLogCache = Array.isArray(logs) ? logs : [];
    const atBottom = le.scrollHeight - le.scrollTop - le.clientHeight < 48;
    le.innerHTML = _dlLogCache.length
        ? _dlLogCache.map(l => `<div class="dl-log-line">${esc(l)}</div>`).join('')
        : '<div class="dl-log-empty">暂无日志</div>';
    if (_dlLogAutoScroll || atBottom) {
        le.scrollTop = le.scrollHeight;
    }
}

function setDlLogLock(on) {
    _dlLogAutoScroll = !!on;
    const btn = $('#dlLogLockBtn');
    if (!btn) return;
    btn.classList.toggle('is-on', _dlLogAutoScroll);
    btn.setAttribute('aria-pressed', _dlLogAutoScroll ? 'true' : 'false');
    btn.title = _dlLogAutoScroll ? '自动滚动已开（点按锁定位置）' : '已锁定滚动位置（点按恢复跟随）';
}

(function bindDlLogTools() {
    const topBtn = $('#dlLogScrollTop');
    const botBtn = $('#dlLogScrollBottom');
    const lockBtn = $('#dlLogLockBtn');
    const copyBtn = $('#dlLogCopyBtn');
    const clearBtn = $('#dlLogClearBtn');
    const le = () => $('#dlLog');
    if (topBtn) topBtn.onclick = () => { const el = le(); if (el) el.scrollTop = 0; };
    if (botBtn) botBtn.onclick = () => { const el = le(); if (el) el.scrollTop = el.scrollHeight; };
    if (lockBtn) lockBtn.onclick = () => setDlLogLock(!_dlLogAutoScroll);
    if (copyBtn) {
        copyBtn.onclick = async () => {
            const text = (_dlLogCache || []).join('\n');
            try {
                if (navigator.clipboard && navigator.clipboard.writeText) {
                    await navigator.clipboard.writeText(text || '');
                } else {
                    const ta = document.createElement('textarea');
                    ta.value = text || '';
                    document.body.appendChild(ta);
                    ta.select();
                    document.execCommand('copy');
                    document.body.removeChild(ta);
                }
                copyBtn.classList.add('is-ok');
                setTimeout(() => copyBtn.classList.remove('is-ok'), 1200);
            } catch (e) {
                alert('复制失败');
            }
        };
    }
    if (clearBtn) {
        clearBtn.onclick = () => {
            _dlLogCache = [];
            const el = le();
            if (el) el.innerHTML = '<div class="dl-log-empty">已清空显示（新日志到来会继续追加）</div>';
        };
    }
    setDlLogLock(true);
})();

async function loadDownloadAnalytics() {
    const lineEl = $('#dlLineChart');
    if (!lineEl) return;
    try {
        const a = await api('/api/download/analytics');
        const k = a.kpi || {};
        const setTxt = (id, v) => { const n = $(id); if (n) n.textContent = v; };
        setTxt('#kpiActive', String(k.active_tasks ?? 0));
        setTxt('#kpiSpeed', k.live_speed_kbs > 0 ? _fmtSpeed(k.live_speed_kbs) : '空闲');
        setTxt('#kpiSessions', String(k.sessions ?? 0));
        setTxt('#kpiChapters', String(k.chapters ?? 0));
        setTxt('#kpiDisk', _fmtDisk(k.disk_mb));
        setTxt('#kpiManga', `${k.manga_on_disk ?? 0} 部`);
        renderDlLineChart(a.timeline || []);
        renderDlPieChart(a.type_pie || []);
        renderDlBarChart(a.sources || []);
    } catch (e) { /* silent */ }
}

function renderDlLineChart(timeline) {
    const host = $('#dlLineChart');
    if (!host) return;
    const vals = timeline.map(t => t.chapters || 0);
    const maxV = Math.max(1, ...vals);
    const W = 560, H = 148;
    const pad = { l: 32, r: 10, t: 12, b: 24 };
    const iw = W - pad.l - pad.r, ih = H - pad.t - pad.b;
    const n = Math.max(1, timeline.length);
    const xAt = i => pad.l + (n === 1 ? iw / 2 : (i / (n - 1)) * iw);
    const yAt = v => pad.t + ih - (v / maxV) * ih;
    const pts = timeline.map((t, i) => `${xAt(i).toFixed(1)},${yAt(t.chapters || 0).toFixed(1)}`);
    const areaPts = `${pad.l},${pad.t + ih} ${pts.join(' ')} ${pad.l + iw},${pad.t + ih}`;
    const ticks = [0, Math.round(maxV / 2), maxV];
    const grid = ticks.map(v => {
        const y = yAt(v);
        return `<line x1="${pad.l}" y1="${y}" x2="${pad.l + iw}" y2="${y}" class="dl-grid"/><text x="${pad.l - 5}" y="${y + 3}" text-anchor="end" class="dl-axis">${v}</text>`;
    }).join('');
    const labelsIdx = n <= 3 ? [...Array(n).keys()] : [0, Math.floor((n - 1) / 2), n - 1];
    const xLabels = labelsIdx.map(i => {
        const t = timeline[i];
        return `<text x="${xAt(i)}" y="${H - 6}" text-anchor="middle" class="dl-axis">${esc(t.label || '')}</text>`;
    }).join('');
    const dots = timeline.map((t, i) => {
        if (!(t.chapters > 0) && i !== n - 1) return '';
        return `<circle cx="${xAt(i)}" cy="${yAt(t.chapters || 0)}" r="3" class="dl-dot"><title>${esc(t.date)}: ${t.chapters} 章</title></circle>`;
    }).join('');
    host.innerHTML = `<svg viewBox="0 0 ${W} ${H}" class="dl-svg" preserveAspectRatio="none" role="presentation">${grid}<polygon points="${areaPts}" class="dl-area"/><polyline points="${pts.join(' ')}" class="dl-line" fill="none"/>${dots}${xLabels}</svg>`;
}

function renderDlPieChart(slices) {
    const host = $('#dlPieChart');
    const legend = $('#dlPieLegend');
    if (!host) return;
    const total = slices.reduce((s, x) => s + (x.value || 0), 0);
    const colors = {
        manual: 'var(--accent-fill)',
        update: 'var(--success-fill)',
        other: 'var(--text4)',
    };
    if (!total) {
        host.innerHTML = `<div class="dl-chart-empty">暂无</div>`;
        if (legend) legend.innerHTML = '';
        return;
    }
    const R = 42, CX = 52, CY = 52, IR = 24;
    let ang = -Math.PI / 2;
    const arcs = [];
    slices.forEach(sl => {
        const v = sl.value || 0;
        if (v <= 0) return;
        const sweep = (v / total) * Math.PI * 2;
        const a0 = ang, a1 = ang + sweep;
        ang = a1;
        const large = sweep > Math.PI ? 1 : 0;
        const x0 = CX + R * Math.cos(a0), y0 = CY + R * Math.sin(a0);
        const x1 = CX + R * Math.cos(a1), y1 = CY + R * Math.sin(a1);
        const xi0 = CX + IR * Math.cos(a1), yi0 = CY + IR * Math.sin(a1);
        const xi1 = CX + IR * Math.cos(a0), yi1 = CY + IR * Math.sin(a0);
        const d = `M ${x0} ${y0} A ${R} ${R} 0 ${large} 1 ${x1} ${y1} L ${xi0} ${yi0} A ${IR} ${IR} 0 ${large} 0 ${xi1} ${yi1} Z`;
        const fill = colors[sl.key] || colors.other;
        arcs.push(`<path d="${d}" fill="${fill}"><title>${esc(sl.label)}: ${v}</title></path>`);
    });
    host.innerHTML = `<svg viewBox="0 0 104 104" class="dl-pie-svg" role="presentation">${arcs.join('')}<circle cx="${CX}" cy="${CY}" r="${IR - 1}" class="dl-pie-hole"/><text x="${CX}" y="${CY + 4}" text-anchor="middle" class="dl-pie-total">${total}</text></svg>`;
    if (legend) {
        legend.innerHTML = slices.map(sl => {
            const pct = total ? Math.round((sl.value || 0) / total * 100) : 0;
            return `<li><span class="dl-leg-swatch" data-k="${esc(sl.key)}"></span><span>${esc(sl.label)}</span><strong>${sl.value || 0}</strong><em>${pct}%</em></li>`;
        }).join('');
    }
}

function renderDlBarChart(sources) {
    const host = $('#dlBarChart');
    if (!host) return;
    if (!sources.length) {
        host.innerHTML = `<div class="dl-chart-empty">暂无</div>`;
        return;
    }
    const maxV = Math.max(1, ...sources.map(s => s.chapters || 0));
    host.innerHTML = `<div class="dl-bars">${sources.slice(0, 6).map(s => {
        const pct = Math.max(4, Math.round((s.chapters || 0) / maxV * 100));
        return `<div class="dl-bar-row">
          <span class="dl-bar-name" title="${esc(s.name)}">${esc(s.name)}</span>
          <div class="dl-bar-track"><div class="dl-bar-fill" style="width:${pct}%"></div></div>
          <span class="dl-bar-val">${s.chapters || 0}</span>
        </div>`;
    }).join('')}</div>`;
}

async function pauseTask(i) { await api(`/api/download/pause/${i}`, { method: 'POST' }); }
async function resumeTask(i) { await api(`/api/download/resume/${i}`, { method: 'POST' }); }
async function cancelTask(i) { await api(`/api/download/cancel/${i}`, { method: 'POST' }); }
const _cancelAll = $('#cancelAllBtn');
if (_cancelAll) _cancelAll.onclick = async () => { if (confirm('取消全部？')) await api('/api/download/cancel_all', { method: 'POST' }); };

// ── 下载记录（仍在下载页内，统一分页器） ──
const HIST_PAGE_SIZE = 10;
let _histPage = 1;

function _histRangeText(e) {
    if (e.count === 1) return `第${esc(e.from_chapter)}话 · 1章`;
    return `第${esc(e.from_chapter)}–${esc(e.to_chapter)}话 · ${e.count || 0}章`;
}

function _filterHist(log) {
    const q = (_histQuery || '').trim().toLowerCase();
    return (log || []).filter(e => {
        if (_histFilter !== 'all' && (e.type || 'manual') !== _histFilter) return false;
        if (!q) return true;
        const hay = `${e.manga_title || ''} ${e.source || ''}`.toLowerCase();
        return hay.includes(q);
    });
}

function renderHistoryList(log, page) {
    const list = $('#dlHistoryList');
    if (!list) return;
    const filtered = _filterHist(log);
    const total = filtered.length;
    const totalPages = Math.max(1, Math.ceil(total / HIST_PAGE_SIZE) || 1);
    _histPage = Math.min(Math.max(1, page || _histPage || 1), totalPages);
    const start = (_histPage - 1) * HIST_PAGE_SIZE;
    const slice = filtered.slice(start, start + HIST_PAGE_SIZE);

    const countEl = $('#histCount');
    if (countEl) countEl.textContent = `${total} 条`;

    if (!total) {
        list.innerHTML = emptyHtml('&#9634;', (_histQuery || _histFilter !== 'all') ? '无匹配记录' : '暂无下载记录',
            (_histQuery || _histFilter !== 'all') ? '试试其它关键词或筛选' : '完成服务端下载或浏览器 ZIP 后会出现在这里');
        renderPager('dlHistoryPager', { page: 1, total_pages: 1, has_next: false }, () => {}, { noScroll: true });
        return;
    }

    let lastDate = '';
    list.innerHTML = slice.map(e => {
        const dateStr = e.time ? e.time.split(' ')[0] : '';
        const timeStr = e.time ? e.time.split(' ')[1] || '' : '';
        let dateSep = '';
        if (dateStr !== lastDate) {
            lastDate = dateStr;
            dateSep = `<div class="dl-history-date">${esc(dateStr)}</div>`;
        }
        const typeCls = e.type === 'update' ? 'dl-type-update' : 'dl-type-manual';
        const typeLabel = e.type === 'update' ? '追更' : '手动';
        return `${dateSep}<div class="dl-history-item">
            <span class="dl-history-time">${esc(timeStr)}</span>
            <div class="dl-history-body">
                <div class="dl-history-title-row">
                    <span class="dl-history-title">${esc(e.manga_title || '')}</span>
                    <span class="dl-history-source">${esc(e.source || '')}</span>
                </div>
                <div class="dl-history-range">${_histRangeText(e)}</div>
            </div>
            <span class="dl-history-type ${typeCls}">${typeLabel}</span>
        </div>`;
    }).join('');

    renderPager('dlHistoryPager', {
        page: _histPage,
        total_pages: totalPages,
        has_next: _histPage < totalPages,
    }, (p) => {
        _histPage = p;
        renderHistoryList(_histCache, p);
        const panel = document.querySelector('.dl-panel-history');
        if (panel) panel.scrollIntoView({ behavior: 'smooth', block: 'nearest' });
    }, { noScroll: true });
}

async function loadDownloadHistoryPage() {
    try {
        _histCache = await api('/api/download/history') || [];
        renderHistoryList(_histCache, _histPage);
    } catch (e) {
        const list = $('#dlHistoryList');
        if (list) list.innerHTML = emptyHtml('!', '加载失败', '请稍后重试');
    }
}
function loadDownloadHistory() { return loadDownloadHistoryPage(); }

const _clearHist = $('#clearHistoryBtn');
if (_clearHist) {
    _clearHist.onclick = async () => {
        if (!confirm('确定清空所有下载记录？')) return;
        await api('/api/download/history/clear', { method: 'POST' });
        _histCache = [];
        _histPage = 1;
        renderHistoryList(_histCache, 1);
        loadDownloadAnalytics();
    };
}
const _histRefresh = $('#histRefreshBtn');
if (_histRefresh) _histRefresh.onclick = () => loadDownloadHistoryPage();

const _histSearch = $('#histSearch');
if (_histSearch) {
    let t = null;
    _histSearch.addEventListener('input', () => {
        clearTimeout(t);
        t = setTimeout(() => {
            _histQuery = _histSearch.value || '';
            _histPage = 1;
            renderHistoryList(_histCache, 1);
        }, 120);
    });
}
$$('.hist-filter').forEach(btn => {
    btn.onclick = () => {
        _histFilter = btn.dataset.type || 'all';
        $$('.hist-filter').forEach(b => b.classList.toggle('active', b === btn));
        _histPage = 1;
        renderHistoryList(_histCache, 1);
    };
});

// ── 观看历史页 ──
function _relTime(ts) {
    if (!ts) return '';
    try {
        const [d, t] = ts.split(' ');
        const parts = d.split('-').map(Number);
        const tp = (t || '00:00').split(':').map(Number);
        const then = new Date(parts[0], parts[1] - 1, parts[2], tp[0] || 0, tp[1] || 0);
        const diff = Math.max(0, Date.now() - then.getTime());
        const m = Math.floor(diff / 60000);
        if (m < 1) return '刚刚';
        if (m < 60) return `${m} 分钟前`;
        const h = Math.floor(m / 60);
        if (h < 24) return `${h} 小时前`;
        const day = Math.floor(h / 24);
        if (day < 7) return `${day} 天前`;
        return ts;
    } catch (e) { return ts; }
}

function renderReadingHistory(list) {
    const grid = $('#readHistGrid');
    if (!grid) return;
    const q = (_readHistQuery || '').trim().toLowerCase();
    const filtered = (list || []).filter(e => {
        if (!q) return true;
        return `${e.manga_title || ''} ${e.source || ''} ${e.chapter_title || ''}`.toLowerCase().includes(q);
    });
    const countEl = $('#readHistCount');
    if (countEl) countEl.textContent = `${filtered.length} 部`;
    if (!filtered.length) {
        grid.innerHTML = emptyHtml('&#9634;', q ? '无匹配记录' : '暂无观看记录',
            q ? '试试其它关键词' : '打开任意章节在线阅读后会出现在这里');
        return;
    }
    grid.innerHTML = filtered.map(e => {
        const cover = e.cover ? proxyUrl(e.cover) : '';
        return `<div class="manga-card result-card read-hist-card"
            data-url="${escA(e.manga_url || '')}"
            data-source="${escA(e.source || '')}"
            data-title="${escA(e.manga_title || '')}"
            data-cover="${escA(e.cover || '')}"
            data-ch-url="${escA(e.chapter_url || '')}"
            data-ch-title="${escA(e.chapter_title || '')}">
            ${cover ? `<img src="${cover}" alt="" loading="lazy">` : `<div class="read-hist-cover-ph">M</div>`}
            <div class="card-body">
                <div class="card-title">${esc(e.manga_title || '未知')}</div>
                <div class="card-badges">
                    <span class="badge badge-source">${esc(e.source || '')}</span>
                </div>
                <div class="read-hist-meta">
                    <span class="read-hist-ch">${esc(e.chapter_title || '继续阅读')}</span>
                    <span class="read-hist-time">${esc(_relTime(e.time))}</span>
                </div>
            </div>
            <button type="button" class="read-hist-remove" data-url="${escA(e.manga_url || '')}" title="移除" aria-label="移除">×</button>
        </div>`;
    }).join('');

    grid.querySelectorAll('.read-hist-card').forEach(c => {
        c.addEventListener('click', async (ev) => {
            if (ev.target.closest('.read-hist-remove')) return;
            const m = {
                title: c.dataset.title,
                url: c.dataset.url,
                cover: c.dataset.cover,
                _source: c.dataset.source,
            };
            const chUrl = c.dataset.chUrl || '';
            const chTitle = c.dataset.chTitle || '';
            await openDetail(m);
            // 有上次章节时直接续读
            if (chUrl && currentManga) {
                try { openReader(chUrl, chTitle); } catch (e) { /* ignore */ }
            }
        });
    });
    grid.querySelectorAll('.read-hist-remove').forEach(btn => {
        btn.onclick = async (ev) => {
            ev.stopPropagation();
            const url = btn.dataset.url;
            await api('/api/reading/history/remove', {
                method: 'POST',
                headers: { 'Content-Type': 'application/json' },
                body: JSON.stringify({ manga_url: url }),
            });
            _readHistCache = _readHistCache.filter(x => x.manga_url !== url);
            renderReadingHistory(_readHistCache);
        };
    });
}

async function loadReadingHistoryPage() {
    const grid = $('#readHistGrid');
    try {
        const data = await api('/api/reading/history');
        _readHistCache = Array.isArray(data) ? data : [];
        renderReadingHistory(_readHistCache);
    } catch (e) {
        console.warn('reading history load failed', e);
        if (grid) {
            const msg = (e && e.message && /404|API 404/.test(e.message))
                ? '接口不可用，请重启服务后刷新页面'
                : '请稍后重试或刷新页面';
            grid.innerHTML = emptyHtml('!', '加载失败', msg);
        }
    }
}

const _readRefresh = $('#readHistRefreshBtn');
if (_readRefresh) _readRefresh.onclick = () => loadReadingHistoryPage();
const _clearRead = $('#clearReadHistoryBtn');
if (_clearRead) {
    _clearRead.onclick = async () => {
        if (!confirm('确定清空全部观看历史？')) return;
        await api('/api/reading/history/clear', { method: 'POST' });
        _readHistCache = [];
        renderReadingHistory(_readHistCache);
    };
}
const _readSearch = $('#readHistSearch');
if (_readSearch) {
    let rt = null;
    _readSearch.addEventListener('input', () => {
        clearTimeout(rt);
        rt = setTimeout(() => {
            _readHistQuery = _readSearch.value || '';
            renderReadingHistory(_readHistCache);
        }, 120);
    });
}

// ═══ SETTINGS ═══
/** 内存中的翻译配置（GET 脱敏，无 key 明文） */
let _translateConfig = null;

const TRANSLATE_LANG_PRESETS = ['zh-Hans', 'zh-Hant', 'en', 'ja', 'ko', 'vi'];

function _syncTranslateLangUi(lang) {
    const sel = $('#cfgTranslateLang');
    const custom = $('#cfgTranslateLangCustom');
    if (!sel) return;
    const v = String(lang || 'zh-Hans');
    if (TRANSLATE_LANG_PRESETS.includes(v)) {
        sel.value = v;
        if (custom) {
            custom.style.display = 'none';
            custom.value = '';
        }
    } else {
        sel.value = 'custom';
        if (custom) {
            custom.style.display = '';
            custom.value = v;
        }
    }
}

function _readTranslateLangFromUi() {
    const sel = $('#cfgTranslateLang');
    if (!sel) return 'zh-Hans';
    if (sel.value === 'custom') {
        const custom = ($('#cfgTranslateLangCustom')?.value || '').trim();
        return custom || 'zh-Hans';
    }
    return sel.value || 'zh-Hans';
}

async function loadTranslateConfig() {
    try {
        const c = await api('/api/translate/config');
        _translateConfig = c;
        const en = $('#cfgTranslateEnabled');
        if (en) en.checked = !!c.enabled;
        const base = $('#cfgTranslateApiBase');
        if (base) base.value = c.api_base || '';
        const model = $('#cfgTranslateModel');
        if (model) model.value = c.model || '';
        const keyEl = $('#cfgTranslateApiKey');
        if (keyEl) {
            keyEl.value = '';
            keyEl.placeholder = c.api_key_set ? '已设置（留空不修改）' : '留空表示不修改';
        }
        const keyHint = $('#cfgTranslateKeyHint');
        if (keyHint) keyHint.textContent = c.api_key_set ? '密钥已保存（GET 不回显明文）' : '未设置密钥';
        _syncTranslateLangUi(c.target_lang || 'zh-Hans');
        const mode = $('#cfgTranslateMode');
        if (mode) mode.value = (c.mode === 'text' ? 'text' : 'overlay');
        const conc = $('#cfgTranslateConcurrency');
        if (conc) conc.value = Math.min(4, Math.max(1, parseInt(c.concurrency, 10) || 2));
        const timeout = $('#cfgTranslateTimeout');
        if (timeout) timeout.value = Math.min(180, Math.max(10, parseInt(c.timeout_sec, 10) || 45));
        const extra = $('#cfgTranslateExtraBody');
        if (extra) extra.value = c.extra_body || '';
        return c;
    } catch (e) {
        _translateConfig = null;
        return null;
    }
}

async function saveTranslateConfig() {
    const body = {
        enabled: !!($('#cfgTranslateEnabled') && $('#cfgTranslateEnabled').checked),
        api_base: ($('#cfgTranslateApiBase')?.value || '').trim(),
        model: ($('#cfgTranslateModel')?.value || '').trim(),
        target_lang: _readTranslateLangFromUi(),
        mode: ($('#cfgTranslateMode')?.value === 'text') ? 'text' : 'overlay',
        concurrency: Math.min(4, Math.max(1, parseInt($('#cfgTranslateConcurrency')?.value, 10) || 2)),
        timeout_sec: Math.min(180, Math.max(10, parseInt($('#cfgTranslateTimeout')?.value, 10) || 45)),
        extra_body: ($('#cfgTranslateExtraBody')?.value || '').trim(),
    };
    const keyVal = ($('#cfgTranslateApiKey')?.value || '').trim();
    // 空串 = 不修改；显式 "__CLEAR__" 可清除（输入框不暴露，用户清空密钥可另走接口）
    if (keyVal) body.api_key = keyVal;
    const c = await api('/api/translate/config', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(body),
    });
    _translateConfig = c;
    const keyEl = $('#cfgTranslateApiKey');
    if (keyEl) {
        keyEl.value = '';
        keyEl.placeholder = c.api_key_set ? '已设置（留空不修改）' : '留空表示不修改';
    }
    const keyHint = $('#cfgTranslateKeyHint');
    if (keyHint) keyHint.textContent = c.api_key_set ? '密钥已保存（GET 不回显明文）' : '未设置密钥';
    // 阅读器已打开时，按最新开关刷新悬浮球显隐
    try {
        const overlay = $('#readerOverlay');
        if (overlay && overlay.style.display !== 'none' && typeof ensureTranslateFab === 'function') {
            ensureTranslateFab();
        }
    } catch (e) { }
    return c;
}

async function loadConfig() {
    try {
        const c = await api('/api/config');
        $('#cfgDir').value = c.download_dir || '';
        // 与 config.py DEFAULTS / 设置页提示一致：章节 80、图片 500
        $('#cfgChConc').value = c.chapter_concurrency || 80;
        $('#cfgImgConc').value = c.image_concurrency || 500;
        setDropdownValue('cfgProxyMode', c.proxy_mode || 'none');
        $('#cfgProxyHost').value = c.proxy_host || '';
        $('#cfgProxyPort').value = c.proxy_port || '';
        const dedupeEl = $('#cfgListingDedupe');
        if (dedupeEl) dedupeEl.checked = c.listing_dedupe !== false;
    } catch (e) { }
    // 翻译配置独立接口，失败不阻断主设置
    await loadTranslateConfig();
}
$('#saveConfig').onclick = async () => {
    const dedupeEl = $('#cfgListingDedupe');
    try {
        await api('/api/config', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({
                download_dir: $('#cfgDir').value,
                chapter_concurrency: parseInt($('#cfgChConc').value) || 80,
                image_concurrency: parseInt($('#cfgImgConc').value) || 500,
                proxy_mode: getDropdownValue('cfgProxyMode') || 'none',
                proxy_host: $('#cfgProxyHost').value,
                proxy_port: $('#cfgProxyPort').value,
                listing_dedupe: dedupeEl ? !!dedupeEl.checked : true,
            }),
        });
        await saveTranslateConfig();
        showSaveToast();
    } catch (e) {
        alert('保存失败：' + (e.message || e));
        return;
    }
    // 去重开关影响热门/新作：清前端缓存并重载第 1 页
    try {
        if (typeof _popularCache === 'object') {
            Object.keys(_popularCache).forEach(k => delete _popularCache[k]);
            Object.keys(_popularTs || {}).forEach(k => delete _popularTs[k]);
        }
        if (typeof _latestCache === 'object') {
            Object.keys(_latestCache).forEach(k => delete _latestCache[k]);
            Object.keys(_latestTs || {}).forEach(k => delete _latestTs[k]);
        }
        if (typeof loadPopular === 'function') loadPopular(1);
        if (typeof loadLatest === 'function') loadLatest(1);
    } catch (e) { }
};

// 目标语言：选「自定义」时显示输入框
(function bindTranslateLangSelect() {
    const sel = $('#cfgTranslateLang');
    if (!sel) return;
    sel.addEventListener('change', () => {
        const custom = $('#cfgTranslateLangCustom');
        if (!custom) return;
        custom.style.display = sel.value === 'custom' ? '' : 'none';
        if (sel.value !== 'custom') custom.value = '';
    });
})();

// 测试连接 / 清缓存
const _translateTestBtn = $('#translateTestBtn');
if (_translateTestBtn) {
    _translateTestBtn.onclick = async () => {
        const hint = $('#translateActionHint');
        if (hint) hint.textContent = '测试中…';
        try {
            // 先把当前表单写入（密钥留空则不改），再测连
            await saveTranslateConfig();
            const r = await api('/api/translate/test', {
                method: 'POST',
                headers: { 'Content-Type': 'application/json' },
                body: '{}',
            });
            if (hint) hint.textContent = (r && r.message) ? r.message : '连接成功';
        } catch (e) {
            if (hint) hint.textContent = '失败：' + (e.message || e);
        }
    };
}
const _translateClearCacheBtn = $('#translateClearCacheBtn');
if (_translateClearCacheBtn) {
    _translateClearCacheBtn.onclick = async () => {
        if (!confirm('确定清空全部翻译缓存？此操作不可撤销。')) return;
        const hint = $('#translateActionHint');
        if (hint) hint.textContent = '清理中…';
        try {
            const r = await api('/api/translate/cache/clear', {
                method: 'POST',
                headers: { 'Content-Type': 'application/json' },
                body: JSON.stringify({ all: true }),
            });
            if (hint) hint.textContent = (r && r.message) ? r.message : '缓存已清空';
        } catch (e) {
            if (hint) hint.textContent = '失败：' + (e.message || e);
        }
    };
}

// 保存成功提示：绿色 ✓ 消息条，2 秒后淡出
let _saveToastTimer = null;
function showSaveToast() {
    const toast = $('#saveToast');
    if (!toast) return;
    clearTimeout(_saveToastTimer);
    toast.style.display = '';
    toast.style.opacity = '1';
    _saveToastTimer = setTimeout(() => {
        toast.style.opacity = '0';
        setTimeout(() => { toast.style.display = 'none'; }, 300);
    }, 2000);
}
// ═══ 主题：跟随系统 / 浅色 / 深色（导航栏弹层） ═══
let _themeMediaQuery = window.matchMedia('(prefers-color-scheme: dark)');
let _autoThemeListenerAttached = false;

function _applyThemeVisual(isDark) {
    if (isDark) document.body.setAttribute('data-theme', 'dark'); else document.body.removeAttribute('data-theme');
}
function _onSystemThemeChange(e) { _applyThemeVisual(e.matches); }

// 应用主题（不写后端，供初始化加载时使用）
function _applyTheme(t) {
    $('#themeAuto').classList.toggle('active', t === 'auto');
    $('#themeLight').classList.toggle('active', t === 'light');
    $('#themeDark').classList.toggle('active', t === 'dark');
    if (t === 'auto') {
        _applyThemeVisual(_themeMediaQuery.matches);
        if (!_autoThemeListenerAttached) { _themeMediaQuery.addEventListener('change', _onSystemThemeChange); _autoThemeListenerAttached = true; }
    } else {
        if (_autoThemeListenerAttached) { _themeMediaQuery.removeEventListener('change', _onSystemThemeChange); _autoThemeListenerAttached = false; }
        _applyThemeVisual(t === 'dark');
    }
}

$('#themeAuto').onclick = () => setTheme('auto');
$('#themeDark').onclick = () => setTheme('dark');
$('#themeLight').onclick = () => setTheme('light');
async function setTheme(t) {
    _applyTheme(t);
    await api('/api/config', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ theme: t }) });
}

// 导航栏「外观设置」弹层
$('#prefsBtn').onclick = (e) => {
    e.stopPropagation();
    const pop = $('#prefsPopover');
    const isOpen = pop.style.display !== 'none';
    pop.style.display = isOpen ? 'none' : '';
    $('#prefsBtn').classList.toggle('active', !isOpen);
};
document.addEventListener('click', (e) => {
    const pop = $('#prefsPopover');
    const btn = $('#prefsBtn');
    if (pop.style.display !== 'none' && !pop.contains(e.target) && !btn.contains(e.target)) {
        pop.style.display = 'none';
        btn.classList.remove('active');
    }
});
$('#refreshHealthBtn').onclick = async () => {
    $('#healthList').innerHTML = '<div class="loading"><div class="spinner"></div><span>检测中...</span></div>';
    try {
        const d = await api('/api/source-health');
        $('#healthList').innerHTML = d.map(r => {
            const dot = r.status === 'online' ? 'online' : 'offline';
            const dotSymbol = r.status === 'online' ? '✓' : '✗';
            let label, badge;
            if (r.status !== 'online') {
                label = '离线'; badge = '<span class="health-badge-offline">✗ 离线</span>';
            } else if (r.grade === 'fast') {
                label = `${r.latency_ms}ms`; badge = '<span class="health-badge-fast">✓ 快</span>';
            } else if (r.grade === 'medium') {
                label = `${r.latency_ms}ms`; badge = '<span class="health-badge-mid">⚠ 中</span>';
            } else {
                label = `${r.latency_ms}ms`; badge = '<span class="health-badge-slow">✗ 慢</span>';
            }
            return `<div class="health-row"><span class="health-dot ${dot}">${dotSymbol}</span><span class="health-name">${r.icon} ${esc(r.source)}</span><span class="health-ms">${label}</span>${badge}</div>`;
        }).join('');
    } catch (e) { $('#healthList').innerHTML = '<div>检测失败</div>'; }
};

// 设置页：左侧锚点导航 — 点击滚动到对应分组卡片，滚动时高亮当前分组
(function initSettingsNav() {
    const nav = $('#settingsNav');
    if (!nav) return;
    const items = Array.from(nav.querySelectorAll('.settings-nav-item'));
    if (!items.length) return;

    let lockUntil = 0;

    const setActive = (id) => {
        items.forEach(b => b.classList.toggle('active', b.dataset.target === id));
        // 窄屏横向 chips：把当前项滚进可见区
        const activeBtn = items.find(b => b.dataset.target === id);
        if (activeBtn && nav.scrollWidth > nav.clientWidth) {
            try {
                activeBtn.scrollIntoView({ behavior: 'smooth', inline: 'center', block: 'nearest' });
            } catch (e) { /* ignore */ }
        }
    };

    const scrollOffset = () => {
        // 顶栏实际高度 + 一点余量；窄屏再加横向 chips
        const topnav = document.querySelector('.topnav');
        const th = topnav ? topnav.getBoundingClientRect().height : 56;
        const chips = window.matchMedia('(max-width: 1024px)').matches ? (nav.offsetHeight || 48) : 0;
        return th + chips + 12;
    };

    const scrollToSection = (el) => {
        const top = window.scrollY + el.getBoundingClientRect().top - scrollOffset();
        window.scrollTo({ top: Math.max(0, top), behavior: 'smooth' });
    };

    const pickActiveFromViewport = () => {
        if (Date.now() < lockUntil) return;

        // 接近文档底部时，强制高亮最后一个仍在视口内/之上的分组
        const doc = document.documentElement;
        const nearBottom = (window.scrollY + window.innerHeight) >= (doc.scrollHeight - 48);
        if (nearBottom) {
            for (let i = items.length - 1; i >= 0; i--) {
                const el = document.getElementById(items[i].dataset.target);
                if (el && el.getBoundingClientRect().top < window.innerHeight) {
                    setActive(items[i].dataset.target);
                    return;
                }
            }
        }

        const marker = scrollOffset() + 8;
        let bestId = null;
        let bestTop = -Infinity;
        items.forEach(b => {
            const el = document.getElementById(b.dataset.target);
            if (!el) return;
            const top = el.getBoundingClientRect().top;
            // 选「顶边已越过或贴近 marker」中最靠下的那个
            if (top - marker <= 24 && top > bestTop) {
                bestTop = top;
                bestId = b.dataset.target;
            }
        });
        if (!bestId) {
            // 仍在第一块上方：高亮第一项
            bestId = items[0].dataset.target;
        }
        setActive(bestId);
    };

    items.forEach(btn => {
        btn.onclick = () => {
            const target = document.getElementById(btn.dataset.target);
            if (!target) return;
            setActive(btn.dataset.target);
            // 点击后短暂锁定，避免 smooth scroll 过程中抢焦点
            lockUntil = Date.now() + 900;
            scrollToSection(target);
        };
    });

    window.addEventListener('scroll', pickActiveFromViewport, { passive: true });
    window.addEventListener('resize', pickActiveFromViewport, { passive: true });
    // 进入设置页时校正一次
    pickActiveFromViewport();
})();

// ═══ CROSS-SOURCE ═══
async function loadCrossSource(title, currentSource, currentChCount) {
    const panel = $('#sourcePanel');
    const list = $('#sourceList');
    const status = $('#sourcePanelStatus');
    const fab = $('#sourceFab');
    const badge = $('#sourceFabBadge');

    fab.style.display = '';
    fab.classList.add('detecting');
    fab.classList.remove('active');
    panel.style.display = 'none';
    badge.textContent = '···';
    status.textContent = '检测中...';
    list.innerHTML = `
      <div class="src-row is-current">
        <span class="src-dot" aria-hidden="true"></span>
        <div class="src-main">
          <div class="src-name-row">
            <span class="src-name">${esc(currentSource)}</span>
            <span class="src-pill src-pill-current">当前</span>
          </div>
          <div class="src-meta"><span>${currentChCount} 章</span></div>
        </div>
      </div>`;

    try {
        const d = await api(`/api/cross-source?title=${encodeURIComponent(title)}&current_source=${encodeURIComponent(currentSource)}`);
        const rows = d.results || [];
        const matched = rows.filter(r => r.match);
        const unmatched = rows.filter(r => !r.match);

        let recommended = null;
        if (matched.length > 0) {
            recommended = matched.reduce((a, b) => {
                if (b.chapter_count > a.chapter_count) return b;
                if (b.chapter_count === a.chapter_count && b.latency_ms < a.latency_ms) return b;
                return a;
            });
        }

        const extIco = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M10 6H6a2 2 0 0 0-2 2v10a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2v-4M14 4h6v6M10 14 20 4" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/></svg>';

        let html = `
      <div class="src-row is-current">
        <span class="src-dot" aria-hidden="true"></span>
        <div class="src-main">
          <div class="src-name-row">
            <span class="src-name">${esc(currentSource)}</span>
            <span class="src-pill src-pill-current">当前</span>
          </div>
          <div class="src-meta"><span>${currentChCount} 章</span></div>
        </div>
      </div>`;

        matched.forEach(r => {
            const speedClass = r.latency_ms < 1000 ? 'speed-fast' : r.latency_ms < 3000 ? 'speed-mid' : 'speed-slow';
            const isBest = recommended && recommended.source === r.source;
            html += `
      <div class="src-row${isBest ? ' is-best' : ''}">
        <span class="src-dot" aria-hidden="true"></span>
        <div class="src-main">
          <div class="src-name-row">
            <span class="src-name">${esc(r.source)}</span>
            ${isBest ? '<span class="src-pill src-pill-best">推荐</span>' : ''}
          </div>
          <div class="src-meta">
            <span class="src-speed ${speedClass}">${r.latency_ms}ms</span>
            <span>${r.chapter_count ? r.chapter_count + ' 章' : '—'}</span>
          </div>
        </div>
        <div class="src-actions">
          <button type="button" class="src-btn source-btn-switch"
            data-url="${escA(r.match.url)}" data-source="${escA(r.source)}"
            data-cover="${escA(r.match.cover)}" data-title="${escA(r.match.title)}">切换</button>
          <a class="src-link source-btn-link" href="${escA(r.match.url)}" target="_blank" rel="noopener" title="在 ${esc(r.source)} 打开">${extIco}</a>
        </div>
      </div>`;
        });

        if (unmatched.length > 0) {
            html += `<div class="src-unmatched-head">未匹配</div><div class="src-unmatched">`;
            unmatched.forEach(r => {
                const st = r.status === 'offline' ? '离线' : r.status === 'error' ? `失败 ${r.latency_ms}ms` : '未找到';
                html += `<button type="button" class="src-miss source-search-link" data-source="${escA(r.source)}" data-title="${escA(title)}">
          <span class="src-miss-name">${esc(r.source)}</span>
          <span class="src-miss-st">${st}</span>
        </button>`;
            });
            html += `</div>`;
        }

        const gaps = matched.filter(r => r.chapter_count > currentChCount);
        if (gaps.length) {
            html += `<div class="src-gaps">`;
            gaps.forEach(r => {
                const diff = r.chapter_count - currentChCount;
                html += `<div class="src-gap">比当前多 <strong>${diff}</strong> 章 · ${esc(r.source)}</div>`;
            });
            html += `</div>`;
        }

        if (recommended) {
            html += `<button type="button" class="src-best-btn source-best-btn" id="bestSourceBtn"
        data-url="${escA(recommended.match.url)}" data-source="${escA(recommended.source)}"
        data-cover="${escA(recommended.match.cover)}" data-title="${escA(recommended.match.title)}">
        使用最优源 · ${esc(recommended.source)}
      </button>`;
        }

        list.innerHTML = html;
        const matchInfo = `${matched.length + 1}/${rows.length + 1}`;
        status.textContent = `${matchInfo} 个源可用`;
        badge.textContent = matchInfo;
        fab.classList.remove('detecting');

        list.querySelectorAll('.source-btn-switch').forEach(btn => {
            btn.onclick = () => openDetail({ title: btn.dataset.title, url: btn.dataset.url, cover: btn.dataset.cover, _source: btn.dataset.source });
        });
        const bestBtn = list.querySelector('#bestSourceBtn');
        if (bestBtn) {
            bestBtn.onclick = () => openDetail({ title: bestBtn.dataset.title, url: bestBtn.dataset.url, cover: bestBtn.dataset.cover, _source: bestBtn.dataset.source });
        }
        list.querySelectorAll('.source-search-link').forEach(a => {
            a.onclick = () => {
                const srcName = a.dataset.source;
                const t = a.dataset.title;
                navigate('search');
                $('#searchInput').value = t;
                const trigger = document.querySelector('#sourceFilterDropdown .dropdown-trigger');
                if (trigger) { trigger.dataset.value = srcName; trigger.textContent = srcName; }
                doSearch();
            };
        });
    } catch (e) {
        status.textContent = '检测失败';
        badge.textContent = '✖';
        fab.classList.remove('detecting');
    }
}

// 悬浮球点击切换
$('#sourceFab').onclick = (e) => {
    e.stopPropagation();
    const panel = $('#sourcePanel');
    const fab = $('#sourceFab');
    const isOpen = panel.style.display !== 'none';
    panel.style.display = isOpen ? 'none' : '';
    fab.classList.toggle('active', !isOpen);
};

// 点击外部关闭弹窗
document.addEventListener('click', (e) => {
    const panel = $('#sourcePanel');
    const fab = $('#sourceFab');
    if (panel.style.display !== 'none' && !panel.contains(e.target) && !fab.contains(e.target)) {
        panel.style.display = 'none';
        fab.classList.remove('active');
    }
});

function esc(s) { const d = document.createElement('div'); d.textContent = s || ''; return d.innerHTML; }
function escA(s) { return (s || '').replace(/"/g, '&quot;').replace(/'/g, '&#39;'); }
document.onkeydown = e => {
    const readerOpen = $('#readerOverlay').style.display !== 'none';
    if (readerOpen) {
        if (e.key === 'Escape') { closeReader(); return; }
        if (e.key === 'ArrowLeft') { e.preventDefault(); $('#readerPrev').click(); return; }
        if (e.key === 'ArrowRight') { e.preventDefault(); $('#readerNext').click(); return; }
        if (e.key === 'Home') { e.preventDefault(); $('#readerImages').scrollTo({ top: 0, behavior: 'smooth' }); return; }
        if (e.key === 'End') { e.preventDefault(); $('#readerImages').scrollTo({ top: $('#readerImages').scrollHeight, behavior: 'smooth' }); return; }
        if (e.key === ' ') { e.preventDefault(); $('#readerImages').scrollBy({ top: window.innerHeight * 0.8, behavior: 'smooth' }); return; }
    }
    if (e.key === 'Escape') {
        const pop = $('#prefsPopover');
        if (pop.style.display !== 'none') { pop.style.display = 'none'; $('#prefsBtn').classList.remove('active'); return; }
    }
    if (e.ctrlKey && e.key === 'f') { e.preventDefault(); navigate('search'); $('#searchInput').focus(); }
};

// ═══ ONLINE READER ═══
let _readerChapterIdx = -1;
let _readerIO = null;
let _nextChapterCache = null;  // { url, images }

function _readProgressKey() {
    if (!currentManga || !currentManga._url) return null;
    return 'readProgress:' + currentManga._url;
}

function _saveReadProgress(chapterUrl) {
    const key = _readProgressKey();
    if (key) localStorage.setItem(key, chapterUrl);
}

function _getReadProgress() {
    const key = _readProgressKey();
    return key ? localStorage.getItem(key) : null;
}

async function openReader(chapterUrl, chapterTitle) {
    const overlay = $('#readerOverlay');
    const container = $('#readerImages');
    const loading = $('#readerLoading');
    const progress = $('#readerProgress');
    const topbar = $('#readerTopbar');
    const nextBanner = $('#readerNextBanner');

    // 清理上一章的 IntersectionObserver，避免泄漏/错绑
    if (_readerIO) {
        try { _readerIO.disconnect(); } catch (e) { }
        _readerIO = null;
    }
    // 切章/重开：作废未完成的翻译回调
    _translateGen++;
    _translateBusy = false;
    hideTranslateTextPanel();
    showTranslateToast('');

    overlay.style.display = 'flex';
    document.body.style.overflow = 'hidden';
    container.innerHTML = '';
    container.scrollTop = 0;
    container.appendChild(loading);
    loading.style.display = 'block';
    loading.textContent = '加载中...';
    progress.style.setProperty('--progress', '0%');
    $('#readerPageIndicator').textContent = '';
    $('#readerScrollTop').classList.remove('visible');
    $('#readerScrollBottom').classList.remove('visible');
    nextBanner.style.display = 'none';
    topbar.classList.remove('hidden');

    // Find index in chapters
    if (currentManga && currentManga.chapters) {
        _readerChapterIdx = currentManga.chapters.findIndex(c => c.url === chapterUrl);
    }
    _updateReaderNav();
    _populateChapterSelect();

    // Save progress
    _saveReadProgress(chapterUrl);
    try { sessionStorage.setItem('lastReaderChapter', JSON.stringify({ url: chapterUrl, title: chapterTitle })); } catch (e) { }
    // 写入观看历史（按漫画去重上浮）
    if (currentManga) {
        const mUrl = currentManga.url || currentManga._url || (currentManga._sourceObj && currentManga._sourceObj.url) || '';
        if (mUrl) {
            const so = currentManga._sourceObj || {};
            const info = currentManga.info || {};
            fetch('/api/reading/history', {
                method: 'POST',
                headers: { 'Content-Type': 'application/json' },
                body: JSON.stringify({
                    manga_url: mUrl,
                    manga_title: so.title || currentManga.title || info.title || '',
                    cover: so.cover || currentManga.cover || info.cover || '',
                    source: so._source || currentManga._source || currentManga.source || '',
                    chapter_url: chapterUrl,
                    chapter_title: chapterTitle || '',
                }),
            }).catch(() => {});
        }
    }

    // Close picker if open
    const picker = document.getElementById('chPickerPopover');
    if (picker) picker.classList.remove('open');

    try {
        let images;
        const mangaSrc = currentManga ? (currentManga.source || '') : '';
        // Check if we have preloaded next chapter cache
        if (_nextChapterCache && _nextChapterCache.url === chapterUrl) {
            images = _nextChapterCache.images;
            _nextChapterCache = null;
        } else {
            const data = await api(`/api/chapter-images?url=${encodeURIComponent(chapterUrl)}&source=${encodeURIComponent(mangaSrc)}`);
            images = data.images;
        }
        if (!images || !images.length) {
            loading.textContent = '未找到图片';
            ensureTranslateFab();
            return;
        }

        // 服务端 chapter-images 已启动优先预取；再补一次全量，带 source 保证 Referer
        fetch('/api/img-prefetch', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({ urls: images, priority_first: 16, source: mangaSrc })
        }).catch(() => { });

        loading.style.display = 'none';
        const total = images.length;
        let loaded = 0;
        // 首屏急载页数：立刻请求代理，其余用 IO 视口预取
        const EAGER = Math.min(16, total);

        // 浏览器 <link rel=preload> 抢前 2 张，与 img 并行
        try {
            images.slice(0, 2).forEach((u, i) => {
                const link = document.createElement('link');
                link.rel = 'preload';
                link.as = 'image';
                link.href = proxyUrl(u, mangaSrc);
                if (i === 0) link.fetchPriority = 'high';
                document.head.appendChild(link);
                setTimeout(() => { try { link.remove(); } catch (e) { } }, 30000);
            });
        } catch (e) { }

        const fragment = document.createDocumentFragment();
        const deferred = [];
        images.forEach((imgUrl, i) => {
            const img = document.createElement('img');
            img.alt = `Page ${i + 1}`;
            img.decoding = 'async';
            img.style.minHeight = '300px';
            img.style.background = '#1a1a1a';
            // 翻译用：保留原始 CDN URL 与页码
            img.dataset.originUrl = imgUrl;
            img.dataset.pageIdx = String(i);
            if (mangaSrc) img.dataset.source = mangaSrc;
            const src = proxyUrl(imgUrl, mangaSrc);
            let retries = 0;
            img.onload = () => {
                loaded++;
                img.style.minHeight = '';
                img.style.background = '';
                // 首次成功加载 proxy 时备份，供叠字后还原
                if (!img.dataset.originalSrc && img.src && String(img.src).indexOf('img-proxy') !== -1) {
                    img.dataset.originalSrc = img.src;
                }
                progress.style.setProperty('--progress', `${(loaded / total * 100).toFixed(0)}%`);
            };
            img.onerror = () => {
                // 仅 proxy URL 重试；data: 译图 / blob 失败不拼 &_r=
                const cur = img.getAttribute('src') || '';
                if (cur.indexOf('img-proxy') === -1) {
                    loaded++;
                    img.style.minHeight = '60px';
                    img.style.background = '#222222';
                    progress.style.setProperty('--progress', `${(loaded / total * 100).toFixed(0)}%`);
                    return;
                }
                retries++;
                if (retries < 3) {
                    // 失败立刻重试（服务端短超时会 502，快失败快重试）
                    setTimeout(() => {
                        if ((img.getAttribute('src') || '').indexOf('img-proxy') === -1) return;
                        img.src = src + `&_r=${retries}`;
                    }, 120 * retries);
                } else {
                    loaded++;
                    img.style.minHeight = '60px';
                    img.style.background = '#222222';
                    progress.style.setProperty('--progress', `${(loaded / total * 100).toFixed(0)}%`);
                }
            };
            if (i < EAGER) {
                if (i < 4) img.fetchPriority = 'high';
                img.src = src;
            } else {
                img.dataset.src = src;
                deferred.push(img);
            }
            fragment.appendChild(img);
        });
        container.appendChild(fragment);

        // 视口上下约 3 屏提前挂 src
        if (deferred.length && 'IntersectionObserver' in window) {
            _readerIO = new IntersectionObserver((entries) => {
                for (const entry of entries) {
                    if (!entry.isIntersecting) continue;
                    const img = entry.target;
                    if (img.dataset.src && !img.getAttribute('src')) {
                        img.src = img.dataset.src;
                        delete img.dataset.src;
                    }
                    _readerIO.unobserve(img);
                }
            }, { root: container, rootMargin: '2800px 0px 2800px 0px', threshold: 0.01 });
            deferred.forEach(img => _readerIO.observe(img));
        } else {
            // 降级：分批挂载
            deferred.forEach((img, idx) => {
                setTimeout(() => {
                    if (img.dataset.src) {
                        img.src = img.dataset.src;
                        delete img.dataset.src;
                    }
                }, 30 * Math.floor(idx / 6));
            });
        }

        _setupScrollTracking(container, total, () => loaded);

        // 拿到当前章 URL 列表后立刻预取下一章（不等滚到 60%）
        _preloadNextChapter(true);

        // 阅读器翻译悬浮球
        ensureTranslateFab();

    } catch (e) {
        loading.textContent = 'Error: ' + (e.message || e);
        ensureTranslateFab();
    }
}

function _setupScrollTracking(container, totalImages, getLoadedCount) {
    let _lastScrollTop = 0;
    const topbar = $('#readerTopbar');
    const nextBanner = $('#readerNextBanner');

    container.onscroll = () => {
        const scrollTop = container.scrollTop;
        const scrollHeight = container.scrollHeight - container.clientHeight;
        const ratio = scrollHeight > 0 ? scrollTop / scrollHeight : 0;

        // Page indicator
        const currentImg = Math.min(totalImages, Math.max(1, Math.ceil(ratio * totalImages)));
        $('#readerPageIndicator').textContent = `${currentImg}/${totalImages}`;

        // Scroll buttons
        const showBtns = scrollTop > window.innerHeight;
        $('#readerScrollTop').classList.toggle('visible', showBtns);
        $('#readerScrollBottom').classList.toggle('visible', showBtns && ratio < 0.95);

        // ★ 顶栏自动隐藏: 向下滚动隐藏, 向上滚动显示
        const delta = scrollTop - _lastScrollTop;
        if (delta > 30 && scrollTop > 100) {
            topbar.classList.add('hidden');
        } else if (delta < -15) {
            topbar.classList.remove('hidden');
        }
        _lastScrollTop = scrollTop;

        // ★ 自动翻章横幅: 只有全部图片加载完 AND 滚到底部才显示
        const allLoaded = getLoadedCount() >= totalImages;
        if (allLoaded && ratio > 0.97) {
            const chapters = currentManga ? currentManga.chapters : [];
            const nextIdx = _readerChapterIdx + 1;
            if (nextIdx < chapters.length) {
                const nextCh = chapters[nextIdx];
                $('#readerNextText').textContent = `继续阅读: ${nextCh.title}`;
                nextBanner.style.display = 'flex';
                nextBanner.onclick = () => openReader(nextCh.url, nextCh.title);
            }
        } else {
            nextBanner.style.display = 'none';
        }
    };

    // ★ 单击中央区域切换工具栏 (沉浸式)
    container.onclick = (e) => {
        // 只在中央 1/3 区域触发
        const rect = container.getBoundingClientRect();
        const clickY = e.clientY - rect.top;
        const clickX = e.clientX - rect.left;
        const yRatio = clickY / rect.height;
        const xRatio = clickX / rect.width;
        if (yRatio > 0.3 && yRatio < 0.7 && xRatio > 0.2 && xRatio < 0.8) {
            topbar.classList.toggle('hidden');
        }
    };
}

// force=true 时忽略 in-flight 限制（切章后立刻预下一章）
let _preloadNextInflight = null;
async function _preloadNextChapter(force) {
    if (!currentManga || !currentManga.chapters) return;
    const nextIdx = _readerChapterIdx + 1;
    if (nextIdx >= currentManga.chapters.length) return;
    const nextCh = currentManga.chapters[nextIdx];
    // 已有同一章缓存则只补图
    if (_nextChapterCache && _nextChapterCache.url === nextCh.url && !force) {
        return;
    }
    if (_preloadNextInflight === nextCh.url && !force) return;
    _preloadNextInflight = nextCh.url;
    try {
        const src = currentManga.source || '';
        const data = await api(`/api/chapter-images?url=${encodeURIComponent(nextCh.url)}&source=${encodeURIComponent(src)}`);
        if (data.images && data.images.length) {
            _nextChapterCache = { url: nextCh.url, images: data.images };
            // 服务端已预取；前端再点亮前 12 张进浏览器缓存
            data.images.slice(0, 12).forEach(u => {
                const img = new Image();
                img.decoding = 'async';
                img.src = proxyUrl(u, src);
            });
        }
    } catch (e) { /* silent */ }
    finally {
        if (_preloadNextInflight === nextCh.url) _preloadNextInflight = null;
    }
}

/** 详情页打开后预热「续读/首章」URL 列表与前几张图，缩短点开阅读的等待 */
function _warmDetailReading(chapters) {
    if (!currentManga || !chapters || !chapters.length) return;
    const src = currentManga.source || '';
    let ch = null;
    try {
        const key = _readProgressKey();
        const saved = key ? localStorage.getItem(key) : null;
        if (saved) ch = chapters.find(c => c.url === saved) || null;
    } catch (e) { }
    if (!ch) ch = chapters[chapters.length - 1] || chapters[0];
    if (!ch || !ch.url) return;
    // 后台拉章节图（会触发服务端预取）；不阻塞 UI
    fetch(`/api/chapter-images?url=${encodeURIComponent(ch.url)}&source=${encodeURIComponent(src)}`)
        .then(r => r.ok ? r.json() : null)
        .then(data => {
            if (!data || !data.images || !data.images.length) return;
            data.images.slice(0, 6).forEach(u => {
                const img = new Image();
                img.decoding = 'async';
                img.src = proxyUrl(u, src);
            });
        })
        .catch(() => { });
}

function _populateChapterSelect() {
    const sel = $('#readerChSelect');
    sel.innerHTML = '';
    if (!currentManga || !currentManga.chapters) return;
    currentManga.chapters.forEach((ch, i) => {
        const opt = document.createElement('option');
        opt.value = i;
        opt.textContent = ch.title;
        if (i === _readerChapterIdx) opt.selected = true;
        sel.appendChild(opt);
    });
}

// ═══ 阅读器图片翻译（悬浮球 + canvas 叠字） ═══
let _translateGen = 0;
let _translateBusy = false;
let _translateFabBound = false;
let _translateToastTimer = null;

function showTranslateToast(msg) {
    const el = $('#readerTranslateToast');
    if (!el) return;
    clearTimeout(_translateToastTimer);
    if (!msg) {
        el.style.display = 'none';
        el.textContent = '';
        return;
    }
    el.textContent = msg;
    el.style.display = 'block';
    _translateToastTimer = setTimeout(() => {
        el.style.display = 'none';
    }, 2800);
}

function hideTranslateTextPanel() {
    const p = $('#readerTranslateTextPanel');
    if (p) p.style.display = 'none';
    const b = $('#readerTranslateTextBody');
    if (b) b.textContent = '';
}

function showTranslateTextPanel(text) {
    const p = $('#readerTranslateTextPanel');
    const b = $('#readerTranslateTextBody');
    if (!p || !b) {
        showTranslateToast(text.slice(0, 120));
        return;
    }
    b.textContent = text || '（无文字）';
    p.style.display = 'flex';
}

function setTranslateFabState(state, progressText) {
    const fab = $('#readerTranslateFab');
    const icon = $('#readerTranslateFabIcon');
    const prog = $('#readerTranslateFabProgress');
    if (!fab) return;
    fab.classList.remove('loading', 'error');
    if (state === 'loading') {
        fab.classList.add('loading');
        if (icon) icon.textContent = '…';
        if (prog) {
            prog.style.display = progressText ? '' : 'none';
            prog.textContent = progressText || '';
        }
    } else if (state === 'error') {
        fab.classList.add('error');
        if (icon) icon.textContent = '重试';
        if (prog) prog.style.display = 'none';
    } else {
        if (icon) icon.textContent = '译';
        if (prog) prog.style.display = 'none';
    }
}

function hideTranslateFab() {
    const fab = $('#readerTranslateFab');
    if (fab) fab.style.display = 'none';
    _translateBusy = false;
    setTranslateFabState('idle');
}

function _clampFabPos(left, top, size) {
    const w = size || 56;
    const maxL = Math.max(8, window.innerWidth - w - 8);
    const maxT = Math.max(8, window.innerHeight - w - 8);
    return {
        left: Math.max(8, Math.min(maxL, left)),
        top: Math.max(8, Math.min(maxT, top)),
    };
}

function _applyTranslateFabPos(fab, left, top) {
    const pos = _clampFabPos(left, top);
    fab.style.left = pos.left + 'px';
    fab.style.top = pos.top + 'px';
    fab.style.right = 'auto';
    fab.style.bottom = 'auto';
    fab.dataset.pinned = '1';
}

function _resetTranslateFabDefaultPos(fab) {
    fab.style.left = '';
    fab.style.top = '';
    fab.style.right = '';
    fab.style.bottom = '';
    delete fab.dataset.pinned;
    try { localStorage.removeItem('readerTranslateFabPos'); } catch (e) { }
}

async function ensureTranslateFab() {
    const fab = $('#readerTranslateFab');
    if (!fab) return;
    try {
        if (!_translateConfig) await loadTranslateConfig();
    } catch (e) { }
    const enabled = _translateConfig && _translateConfig.enabled;
    fab.style.display = enabled ? 'inline-flex' : 'none';
    if (!enabled) return;
    if (!_translateBusy) setTranslateFabState('idle');
    _bindTranslateFabOnce();
    // 恢复记忆位置（校验在视口内）；无效则回默认左下锚点
    try {
        const raw = localStorage.getItem('readerTranslateFabPos');
        if (raw) {
            const pos = JSON.parse(raw);
            if (typeof pos.left === 'number' && typeof pos.top === 'number'
                && isFinite(pos.left) && isFinite(pos.top)
                && pos.left > -20 && pos.top > -20
                && pos.left < window.innerWidth - 20
                && pos.top < window.innerHeight - 20) {
                _applyTranslateFabPos(fab, pos.left, pos.top);
            } else {
                _resetTranslateFabDefaultPos(fab);
            }
        }
    } catch (e) {
        _resetTranslateFabDefaultPos(fab);
    }
}

function _bindTranslateFabOnce() {
    if (_translateFabBound) return;
    const fab = $('#readerTranslateFab');
    if (!fab) return;
    _translateFabBound = true;

    const DRAG_THRESHOLD = 14;
    const LONG_MS = 700;
    let pressTimer = null;
    let longPressed = false;
    let dragging = false;
    let activePointer = null;
    let startX = 0, startY = 0, origL = 0, origT = 0;

    // 不用 click：拖动后的合成 click 容易误伤；统一在 pointerup 触发
    fab.addEventListener('click', (e) => {
        e.preventDefault();
        e.stopPropagation();
    });

    fab.addEventListener('pointerdown', (e) => {
        if (e.button != null && e.button !== 0) return;
        e.stopPropagation();
        activePointer = e.pointerId;
        longPressed = false;
        dragging = false;
        startX = e.clientX;
        startY = e.clientY;
        const rect = fab.getBoundingClientRect();
        origL = rect.left;
        origT = rect.top;
        clearTimeout(pressTimer);
        pressTimer = setTimeout(() => {
            if (dragging) return;
            longPressed = true;
            restoreAllOriginalReaderImages();
            showTranslateToast('已还原原文');
            setTranslateFabState('idle');
        }, LONG_MS);
        try { fab.setPointerCapture(e.pointerId); } catch (err) { }
    });

    fab.addEventListener('pointermove', (e) => {
        if (activePointer == null || e.pointerId !== activePointer) return;
        const dx = e.clientX - startX;
        const dy = e.clientY - startY;
        if (!dragging && (Math.abs(dx) > DRAG_THRESHOLD || Math.abs(dy) > DRAG_THRESHOLD)) {
            dragging = true;
            clearTimeout(pressTimer);
            pressTimer = null;
            fab.classList.add('is-dragging');
            // 进入自由定位，避免 right/bottom 与 left/top 混用跳动
            _applyTranslateFabPos(fab, origL, origT);
        }
        if (dragging) {
            _applyTranslateFabPos(fab, origL + dx, origT + dy);
        }
    });

    const endPtr = (e) => {
        if (activePointer == null || (e && e.pointerId != null && e.pointerId !== activePointer)) return;
        clearTimeout(pressTimer);
        pressTimer = null;
        fab.classList.remove('is-dragging');
        const wasDrag = dragging;
        const wasLong = longPressed;
        dragging = false;
        longPressed = false;
        activePointer = null;
        try {
            if (e && e.pointerId != null) fab.releasePointerCapture(e.pointerId);
        } catch (err) { }

        if (wasDrag) {
            try {
                localStorage.setItem('readerTranslateFabPos', JSON.stringify({
                    left: parseFloat(fab.style.left) || 0,
                    top: parseFloat(fab.style.top) || 0,
                }));
            } catch (err) { }
            return;
        }
        if (wasLong) return; // 已在定时器里还原
        // 短按：翻译
        e && e.preventDefault && e.preventDefault();
        translateVisiblePages();
    };
    fab.addEventListener('pointerup', endPtr);
    fab.addEventListener('pointercancel', endPtr);

    // 双击悬浮球：重置到默认左下位置
    fab.addEventListener('dblclick', (e) => {
        e.preventDefault();
        e.stopPropagation();
        _resetTranslateFabDefaultPos(fab);
        showTranslateToast('悬浮球已复位');
    });

    const closeBtn = $('#readerTranslateTextClose');
    if (closeBtn) {
        closeBtn.addEventListener('click', (e) => {
            e.stopPropagation();
            hideTranslateTextPanel();
        });
    }
}

function getChapterReaderImages() {
    const container = $('#readerImages');
    if (!container) return [];
    // 本章全部页（按 DOM 顺序 = 页序）
    return [...container.querySelectorAll('img')].filter(img => img.dataset && img.dataset.originUrl);
}

/** 确保阅读图已挂 src 并完成解码，便于 canvas 叠字；返回 originalSrc 备份 */
async function ensureReaderImageReady(img) {
    if (!img) return false;
    if (img.dataset.src && !img.getAttribute('src')) {
        img.src = img.dataset.src;
        delete img.dataset.src;
    }
    const waitLoad = () => new Promise((resolve) => {
        if (img.complete && img.naturalWidth > 0) {
            resolve(true);
            return;
        }
        const t = setTimeout(() => resolve(false), 15000);
        const done = (ok) => {
            clearTimeout(t);
            img.removeEventListener('load', onOk);
            img.removeEventListener('error', onErr);
            resolve(ok);
        };
        const onOk = () => done(true);
        const onErr = () => done(false);
        img.addEventListener('load', onOk);
        img.addEventListener('error', onErr);
    });
    await waitLoad();
    const cur = img.getAttribute('src') || '';
    if (!img.dataset.originalSrc && cur.indexOf('img-proxy') !== -1) {
        img.dataset.originalSrc = cur;
    }
    return !!(img.complete && img.naturalWidth);
}

function restoreAllOriginalReaderImages() {
    const container = $('#readerImages');
    if (!container) return;
    container.querySelectorAll('img').forEach(img => {
        if (img.dataset && img.dataset.originalSrc) {
            img.src = img.dataset.originalSrc;
            img.dataset.translateState = 'idle';
        }
    });
}

function _fillRoundRect(ctx, x, y, w, h, r) {
    const radius = Math.max(0, Math.min(r, w / 2, h / 2));
    ctx.beginPath();
    ctx.moveTo(x + radius, y);
    ctx.arcTo(x + w, y, x + w, y + h, radius);
    ctx.arcTo(x + w, y + h, x, y + h, radius);
    ctx.arcTo(x, y + h, x, y, radius);
    ctx.arcTo(x, y, x + w, y, radius);
    ctx.closePath();
    ctx.fill();
}

function _smartWrapText(ctx, text, maxWidth) {
    const lines = [];
    String(text || '').split('\n').forEach(para => {
        if (!para) {
            lines.push('');
            return;
        }
        let curr = '';
        for (const ch of para) {
            const trial = curr + ch;
            if (ctx.measureText(trial).width > maxWidth && curr) {
                lines.push(curr);
                curr = ch;
            } else {
                curr = trial;
            }
        }
        if (curr) lines.push(curr);
    });
    return lines.length ? lines : [''];
}

function _isSameTextColumn(a, b) {
    if (!a || !b) return false;
    const aCenterX = a.x + a.width / 2;
    const bCenterX = b.x + b.width / 2;
    const centerDiff = Math.abs(aCenterX - bCenterX);
    const widthDiff = Math.abs(a.width - b.width);
    const horizontalOverlap = Math.min(a.x + a.width, b.x + b.width) - Math.max(a.x, b.x);
    const minWidth = Math.min(a.width, b.width);
    if (horizontalOverlap > Math.max(18, minWidth * 0.25)) return true;
    return (
        centerDiff <= Math.max(24, minWidth * 0.18)
        && widthDiff <= Math.max(36, minWidth * 0.22)
        && Math.abs(a.y - b.y) <= Math.max(a.height, b.height) * 8
    );
}

function _shouldMergeTexts(prev, next, prevBottom) {
    if (!prev || !next) return false;
    const aRight = prev.x + prev.width;
    const bRight = next.x + next.width;
    const minWidth = Math.min(prev.width, next.width);
    const minHeight = Math.min(prev.height, next.height);
    const horizontalOverlap = Math.min(aRight, bRight) - Math.max(prev.x, next.x);
    const centerDiff = Math.abs(prev.x + prev.width / 2 - (next.x + next.width / 2));
    const widthDiff = Math.abs(prev.width - next.width);
    const leftDiff = Math.abs(prev.x - next.x);
    const rightDiff = Math.abs(aRight - bRight);
    const verticalGap = next.y - (Number.isFinite(prevBottom) ? prevBottom : prev.y + prev.height);
    return (
        horizontalOverlap >= Math.max(36, minWidth * 0.45)
        && centerDiff <= Math.max(20, minWidth * 0.14)
        && widthDiff <= Math.max(28, minWidth * 0.18)
        && leftDiff <= Math.max(24, minWidth * 0.12)
        && rightDiff <= Math.max(24, minWidth * 0.12)
        && verticalGap <= Math.max(12, minHeight * 0.45)
    );
}

function _mergeNearbyTexts(texts) {
    if (!Array.isArray(texts) || texts.length <= 1) return texts || [];
    const sorted = texts
        .map(t => ({
            x: Number(t.x) || 0,
            y: Number(t.y) || 0,
            width: Number(t.width) || 0,
            height: Number(t.height) || 0,
            text: String(t.text || ''),
            size: t.size || 'medium',
        }))
        .filter(t => t.text.trim())
        .sort((a, b) => (a.y - b.y) || (a.x - b.x));

    const merged = [];
    for (const item of sorted) {
        const last = merged[merged.length - 1];
        if (!last) {
            merged.push({ ...item, _bottom: item.y + item.height, isMergedText: false });
            continue;
        }
        if (_shouldMergeTexts(last, item, last._bottom)) {
            const x1 = Math.min(last.x, item.x);
            const y1 = Math.min(last.y, item.y);
            const x2 = Math.max(last.x + last.width, item.x + item.width);
            const y2 = Math.max(last._bottom, item.y + item.height);
            last.x = x1;
            last.y = y1;
            last.width = x2 - x1;
            last.height = y2 - y1;
            last.text = String(last.text || '') + '\n' + String(item.text || '');
            last.size = last.size || item.size || 'medium';
            last._bottom = y2;
            last.isMergedText = true;
        } else {
            merged.push({ ...item, _bottom: item.y + item.height, isMergedText: false });
        }
    }
    return merged.map(({ _bottom, ...rest }) => rest);
}

/**
 * 气泡叠字 v10（贴近漫译助手，去掉 v9 密度抖动）：
 * - 字号：页宽基准 + 框高/行数 取较大，再按框装入回缩；同页气泡字号稳定
 * - 底板：始终以「文本块 + 充足 padding」居中叠在模型框中心（盖原文靠字号+描边+底板）
 * - 模型框虚高时：只限制字号上限，不改位置、不裁模型框
 * - 白字 + 多层黑描边；无绝对 px 业务硬顶
 */
async function renderTranslatedImage(img, texts) {
    const items = _mergeNearbyTexts(texts || [])
        .filter(t => t && String(t.text || '').trim())
        .map(t => ({
            x: Number(t.x) || 0,
            y: Number(t.y) || 0,
            width: Number(t.width) || 0,
            height: Number(t.height) || 0,
            text: String(t.text || '').trim(),
            size: String(t.size || 'medium').toLowerCase(),
            isMergedText: !!t.isMergedText,
        }))
        .filter(t => t.text);
    if (!items.length) throw new Error('无文本可渲染');

    const src = img.dataset.originalSrc || img.currentSrc || img.src;
    if (!src) throw new Error('无底图');
    const offImg = new Image();
    if (!String(src).startsWith('data:')) offImg.crossOrigin = 'anonymous';
    await new Promise((resolve, reject) => {
        offImg.onload = resolve;
        offImg.onerror = () => reject(new Error('底图加载失败'));
        offImg.src = src;
    });

    const cvs = document.createElement('canvas');
    cvs.width = offImg.naturalWidth || img.naturalWidth;
    cvs.height = offImg.naturalHeight || img.naturalHeight;
    if (!cvs.width || !cvs.height) throw new Error('底图像素尺寸无效');
    const ctx = cvs.getContext('2d');
    ctx.imageSmoothingEnabled = true;
    if ('imageSmoothingQuality' in ctx) ctx.imageSmoothingQuality = 'high';
    ctx.drawImage(offImg, 0, 0, cvs.width, cvs.height);

    const fontStack = '"Microsoft YaHei","PingFang SC","Noto Sans CJK SC","Segoe UI",sans-serif';
    // size 档位缩放（相对），不是绝对 px 顶
    const sizeScale = { small: 0.92, medium: 1.0, large: 1.12 };
    // 页宽基准字号：同页所有气泡共用，避免时大时小
    const pageBase = (cvs.width / 800) * 18;
    const pageMin = Math.min(cvs.width, cvs.height);
    // 页相对上下界（非 16/30 绝对顶）
    const pageFsFloor = Math.max(10, Math.floor(pageBase * 0.55));
    const pageFsCeil = Math.floor(pageMin * 0.06);

    /** 采样亮度，只决定底板深浅，不决定是否画底板 */
    function sampleLuma(bx, by, bw, bh) {
        try {
            const sx = Math.max(0, Math.floor(bx + bw * 0.15));
            const sy = Math.max(0, Math.floor(by + bh * 0.15));
            const sw = Math.max(1, Math.min(Math.floor(bw * 0.7), cvs.width - sx, 48));
            const sh = Math.max(1, Math.min(Math.floor(bh * 0.7), cvs.height - sy, 48));
            if (sw < 2 || sh < 2) return 200;
            const data = ctx.getImageData(sx, sy, sw, sh).data;
            let sum = 0;
            let n = 0;
            for (let i = 0; i < data.length; i += 16) {
                sum += 0.299 * data[i] + 0.587 * data[i + 1] + 0.114 * data[i + 2];
                n += 1;
            }
            return n ? sum / n : 200;
        } catch (e) {
            return 200;
        }
    }

    const layout = items.slice().sort((a, b) => (a.y - b.y) || (a.x - b.x));

    layout.forEach((item) => {
        // 模型框像素：位置始终用模型坐标，不前端裁切（裁切交给后端 sanitize）
        const boxW = Math.max(1, item.width * cvs.width / 1000);
        const boxH = Math.max(1, item.height * cvs.height / 1000);
        const boxX = item.x * cvs.width / 1000;
        const boxY = item.y * cvs.height / 1000;
        const rawText = item.text;
        const scale = sizeScale[item.size] || 1.0;
        const isMerged = !!item.isMergedText;

        const seedLines = rawText.includes('\n')
            ? rawText.split('\n').map(s => s.trim()).filter(Boolean)
            : [rawText];
        const lineCount = Math.max(1, seedLines.length);
        const isMulti = lineCount > 1 && !isMerged;
        const lineRatio = isMerged ? 1.32 : (isMulti ? 1.1 : 1.18);
        // 气泡内文字通常只占框高一部分；虚高框时用更低填充比压字号
        const areaFrac = (boxW * boxH) / (cvs.width * cvs.height);
        const glyphs = Math.max(1, rawText.replace(/\s/g, '').length);
        // 短字 + 大框 → 降低高度填充，避免巨字；正常气泡 ~0.58
        let fillH = 0.58;
        if (glyphs <= 6 && areaFrac > 0.05) fillH = 0.28;
        else if (glyphs <= 10 && areaFrac > 0.03) fillH = 0.4;
        else if (isMulti) fillH = 0.62;

        // 页宽基准（同页稳定）与框高基准取较大，再夹页相对顶与框高
        const widthBased = pageBase * scale;
        const heightBased = (boxH * fillH) / (lineCount * lineRatio);
        let fs = Math.floor(Math.min(
            Math.max(widthBased, heightBased),
            pageFsCeil * (item.size === 'large' ? 1.25 : 1.0),
            boxH * 0.88,
            boxW * 0.55,
        ));
        fs = Math.max(pageFsFloor, fs);

        let strokeWidth = 0;
        let lineHeight = 0;
        let lines = [];
        let textBlockWidth = 0;
        let textBlockHeight = 0;
        // 折行宽度用模型框宽（与漫译助手一致）
        const wrapW = Math.max(8, boxW * 0.96);
        // 可借高度：最多 1.05 倍框高，防止字被压得过小
        const maxBlockH = Math.max(boxH * 1.05, pageFsFloor * lineRatio * lineCount);

        for (; fs >= pageFsFloor; fs -= 1) {
            strokeWidth = Math.max(2.5, Math.round(fs * 0.16));
            lineHeight = Math.max(fs * lineRatio, fs + strokeWidth * 0.7);
            ctx.font = `900 ${fs}px ${fontStack}`;
            lines = _smartWrapText(ctx, rawText, wrapW);
            textBlockWidth = Math.max(...lines.map(ln => ctx.measureText(ln).width), 0);
            textBlockHeight = Math.max(lineHeight, lines.length * lineHeight);
            if (textBlockHeight <= maxBlockH && textBlockWidth <= wrapW * 1.05) break;
        }
        ctx.font = `900 ${fs}px ${fontStack}`;
        lines = _smartWrapText(ctx, rawText, wrapW);
        textBlockWidth = Math.max(...lines.map(ln => ctx.measureText(ln).width), 0);
        textBlockHeight = Math.max(lineHeight, lines.length * lineHeight);

        // 底板：始终包文本块 + 充足 padding，居中于模型框
        // 正常密度/亮底气泡 → 铺近满模型框盖原文；虚高低密度 → 只包文本块防整脸罩
        const pad = Math.max(4, Math.round(Math.min(textBlockWidth || boxW, textBlockHeight || boxH) * 0.14));
        let bgW = textBlockWidth + pad * 2;
        let bgH = textBlockHeight + pad * 2;
        const dens = (textBlockWidth * textBlockHeight) / Math.max(1, boxW * boxH);
        const luma = sampleLuma(boxX, boxY, boxW, boxH);
        const looksBright = luma >= 155;
        if (dens >= 0.08 || (looksBright && dens >= 0.035)) {
            // 盖住气泡内原文
            bgW = Math.min(boxW * 0.98, Math.max(bgW, boxW * 0.9));
            bgH = Math.min(boxH * 0.98, Math.max(bgH, boxH * 0.9));
        } else if (dens >= 0.03) {
            bgW = Math.min(boxW * 0.94, Math.max(bgW, textBlockWidth * 1.35 + pad * 2));
            bgH = Math.min(boxH * 0.94, Math.max(bgH, textBlockHeight * 1.3 + pad * 2));
        } else {
            // 极低密度：虚高幻觉框，只扩一点 padding
            bgW = Math.max(bgW, textBlockWidth * 1.12 + pad * 2);
            bgH = Math.max(bgH, textBlockHeight * 1.12 + pad * 2);
        }
        const bgX = boxX + boxW / 2 - bgW / 2;
        const bgY = boxY + boxH / 2 - bgH / 2;
        const radius = Math.max(6, Math.round(Math.min(bgW, bgH) * 0.14));
        const bgColor = luma < 100
            ? 'rgba(12, 12, 14, 0.9)'
            : 'rgba(238, 238, 238, 0.88)';

        ctx.save();
        ctx.fillStyle = bgColor;
        _fillRoundRect(ctx, bgX, bgY, bgW, bgH, radius);
        ctx.restore();

        // 文字锚点 = 模型框几何中心（对准原文区）
        ctx.textAlign = 'center';
        ctx.textBaseline = 'middle';
        ctx.lineJoin = 'round';
        ctx.lineCap = 'round';
        ctx.miterLimit = 2;
        ctx.font = `900 ${fs}px ${fontStack}`;
        const ox = boxX + boxW / 2;
        const oy = boxY + boxH / 2;
        lines.forEach((line, i) => {
            const ly = oy - ((lines.length - 1) * lineHeight) / 2 + i * lineHeight;
            ctx.strokeStyle = '#000000';
            ctx.lineWidth = strokeWidth + 2;
            ctx.strokeText(line, ox, ly);
            ctx.lineWidth = strokeWidth + 1;
            ctx.strokeText(line, ox, ly);
            ctx.lineWidth = strokeWidth;
            ctx.strokeText(line, ox, ly);
            ctx.fillStyle = '#FFFFFF';
            ctx.fillText(line, ox, ly);
        });
        ctx.textAlign = 'start';
        ctx.textBaseline = 'alphabetic';
    });

    try {
        return cvs.toDataURL('image/png');
    } catch (e) {
        return cvs.toDataURL('image/jpeg', 0.92);
    }
}

async function _mapPool(items, limit, worker) {
    const n = items.length;
    const results = new Array(n);
    let cursor = 0;
    const run = async () => {
        while (true) {
            const i = cursor++;
            if (i >= n) return;
            results[i] = await worker(items[i], i);
        }
    };
    const workers = Math.max(1, Math.min(limit, n));
    await Promise.all(Array.from({ length: workers }, () => run()));
    return results;
}

/** 点一次：翻译本章全部页面（并发受设置 concurrency 限制） */
async function translateVisiblePages() {
    if (_translateBusy) return;
    const gen = _translateGen;
    try {
        if (!_translateConfig) await loadTranslateConfig();
    } catch (e) { }

    if (!_translateConfig || !_translateConfig.enabled) {
        showTranslateToast('请先在设置中启用图片翻译');
        return;
    }
    if (!_translateConfig.api_key_set || !(_translateConfig.api_base || '').trim() || !(_translateConfig.model || '').trim()) {
        showTranslateToast('请先在设置中配置 API / 模型 / 密钥');
        return;
    }

    const imgs = getChapterReaderImages();
    if (!imgs.length) {
        showTranslateToast('本章没有可翻译的页面');
        return;
    }

    const source = (currentManga && currentManga.source) || (imgs[0].dataset.source || '');
    const targetLang = _translateConfig.target_lang || 'zh-Hans';
    const mode = _translateConfig.mode === 'text' ? 'text' : 'overlay';
    const conc = Math.min(4, Math.max(1, parseInt(_translateConfig.concurrency, 10) || 2));
    const total = imgs.length;
    // 叠字算法版本：与后端 PROMPT_VER 同步概念，仅影响是否重绘/是否跳过
    const RENDER_VER = 'v10';

    _translateBusy = true;
    setTranslateFabState('loading', `0/${total}`);
    showTranslateToast(`开始翻译本章 ${total} 页…`);

    let done = 0;
    let fail = 0;
    let skipped = 0;
    let cachedHits = 0;
    const textChunks = [];
    const bump = () => {
        const finished = done + fail + skipped;
        setTranslateFabState('loading', `${Math.min(finished, total)}/${total}`);
    };

    try {
        await _mapPool(imgs, conc, async (img) => {
            if (gen !== _translateGen) return;

            const needRerender = (img.dataset.translateRenderVer || '') !== RENDER_VER;
            // 同叠字版本且已成功：跳过；版本升级 / 失败 / 空 则重做
            if (!needRerender && img.dataset.translateState === 'done' && mode === 'overlay'
                && img.getAttribute('src') && String(img.getAttribute('src')).startsWith('data:')) {
                skipped++;
                bump();
                return;
            }

            // 旧叠字结果先还原底图，避免叠在 dataURL 上
            if (needRerender && img.dataset.originalSrc
                && img.getAttribute('src') && String(img.getAttribute('src')).startsWith('data:')) {
                img.src = img.dataset.originalSrc;
            }

            const url = img.dataset.originUrl;
            const srcName = img.dataset.source || source;
            let r;
            try {
                // force=false：PROMPT_VER 进 cache key，旧漏译缓存自动失效；新缓存仍可命中
                r = await api('/api/translate/image', {
                    method: 'POST',
                    headers: { 'Content-Type': 'application/json' },
                    body: JSON.stringify({
                        url,
                        source: srcName,
                        target_lang: targetLang,
                    }),
                });
            } catch (e) {
                if (gen !== _translateGen) return;
                fail++;
                img.dataset.translateState = 'error';
                bump();
                return;
            }
            if (gen !== _translateGen) return;
            if (!r || !r.ok) {
                fail++;
                img.dataset.translateState = 'error';
                bump();
                return;
            }
            if (r.cached) cachedHits++;
            const texts = r.texts || [];
            if (r.empty || !texts.length) {
                done++;
                img.dataset.translateState = 'empty';
                img.dataset.translateRenderVer = RENDER_VER;
                bump();
                return;
            }

            if (mode === 'text') {
                const pageNo = (parseInt(img.dataset.pageIdx, 10) || 0) + 1;
                textChunks.push(`P${pageNo}\n` + texts.map(t => t.text).join('\n'));
                done++;
                img.dataset.translateState = 'done';
                img.dataset.translateRenderVer = RENDER_VER;
                bump();
                return;
            }

            try {
                await ensureReaderImageReady(img);
                if (gen !== _translateGen) return;
                if (!img.dataset.originalSrc) {
                    const cur = img.getAttribute('src') || '';
                    if (cur && cur.indexOf('img-proxy') !== -1) img.dataset.originalSrc = cur;
                }
                const dataUrl = await renderTranslatedImage(img, texts);
                if (gen !== _translateGen) return;
                img.src = dataUrl;
                img.dataset.translateState = 'done';
                img.dataset.translateRenderVer = RENDER_VER;
                done++;
            } catch (e) {
                fail++;
                img.dataset.translateState = 'error';
            }
            bump();
        });

        if (gen !== _translateGen) return;

        if (mode === 'text' && textChunks.length) {
            // 按页码大致排序
            textChunks.sort((a, b) => {
                const na = parseInt((a.match(/^P(\d+)/) || [])[1] || '0', 10);
                const nb = parseInt((b.match(/^P(\d+)/) || [])[1] || '0', 10);
                return na - nb;
            });
            showTranslateTextPanel(textChunks.join('\n\n——\n\n'));
        }

        const cacheHint = cachedHits ? `，缓存 ${cachedHits}` : '';
        if (fail && !done && !skipped) {
            setTranslateFabState('error');
            showTranslateToast(`翻译失败 ${fail}/${total}，点击重试`);
        } else {
            setTranslateFabState(fail ? 'error' : 'idle');
            const parts = [`完成 ${done}/${total}`];
            if (skipped) parts.push(`跳过 ${skipped}`);
            if (fail) parts.push(`失败 ${fail}`);
            showTranslateToast(parts.join('，') + cacheHint);
        }
    } catch (e) {
        if (gen !== _translateGen) return;
        setTranslateFabState('error');
        showTranslateToast(e.message || '翻译失败');
    } finally {
        _translateBusy = false;
    }
}

function closeReader() {
    _translateGen++;
    hideTranslateFab();
    hideTranslateTextPanel();
    showTranslateToast('');
    $('#readerOverlay').style.display = 'none';
    document.body.style.overflow = '';
    _nextChapterCache = null;
    if (_readerIO) {
        try { _readerIO.disconnect(); } catch (e) { }
        _readerIO = null;
    }
    try { sessionStorage.removeItem('lastReaderChapter'); } catch (e) { }
}

function _updateReaderNav() {
    const chapters = currentManga ? currentManga.chapters : [];
    $('#readerPrev').disabled = _readerChapterIdx <= 0;
    $('#readerNext').disabled = _readerChapterIdx < 0 || _readerChapterIdx >= chapters.length - 1;
}

$('#readerClose').onclick = closeReader;
$('#readerPrev').onclick = () => {
    if (!currentManga || _readerChapterIdx <= 0) return;
    const ch = currentManga.chapters[_readerChapterIdx - 1];
    openReader(ch.url, ch.title);
};
$('#readerNext').onclick = () => {
    if (!currentManga || _readerChapterIdx < 0 || _readerChapterIdx >= currentManga.chapters.length - 1) return;
    const ch = currentManga.chapters[_readerChapterIdx + 1];
    openReader(ch.url, ch.title);
};
$('#readerChSelect').onchange = function () {
    if (!currentManga || !currentManga.chapters) return;
    const ch = currentManga.chapters[parseInt(this.value)];
    if (ch) openReader(ch.url, ch.title);
};
$('#readerScrollTop').onclick = () => {
    $('#readerImages').scrollTo({ top: 0, behavior: 'smooth' });
};
$('#readerScrollBottom').onclick = () => {
    $('#readerImages').scrollTo({ top: $('#readerImages').scrollHeight, behavior: 'smooth' });
};

// ═══ Chapter Picker Popover (on 在线阅读 button) ═══
$('#readFirstBtn').onclick = (e) => {
    e.stopPropagation();
    if (!currentManga || !currentManga.chapters || !currentManga.chapters.length) {
        alert('\u6ca1\u6709\u7ae0\u8282\u53ef\u9605\u8bfb');
        return;
    }
    let picker = document.getElementById('chPickerPopover');
    if (!picker) {
        picker = document.createElement('div');
        picker.id = 'chPickerPopover';
        picker.className = 'ch-picker-popover';
        $('#readFirstBtn').parentElement.style.position = 'relative';
        $('#readFirstBtn').parentElement.appendChild(picker);
    }
    if (picker.classList.contains('open')) {
        picker.classList.remove('open');
        return;
    }
    _buildPicker(picker);
    picker.classList.add('open');
};

function _buildPicker(picker) {
    const chapters = currentManga.chapters;
    const lastCh = chapters[chapters.length - 1]; // first chapter (oldest)
    const firstCh = chapters[0]; // newest chapter
    const savedUrl = _getReadProgress();
    const savedCh = savedUrl ? chapters.find(c => c.url === savedUrl) : null;

    let html = '<div class="ch-picker-header">';
    html += `<button class="btn" data-action="first">\u7b2c1\u8bdd</button>`;
    html += `<button class="btn" data-action="latest">\u6700\u65b0\u8bdd</button>`;
    if (savedCh) {
        html += `<button class="btn btn-accent" data-action="continue">\u7ee7\u7eed ${savedCh.title}</button>`;
    }
    html += '</div>';
    html += '<div class="ch-picker-list">';
    chapters.forEach((ch, i) => {
        html += `<div class="ch-picker-item" data-idx="${i}">${esc(ch.title)}</div>`;
    });
    html += '</div>';
    picker.innerHTML = html;

    // Quick buttons
    picker.querySelector('[data-action="first"]').onclick = (e) => {
        e.stopPropagation();
        picker.classList.remove('open');
        openReader(lastCh.url, lastCh.title);
    };
    picker.querySelector('[data-action="latest"]').onclick = (e) => {
        e.stopPropagation();
        picker.classList.remove('open');
        openReader(firstCh.url, firstCh.title);
    };
    if (savedCh) {
        picker.querySelector('[data-action="continue"]').onclick = (e) => {
            e.stopPropagation();
            picker.classList.remove('open');
            openReader(savedCh.url, savedCh.title);
        };
    }

    // Chapter list items
    picker.querySelectorAll('.ch-picker-item').forEach(item => {
        item.onclick = (e) => {
            e.stopPropagation();
            picker.classList.remove('open');
            const ch = chapters[parseInt(item.dataset.idx)];
            openReader(ch.url, ch.title);
        };
    });
}

// Close picker on outside click
document.addEventListener('click', (e) => {
    const picker = document.getElementById('chPickerPopover');
    if (picker && picker.classList.contains('open') && !picker.contains(e.target) && e.target.id !== 'readFirstBtn') {
        picker.classList.remove('open');
    }
});
