const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const source = fs.readFileSync(path.join(__dirname,
  '../src/usr/local/emhttp/plugins/ci-runner-farm/assets/arcon-header.js'), 'utf8');

function fixture() {
  let replacement;
  const original = {
    isConnected: true,
    animate(frames, options) { this.animation = {frames, options}; },
    replaceWith(image) { replacement = image; this.isConnected = false; }
  };
  const link = {
    href: 'https://unraid.net',
    isConnected: true,
    background: 'rgb(240, 240, 240)',
    querySelector(selector) {
      return selector === 'img,svg' ? original : replacement;
    },
    setAttribute(name, value) { this[name] = value; },
    removeAttribute(name) { delete this[name]; },
    addEventListener() {}
  };
  return {
    link,
    original,
    root: {querySelector: () => link.href === 'https://unraid.net' ? link : null},
    image: () => replacement
  };
}

const boot = fixture();
const mounted = fixture();
const component = {shadowRoot: null};
let upgraded, themeChanged, brandingChanged;
const favicon = {href: '/favicon.ico', setAttribute(name,value){this[name]=value;}};
boot.root.querySelector = selector => {
  if (selector === 'unraid-header') return component;
  return boot.link.href === 'https://unraid.net' ? boot.link : null;
};
vm.runInNewContext(source, {
  document: {
    getElementById: () => boot.root,
    head: {querySelectorAll: selector => {assert.equal(selector,'link[rel~="icon"]'); return [favicon];}},
    currentScript: {dataset: {version: 'test-version'}},
    addEventListener(_type, callback) { brandingChanged = callback; }
  },
  getComputedStyle: node => ({backgroundColor: node.background}),
  matchMedia: () => ({matches:false, addEventListener(_type, callback) { themeChanged = callback; }}),
  Image: class {
    dataset = {};
    style = {};
    complete = true;
    naturalWidth = 2172;
    addEventListener() {}
    getAttribute(name) { return this[name]; }
  },
  MutationObserver: class { observe() {} },
  customElements: {whenDefined: () => ({then(callback) { upgraded = callback; }})}
});
assert.equal(favicon.href, '/plugins/ci-runner-farm/assets/arcon-favicon.svg?v=test-version');
assert.equal(favicon.type, 'image/svg+xml');
assert.equal(favicon.sizes, 'any');
assert.equal(boot.link.href, '/Compose');
assert.equal(boot.image().src, '/plugins/ci-runner-farm/assets/arcon-fold-light.svg?v=test-version');
assert.match(boot.image().style.cssText, /width:184px/);
component.shadowRoot = mounted.root;
mounted.link.background = 'rgb(20, 23, 30)';
upgraded();
assert.equal(mounted.link.href, '/Compose');
assert.equal(mounted.link['aria-label'], 'Arcon');
assert.equal(boot.original.animation, undefined);
assert.equal(mounted.original.animation.frames[0].visibility, 'hidden');
assert.equal(mounted.original.animation.options.duration, 1500);
assert.equal(mounted.image().src, '/plugins/ci-runner-farm/assets/arcon-fold-dark.svg?v=test-version');
mounted.link.background = 'rgb(240, 240, 240)';
themeChanged();
assert.equal(mounted.image().src, boot.image().src);
brandingChanged({detail: {destination: '/RunnerFarm', customLogo: '/custom-logo?v=1'}});
assert.equal(boot.link.href, '/RunnerFarm');
assert.equal(mounted.link.href, '/RunnerFarm');
assert.equal(mounted.image().src, '/custom-logo?v=1');
brandingChanged({detail: {destination: '/RunnerFarm'}});
assert.equal(mounted.link.href, '/RunnerFarm');
assert.equal(mounted.image().src, '/plugins/ci-runner-farm/assets/arcon-fold-light.svg?v=test-version');
console.log('Arcon header swaps sharp vector logos on light, dark and changed backgrounds');
