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
    replaceWith(image) { replacement = image; this.isConnected = false; }
  };
  const link = {
    href: 'https://unraid.net',
    querySelector(selector) {
      return selector === 'img,svg' ? original : replacement;
    },
    setAttribute(name, value) { this[name] = value; },
    removeAttribute(name) { delete this[name]; },
    addEventListener() {}
  };
  return {
    link,
    root: {querySelector: () => link.href === 'https://unraid.net' ? link : null},
    image: () => replacement
  };
}

const boot = fixture();
const mounted = fixture();
const component = {shadowRoot: null};
let upgraded;
boot.root.querySelector = selector => {
  if (selector === 'unraid-header') return component;
  return boot.link.href === 'https://unraid.net' ? boot.link : null;
};
vm.runInNewContext(source, {
  document: {getElementById: () => boot.root},
  Image: class {
    dataset = {};
    style = {};
    complete = true;
    naturalWidth = 2172;
    addEventListener() {}
  },
  MutationObserver: class { observe() {} },
  customElements: {whenDefined: () => ({then(callback) { upgraded = callback; }})}
});
assert.equal(boot.link.href, '/RunnerFarm');
assert.equal(boot.image().src, '/plugins/ci-runner-farm/assets/arcon-fold.png');
component.shadowRoot = mounted.root;
upgraded();
assert.equal(mounted.link.href, '/RunnerFarm');
assert.equal(mounted.link['aria-label'], 'Arcon Runner Farm');
assert.equal(mounted.image().src, boot.image().src);
console.log('Arcon branding replaces the native boot and mounted header logos');
