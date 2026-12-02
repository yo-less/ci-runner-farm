(() => {
  const header = document.getElementById('header');
  if (!header) return;

  const logos = '/plugins/ci-runner-farm/assets/arcon-fold-';
  const systemTheme = matchMedia('(prefers-color-scheme: dark)');
  const pending = new WeakSet();
  const installed = new Set();
  const artwork = link => {
    for (let node = link; node; node = node.parentElement || node.getRootNode()?.host) {
      const color = getComputedStyle(node).backgroundColor;
      const rgba = color.match(/^rgba?\(([\d.]+),\s*([\d.]+),\s*([\d.]+)(?:,\s*([\d.]+))?\)$/);
      if (!rgba || (rgba[4] !== undefined && Number(rgba[4]) < .8)) continue;
      const luminance = .2126 * Number(rgba[1]) + .7152 * Number(rgba[2]) + .0722 * Number(rgba[3]);
      return logos + (luminance >= 140 ? 'light' : 'dark') + '.svg';
    }
    return logos + (systemTheme.matches ? 'dark' : 'light') + '.svg';
  };
  const recolor = () => {
    for (const link of installed) {
      if (!link.isConnected) { installed.delete(link); continue; }
      const image = link.querySelector('[data-arcon-header-logo]');
      if (!image) continue;
      const desired = artwork(link);
      if (image.getAttribute('src') !== desired) image.src = desired;
    }
  };
  const replaceLogo = root => {
    const link = root.querySelector('a[href="https://unraid.net"],a[href="https://unraid.net/"],a[href="https://www.unraid.net/"]');
    if (!link || link.querySelector('[data-arcon-header-logo]')) return;
    const original = link.querySelector('img,svg');
    if (!original || pending.has(original)) return;
    pending.add(original);

    const image = new Image();
    image.alt = '';
    image.dataset.arconHeaderLogo = '';
    image.style.cssText = 'display:block;width:184px;max-width:100%;height:40px;object-fit:contain;object-position:left center';
    const install = () => {
      if (!original.isConnected || link.querySelector('[data-arcon-header-logo]')) return;
      original.replaceWith(image);
      link.href = '/RunnerFarm';
      link.removeAttribute('target');
      link.removeAttribute('rel');
      link.title = 'Arcon Runner Farm';
      link.setAttribute('aria-label', 'Arcon Runner Farm');
      link.addEventListener('click', () => globalThis.initab?.('/RunnerFarm'));
      installed.add(link);
      recolor();
    };
    image.addEventListener('load', install, {once:true});
    image.addEventListener('error', () => pending.delete(original), {once:true});
    image.src = artwork(link);
    if (image.complete && image.naturalWidth) install();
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
  refresh();
  if (component) customElements.whenDefined('unraid-header').then(refresh);
})();
