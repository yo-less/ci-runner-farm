(() => {
  const header = document.getElementById('header');
  if (!header) return;

  const logos = '/plugins/ci-runner-farm/assets/arcon-fold-';
  const config = document.currentScript?.dataset;
  // Preserve existing icon element IDs and media attributes, but replace the
  // stock browser-tab artwork. If none exists, add a standard SVG icon link.
  if (document.head) {
    const iconUrl = '/plugins/ci-runner-farm/assets/arcon-favicon.svg' +
      (config?.version ? '?v=' + encodeURIComponent(config.version) : '');
    const icons = Array.from(document.head.querySelectorAll('link[rel~="icon"]'));
    if (!icons.length) {
      const icon = document.createElement('link');
      icon.rel = 'icon';
      document.head.appendChild(icon);
      icons.push(icon);
    }
    for (const icon of icons) {
      icon.href = iconUrl;
      icon.type = 'image/svg+xml';
      icon.setAttribute('sizes', 'any');
    }
  }
  // DashStats uses one palette for both the live RAM gradient and its legend.
  const memoryColors = globalThis.colors;
  if (config?.colorScheme === 'arcon' && document.getElementById('sys0') &&
      Array.isArray(memoryColors) && memoryColors.slice(2, 5).join(',') === '#d77e0d,#d4ac0d,#cd5c5c') {
    memoryColors.splice(2, 3, '#4e9cf4', '#38c4d9', '#a979ec');
  }
  const logoSuffix = config?.version ? '.svg?v=' + encodeURIComponent(config.version) : '.svg';
  let destination = config?.destination || '/Compose';
  let customLogo = config?.customLogo || '';
  const systemTheme = matchMedia('(prefers-color-scheme: dark)');
  const pending = new WeakSet();
  const installed = new Set();
  const artworkTargets = new WeakMap();
  const artwork = link => {
    if (customLogo) return customLogo;
    for (let node = link; node; node = node.parentElement || node.getRootNode()?.host) {
      const color = getComputedStyle(node).backgroundColor;
      const rgba = color.match(/^rgba?\(([\d.]+),\s*([\d.]+),\s*([\d.]+)(?:,\s*([\d.]+))?\)$/);
      if (!rgba || (rgba[4] !== undefined && Number(rgba[4]) < .8)) continue;
      const luminance = .2126 * Number(rgba[1]) + .7152 * Number(rgba[2]) + .0722 * Number(rgba[3]);
      return logos + (luminance >= 140 ? 'light' : 'dark') + logoSuffix;
    }
    return logos + (systemTheme.matches ? 'dark' : 'light') + logoSuffix;
  };
  const recolor = () => {
    for (const link of installed) {
      if (!link.isConnected) { installed.delete(link); continue; }
      const image = link.querySelector('[data-arcon-header-logo]');
      if (!image) continue;
      link.href = destination;
      const desired = artwork(artworkTargets.get(link) || link);
      if (image.getAttribute('src') !== desired) image.src = desired;
    }
  };
  const replaceLogo = root => {
    const link = root.querySelector('a[href="https://unraid.net"],a[href="https://unraid.net/"],a[href="https://www.unraid.net/"]');
    if (!link || link.querySelector('[data-arcon-header-logo]')) return;
    const original = link.querySelector('img,svg');
    if (!original || pending.has(original)) return;
    pending.add(original);
    // The page stylesheet cannot reach the stock mark inside the header's shadow root.
    if (root !== header) {
      original.animate?.([{visibility: 'hidden'}, {visibility: 'visible'}],
        {duration: 1500, easing: 'steps(1, end)'});
    }

    const image = new Image();
    image.alt = '';
    image.dataset.arconHeaderLogo = '';
    image.style.cssText = 'display:block;width:184px;max-width:100%;height:40px;object-fit:contain;object-position:left center';
    const install = () => {
      if (!original.isConnected || link.querySelector('[data-arcon-header-logo]')) return;
      original.replaceWith(image);
      link.href = destination;
      link.removeAttribute('target');
      link.removeAttribute('rel');
      link.title = 'Arcon';
      link.setAttribute('aria-label', 'Arcon');
      link.addEventListener('click', () => globalThis.initab?.(destination));
      installed.add(link);
      recolor();
    };
    image.addEventListener('load', install, {once:true});
    image.addEventListener('error', () => {
      if (customLogo && image.getAttribute('src') === customLogo) {
        customLogo = '';
        image.src = artwork(link);
        recolor();
      } else {
        pending.delete(original);
      }
    });
    image.src = artwork(link);
    if (image.complete && image.naturalWidth) install();
  };

  // The left navigation tile stretches across the unused width. Position the
  // compact wordmark in the gap after its last item, without changing the grid.
  const setupCompactLogo = () => {
    const menu = document.getElementById('menu');
    const left = menu?.querySelector(':scope > .nav-tile:not(.right)');
    const right = menu?.querySelector(':scope > .nav-tile.right');
    if (!left || !right) return;
    const link = document.createElement('a');
    link.className = 'arcon-compact-logo';
    link.href = destination;
    link.title = 'Arcon';
    link.setAttribute('aria-label', 'Arcon');
    link.setAttribute('aria-hidden', 'true');
    link.tabIndex = -1;
    const image = new Image();
    image.alt = '';
    image.dataset.arconHeaderLogo = '';
    image.src = artwork(left);
    link.appendChild(image);
    link.addEventListener('click', () => globalThis.initab?.(destination));
    menu.appendChild(link);
    artworkTargets.set(link, left);
    installed.add(link);

    const update = () => {
      const nav = menu.getBoundingClientRect();
      const leftRect = left.getBoundingClientRect();
      const rightRect = right.getBoundingClientRect();
      const items = Array.from(left.querySelectorAll('.nav-item'));
      const end = Math.max(leftRect.left, ...items.map(item => item.getBoundingClientRect().right));
      const gap = rightRect.left - end;
      const desktop = ['sticky','fixed'].includes(getComputedStyle(menu).position)
        && Math.abs(leftRect.top-rightRect.top) <= 2 && nav.width > nav.height * 3;
      const height = Math.min(24, Math.max(16, nav.height - 12));
      const width = Math.min(120, height * 5);
      const visible = desktop && items.length > 0 && nav.height > 0 &&
        header.getBoundingClientRect().bottom <= 1 && nav.top <= 1 &&
        left.scrollWidth <= left.clientWidth + 1 && gap >= width + 24;
      link.dataset.visible = String(visible);
      link.setAttribute('aria-hidden', String(!visible));
      link.tabIndex = visible ? 0 : -1;
      if (!visible) return;
      link.style.left = ((end + rightRect.left) / 2 - nav.left) + 'px';
      link.style.top = (leftRect.top + leftRect.height / 2 - nav.top) + 'px';
      link.style.width = width + 'px';
      link.style.height = height + 'px';
      const desired = artwork(left);
      if (image.getAttribute('src') !== desired) image.src = desired;
    };
    let frame = null;
    const schedule = () => {
      if (frame !== null) return;
      frame = requestAnimationFrame(() => { frame = null; update(); });
    };
    window.addEventListener('scroll', schedule, {passive:true, capture:true});
    window.addEventListener('resize', schedule, {passive:true});
    if (typeof ResizeObserver !== 'undefined') {
      const resize = new ResizeObserver(schedule);
      for (const node of [header, menu, left, right]) resize.observe(node);
    }
    const changes = new MutationObserver(schedule);
    changes.observe(left, {childList:true, subtree:true, attributes:true});
    changes.observe(right, {childList:true, subtree:true, attributes:true});
    update();
  };

  const component = header.querySelector('unraid-header');
  let shadow;
  const refresh = () => {
    replaceLogo(header);
    if (component?.shadowRoot && component.shadowRoot !== shadow) {
      shadow = component.shadowRoot;
      new MutationObserver(() => replaceLogo(shadow)).observe(shadow, {childList:true, subtree:true});
    }
    if (shadow) replaceLogo(shadow);
  };
  new MutationObserver(refresh).observe(header, {childList:true, subtree:true});
  const themeObserver = new MutationObserver(recolor);
  for (const node of [document.documentElement, document.body, header]) {
    if (node) themeObserver.observe(node, {attributes:true, attributeFilter:['class','style']});
  }
  systemTheme.addEventListener('change', recolor);
  document.addEventListener('arcon-branding-change', event => {
    destination = event.detail.destination;
    customLogo = event.detail.customLogo || '';
    recolor();
    refresh();
  });
  refresh();
  setupCompactLogo();
  if (component) customElements.whenDefined('unraid-header').then(refresh);
})();
