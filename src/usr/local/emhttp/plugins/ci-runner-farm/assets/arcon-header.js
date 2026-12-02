(() => {
  const header = document.getElementById('header');
  if (!header) return;

  const logo = '/plugins/ci-runner-farm/assets/arcon-fold.png';
  const pending = new WeakSet();
  const replaceLogo = root => {
    const link = root.querySelector('a[href="https://unraid.net"],a[href="https://unraid.net/"],a[href="https://www.unraid.net/"]');
    if (!link || link.querySelector('[data-arcon-header-logo]')) return;
    const original = link.querySelector('img,svg');
    if (!original || pending.has(original)) return;
    pending.add(original);

    const image = new Image();
    image.alt = '';
    image.src = logo;
    image.dataset.arconHeaderLogo = '';
    image.style.cssText = 'display:block;width:144px;max-width:100%;height:34px;object-fit:cover;border-radius:4px;background:#101317';
    const install = () => {
      if (!original.isConnected || link.querySelector('[data-arcon-header-logo]')) return;
      original.replaceWith(image);
      link.href = '/RunnerFarm';
      link.removeAttribute('target');
      link.removeAttribute('rel');
      link.title = 'Arcon Runner Farm';
      link.setAttribute('aria-label', 'Arcon Runner Farm');
      link.addEventListener('click', () => globalThis.initab?.('/RunnerFarm'));
    };
    if (image.complete && image.naturalWidth) install();
    else image.addEventListener('load', install, {once:true});
    image.addEventListener('error', () => pending.delete(original), {once:true});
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
  refresh();
  if (component) customElements.whenDefined('unraid-header').then(refresh);
})();
