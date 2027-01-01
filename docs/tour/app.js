'use strict';

(function () {
  const THEME_KEY = 'homelab-tour-theme';

  // --- 1. Theme Toggle (Dark / Light) ---
  function getPreferredTheme() {
    try {
      const saved = localStorage.getItem(THEME_KEY);
      if (saved === 'light' || saved === 'dark') return saved;
    } catch (_err) {
      // Ignore storage errors in restricted contexts
    }
    if (window.matchMedia && window.matchMedia('(prefers-color-scheme: light)').matches) {
      return 'light';
    }
    return 'dark';
  }

  function applyTheme(theme) {
    document.documentElement.setAttribute('data-theme', theme);
    const btn = document.getElementById('theme-toggle');
    if (btn) {
      btn.setAttribute('aria-label', theme === 'dark' ? 'Switch to light mode' : 'Switch to dark mode');
      btn.setAttribute('title', theme === 'dark' ? 'Switch to light mode' : 'Switch to dark mode');
      btn.textContent = theme === 'dark' ? '☀' : '☾';
    }
  }

  const initialTheme = getPreferredTheme();
  applyTheme(initialTheme);

  const themeToggle = document.getElementById('theme-toggle');
  if (themeToggle) {
    themeToggle.addEventListener('click', function () {
      const next = document.documentElement.getAttribute('data-theme') === 'dark' ? 'light' : 'dark';
      applyTheme(next);
      try {
        localStorage.setItem(THEME_KEY, next);
      } catch (_err) {
        // Ignore storage errors
      }
    });
  }

  // --- 2. Mobile Sidebar Drawer ---
  const menuBtn = document.getElementById('mobile-menu-btn');
  const sidebar = document.getElementById('sidebar');
  const backdrop = document.getElementById('sidebar-backdrop');

  function closeDrawer() {
    if (sidebar) sidebar.classList.remove('open');
    if (backdrop) backdrop.classList.remove('open');
    if (menuBtn) menuBtn.setAttribute('aria-expanded', 'false');
  }

  if (menuBtn && sidebar && backdrop) {
    menuBtn.addEventListener('click', function () {
      const isOpen = sidebar.classList.toggle('open');
      backdrop.classList.toggle('open', isOpen);
      menuBtn.setAttribute('aria-expanded', String(isOpen));
    });
    backdrop.addEventListener('click', closeDrawer);
  }

  // --- 3. One-Click Copy Buttons on Every Code Block ---
  function fallbackCopy(text) {
    const area = document.createElement('textarea');
    area.value = text;
    area.setAttribute('readonly', '');
    area.style.position = 'fixed';
    area.style.opacity = '0';
    document.body.appendChild(area);
    area.select();
    let ok = false;
    try {
      ok = document.execCommand('copy');
    } catch (_err) {
      ok = false;
    }
    document.body.removeChild(area);
    return ok;
  }

  document.querySelectorAll('.code-block').forEach(function (block) {
    const btn = block.querySelector('.copy-btn');
    const codeEl = block.querySelector('pre code');
    if (!btn || !codeEl) return;

    btn.addEventListener('click', function () {
      const text = codeEl.textContent || '';
      const markCopied = function () {
        const orig = btn.dataset.origLabel || btn.textContent;
        btn.dataset.origLabel = orig;
        btn.textContent = 'Copied ✓';
        btn.classList.add('copied');
        window.setTimeout(function () {
          btn.textContent = orig;
          btn.classList.remove('copied');
        }, 1600);
      };

      if (navigator.clipboard && navigator.clipboard.writeText) {
        navigator.clipboard.writeText(text).then(markCopied).catch(function () {
          if (fallbackCopy(text)) markCopied();
        });
      } else if (fallbackCopy(text)) {
        markCopied();
      }
    });
  });

  // --- 4. Service Directory Category Filter ---
  let activeCategory = 'all';
  const categoryPills = Array.from(document.querySelectorAll('.filter-pills .pill'));
  const serviceCards = Array.from(document.querySelectorAll('.service-card'));

  function updateServiceCards(query) {
    const q = (query || '').trim().toLowerCase();
    let visibleCount = 0;

    serviceCards.forEach(function (card) {
      const cat = (card.dataset.category || '').toLowerCase();
      const haystack = (card.textContent + ' ' + (card.dataset.keywords || '')).toLowerCase();
      const catOk = activeCategory === 'all' || cat.split(/\s+/).includes(activeCategory);
      const queryOk = !q || haystack.includes(q);
      const show = catOk && queryOk;
      card.classList.toggle('is-hidden', !show);
      card.classList.toggle('search-hit', Boolean(q && show));
      if (show) visibleCount += 1;
    });

    const emptyNotice = document.getElementById('directory-empty');
    if (emptyNotice) {
      emptyNotice.style.display = visibleCount === 0 ? 'block' : 'none';
    }
    return visibleCount;
  }

  categoryPills.forEach(function (pill) {
    pill.addEventListener('click', function () {
      activeCategory = pill.dataset.filter || 'all';
      categoryPills.forEach(function (p) {
        p.classList.toggle('active', p === pill);
      });
      const input = document.getElementById('tour-search');
      updateServiceCards(input ? input.value : '');
    });
  });

  // --- 5. Global Quick Search Across Services, Sections & Commands ---
  const searchInput = document.getElementById('tour-search');
  const searchClear = document.getElementById('search-clear');
  const searchKbd = document.getElementById('search-kbd');
  const searchStatus = document.getElementById('search-status');
  const searchStatusText = document.getElementById('search-status-text');
  const searchResetBtn = document.getElementById('search-reset-btn');
  const sections = Array.from(document.querySelectorAll('.tour-section'));
  const codeBlocks = Array.from(document.querySelectorAll('.code-block'));

  function applySearch(rawQuery) {
    const q = (rawQuery || '').trim().toLowerCase();

    if (searchClear) searchClear.classList.toggle('visible', q.length > 0);
    if (searchKbd) searchKbd.style.display = q.length > 0 ? 'none' : '';

    const visibleServices = updateServiceCards(q);
    let matchedSections = 0;
    let matchedCommands = 0;

    codeBlocks.forEach(function (block) {
      const hit = Boolean(q && (block.textContent || '').toLowerCase().includes(q));
      block.classList.toggle('search-hit', hit);
      if (hit) matchedCommands += 1;
    });

    sections.forEach(function (sec) {
      if (!q) {
        sec.classList.remove('search-miss');
        matchedSections += 1;
        return;
      }
      const text = (sec.textContent + ' ' + (sec.dataset.keywords || '')).toLowerCase();
      const match = text.includes(q);
      sec.classList.toggle('search-miss', !match);
      if (match) matchedSections += 1;
    });

    if (searchStatus && searchStatusText) {
      if (!q) {
        searchStatus.classList.remove('visible');
      } else {
        searchStatus.classList.add('visible');
        searchStatusText.textContent =
          'Filter "' +
          rawQuery.trim() +
          '": ' +
          matchedSections +
          ' section' +
          (matchedSections === 1 ? '' : 's') +
          ', ' +
          visibleServices +
          ' service card' +
          (visibleServices === 1 ? '' : 's') +
          ', ' +
          matchedCommands +
          ' command block' +
          (matchedCommands === 1 ? '' : 's') +
          ' matched.';
      }
    }
  }

  function clearSearch() {
    if (searchInput) searchInput.value = '';
    applySearch('');
  }

  if (searchInput) {
    searchInput.addEventListener('input', function (e) {
      applySearch(e.target.value);
    });
  }
  if (searchClear) searchClear.addEventListener('click', clearSearch);
  if (searchResetBtn) searchResetBtn.addEventListener('click', clearSearch);

  document.addEventListener('keydown', function (e) {
    if (!searchInput) return;
    const tag = (document.activeElement && document.activeElement.tagName) || '';
    const isTyping = tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT';

    if ((e.key === 'k' && (e.metaKey || e.ctrlKey)) || (e.key === '/' && !isTyping)) {
      e.preventDefault();
      searchInput.focus();
      searchInput.select();
    } else if (e.key === 'Escape' && document.activeElement === searchInput) {
      clearSearch();
      searchInput.blur();
    }
  });

  // --- 6. Sticky Sidebar Active Section Tracking ---
  const tocLinks = Array.from(document.querySelectorAll('.toc-link'));
  const tocById = new Map();
  tocLinks.forEach(function (link) {
    const href = link.getAttribute('href') || '';
    if (href.startsWith('#')) {
      tocById.set(href.slice(1), link);
    }
    link.addEventListener('click', function () {
      closeDrawer();
    });
  });

  function setActiveToc(id) {
    tocLinks.forEach(function (link) {
      link.classList.toggle('active', link === tocById.get(id));
    });
  }

  if ('IntersectionObserver' in window && sections.length > 0) {
    const observer = new IntersectionObserver(
      function (entries) {
        const visible = entries
          .filter(function (entry) {
            return entry.isIntersecting;
          })
          .sort(function (a, b) {
            return a.boundingClientRect.top - b.boundingClientRect.top;
          });
        if (visible.length > 0) {
          setActiveToc(visible[0].target.id);
        }
      },
      {
        rootMargin: '-76px 0px -65% 0px',
        threshold: 0.01,
      }
    );

    sections.forEach(function (sec) {
      observer.observe(sec);
    });
  }

  if (sections.length > 0) {
    setActiveToc(sections[0].id);
  }
})();
