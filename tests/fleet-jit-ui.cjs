const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const source = fs.readFileSync(path.join(__dirname,
  '../src/usr/local/emhttp/plugins/ci-runner-farm/RunnerFarmFleet.page'), 'utf8');

class Element {
  constructor() {
    this.style = {};
    this.dataset = {};
    this.children = [];
    this.textContent = '';
  }
  append(...children) { this.children.push(...children); }
  replaceChildren(...children) { this.children = children; }
  setAttribute(name, value) { this[name] = value; }
}

const elements = new Map();
const get = id => {
  if (!elements.has(id)) elements.set(id, new Element());
  return elements.get(id);
};

let requests = 0;
const jobStarted = '2026-04-01T10:00:00Z';
let now = Date.parse(jobStarted) + 62000;
class TestDate extends Date {
  static now() { return now; }
}
const replies = [
  {warning: 'Old warning', jit: {reason: 'Runner start failed', queued: 1}},
  {jit: {
    active: 1,
    queued: 0,
    reason: 'Waiting for a matching GitHub job',
    workers: [{
      repository: 'owner/compass', name: 'compass-1', phase: 'Running job',
      job: 'Build image', step: 'Build layers', job_started: jobStarted
    }]
  }}
];

const context = vm.createContext({
  window: {},
  document: {
    hidden: false, getElementById: get, createElement: () => new Element(),
    querySelectorAll: () => get('crf-jit-workers').children
      .flatMap(row => row.children[0].children).filter(node => node.dataset.jobStarted)
  },
  Date: TestDate,
  AbortController,
  setTimeout,
  clearTimeout,
  crfPost: async (_action, signal) => {
    assert.equal(signal.aborted, false);
    const reply = replies[requests++];
    return {github_allocation: 'jit', configured: 4, ...reply, jit: {state: 'started', ...reply.jit}};
  }
});

for (const [first, last] of [
  ['function crfFleetActive(', 'let crfUserLog'],
  ['function crfJitTag(', 'crfRefresh(); setInterval(crfRefresh,5000)']
]) {
  vm.runInContext(source.slice(source.indexOf(first), source.indexOf(last)), context);
}
vm.runInContext('let crfJitStarting = false;', context);

async function main() {
  get('crf-fleet-toolbar').offsetParent = {};
  assert.match(source, /id="crf-static-bays" style="display:none"/);
  assert.match(source, /id="crf-stats" style="display:none"/);

  context.crfRefresh();
  await new Promise(setImmediate);
  assert.equal(get('crf-fleet-loading').style.display, 'none');
  assert.equal(get('crf-static-bays').style.display, 'none');
  assert.match(get('crf-jit').children[1].textContent, /Runner start failed/);
  assert.equal(get('crf-warn').style.display, 'block');

  // In a browser the static bays have no offsetParent once JIT hides them.
  get('crf-bays-body').offsetParent = null;
  context.crfRefresh();
  await new Promise(setImmediate);
  assert.equal(requests, 2);
  assert.equal(get('crf-warn').style.display, 'none');
  assert.match(get('crf-jit').children[1].textContent, /Waiting for a matching GitHub job/);
  const detail = get('crf-jit-workers').children[0].children[1];
  assert.deepEqual(detail.children.map(node => node.textContent),
    ['owner/compass', 'Build image', 'Build layers']);
  const timer = get('crf-jit-workers').children[0].children[0].children[1];
  assert.equal(timer.textContent, '1m 2s');
  const meter = get('crf-jit').children[2];
  assert.equal(meter['aria-hidden'], 'true');
  assert.equal(meter.children.length, 4);
  assert.equal(meter.children.filter(segment => segment.className === 'crf-jit-used').length, 1);
  assert.equal(get('crf-jit-workers').children[0].dataset.state, 'running');
  now += 1000;
  context.crfUpdateJitTimers();
  assert.equal(timer.textContent, '1m 3s');
  assert.equal(get('crf-jit-workers').children[1].children[0].children.length, 1);

  get('crf-fleet-toolbar').offsetParent = null;
  context.crfRefresh();
  assert.equal(requests, 2);
  console.log('Fleet polls in JIT mode, clears stale errors, and shows job steps');
}

main().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
