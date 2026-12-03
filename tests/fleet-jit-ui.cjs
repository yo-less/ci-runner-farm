const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const source = fs.readFileSync(path.join(__dirname,
  '../src/usr/local/emhttp/plugins/ci-runner-farm/RunnerFarmFleet.page'), 'utf8');
const core = fs.readFileSync(path.join(__dirname,
  '../src/usr/local/emhttp/plugins/ci-runner-farm/include/crf-core.php'), 'utf8');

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

let requests = 0, advisoryRequests = 0;
const jobStarted = '2026-04-01T10:00:00Z';
let now = Date.parse(jobStarted) + 62000;
class TestDate extends Date {
  static now() { return now; }
}
const replies = [
  null, // first request fails before any status has rendered
  {warning: 'Old warning', jit: {reason: 'Runner start failed', severity: 'error', queued: 1}},
  {jit: {
    active: 1,
    queued: 0,
    reason: 'Waiting for a matching GitHub job',
    updated: 1775037600,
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
      .flatMap(row => row.children).filter(node => node.dataset.jobStarted)
  },
  Date: TestDate,
  crfFarmLog: () => { advisoryRequests++; },
  crfStats: () => { advisoryRequests++; },
  crfQueued: () => { advisoryRequests++; },
  crfCacheUsage: () => { advisoryRequests++; },
  AbortController,
  setTimeout,
  clearTimeout,
  crfPost: async (_action, signal) => {
    assert.equal(signal.aborted, false);
    const reply = replies[requests++];
    if(!reply) throw new Error('network unavailable');
    return {github_allocation: 'jit', configured: 4, token: true, ...reply, jit: {state: 'started', ...reply.jit}};
  }
});

for (const [first, last] of [
  ['function crfFleetActive(', 'let crfUserLog'],
  ['function crfJitTag(', 'crfRefresh(); setInterval(crfRefresh,5000)']
]) {
  vm.runInContext(source.slice(source.indexOf(first), source.indexOf(last)), context);
}
vm.runInContext('let crfJitStarting = false;', context);
vm.runInContext(core.slice(core.indexOf('function crfColorize('), core.indexOf('function crfToast(')), context);
context.crfEsc = text => String(text).replace(/</g, '&lt;');

async function main() {
  get('crf-fleet-title').offsetParent = {};
  for(const id of ['crf-fleet-toolbar','crf-fleet-activity','crf-runstats']){
    assert.match(source, new RegExp('id="'+id+'" style="display:none"'));
    get(id).style.display='none';
  }
  assert.match(source, /class="crf-fleet-spinner"/);
  assert.match(core, /justify-content:flex-start!important/);
  context.crfRefresh();
  await new Promise(setImmediate);
  assert.equal(get('crf-fleet-loading').dataset.error,'true');
  assert.match(get('crf-fleet-loading-message').textContent,/retrying/);
  assert.equal(get('crf-fleet-toolbar').style.display,'none');
  assert.equal(get('crf-fleet-activity').style.display,'none');
  assert.equal(get('crf-runstats').style.display,'none');
  assert.equal(advisoryRequests,0);
  assert.match(source, /id="crf-static-bays" style="display:none"/);
  assert.match(source, /id="crf-stats" style="display:none"/);

  context.crfRefresh();
  await new Promise(setImmediate);
  assert.equal(get('crf-fleet-loading').style.display, 'none');
  assert.equal(get('crf-fleet-toolbar').style.display, '');
  assert.equal(get('crf-fleet-activity').style.display, '');
  assert.equal(get('crf-runstats').style.display, 'none');
  assert.equal(get('crf-fleet-validate').textContent, 'Validate');
  assert.equal(advisoryRequests,4);
  assert.equal(get('crf-static-bays').style.display, 'none');
  assert.match(get('crf-jit').children[1].textContent, /Runner start failed/);
  assert.equal(get('crf-warn').style.display, 'block');
  assert.equal(get('crf-jit').dataset.severity, 'error');

  // In a browser the static bays have no offsetParent once JIT hides them.
  get('crf-bays-body').offsetParent = null;
  context.crfRefresh();
  await new Promise(setImmediate);
  assert.equal(requests, 3);
  assert.equal(get('crf-warn').style.display, 'none');
  assert.equal(get('crf-jit').dataset.severity, '');
  assert.equal(get('crf-log-poll').style.display, '');
  assert.equal(get('crf-log-poll-time').dateTime, new Date(1775037600 * 1000).toISOString());
  assert.match(get('crf-jit').children[1].textContent, /Waiting for a matching GitHub job/);
  assert.equal(get('crf-jit-execution').style.display, '');
  const [runner, status, task, timer] = get('crf-jit-workers').children[0].children;
  assert.equal(runner.textContent, 'Compass');
  assert.equal(runner.title, 'compass-1');
  assert.equal(runner.children[0].textContent, '1');
  assert.match(runner.children[0].className, /crf-jit-runner-number/);
  assert.match(source, /\.crf-jit-tag\.crf-jit-runner-number\{[^}]*background:var\(--arcon-healthy,var\(--crf-info\)\);color:var\(--background-color-1/);
  assert.equal(runner.children[0]['aria-label'], 'Runner 1');
  assert.equal(runner.children[1].textContent, 'owner/compass');
  assert.equal(get('crf-jit-workers').children[1].children[0].textContent, 'Slot 2');
  assert.equal(status.children[0].textContent, 'Running job');
  assert.equal(task.textContent, 'Build image');
  assert.equal(task.children[0].textContent, 'Build layers');
  assert.equal(timer.textContent, '1m 2s');
  const metrics = get('crf-jit').children[0].children[1];
  assert.deepEqual(metrics.children.map(metric => metric.textContent), ['1 / 4 slots', '0 queued', 'Dynamic JIT']);
  assert.equal(get('crf-jit-workers').children.length, 4);
  assert.equal(get('crf-jit-workers').children[0].dataset.state, 'running');
  now += 1000;
  context.crfUpdateJitTimers();
  assert.equal(timer.textContent, '1m 3s');
  assert.equal(get('crf-jit-workers').children[1].children[3].textContent, '—');

  // Names remain distinct for simultaneous workers and legacy identities
  // are preserved in tooltips without inventing a number.
  context.crfRenderJit({configured: 4, jit: {state: 'started', active: 3, queued: 0, workers: [
    {repository: 'owner/notenmanager', name: 'notenmanager-1'},
    {repository: 'owner/notenmanager', name: 'notenmanager-2'},
    {repository: 'owner/compass', name: 'ci-runner-jit-123456'}
  ]}});
  const names = get('crf-jit-workers').children.map(row => row.children[0]);
  assert.equal(names[0].textContent, 'Notenmanager');
  assert.equal(names[0].children[0].textContent, '1');
  assert.equal(names[1].textContent, 'Notenmanager');
  assert.equal(names[1].children[0].textContent, '2');
  assert.equal(names[2].textContent, 'Compass');
  assert.equal(names[2].title, 'ci-runner-jit-123456');
  assert.equal(names[2].children[0].textContent, 'owner/compass');
  assert.equal(names[3].textContent, 'Slot 4');
  get('crf-fleet-title').offsetParent = null;
  context.crfRefresh();
  assert.equal(requests, 3);
  const log = context.crfColorize(
    '[2026-04-01T10:00:00+0200] Runner start failed <test>\n' +
    '[2026-04-01T10:00:15+0200] Recovered · Started a single-job runner', true);
  assert.match(log, /crf-lg-time" title="2026-04-01T10:00:00\+0200">10:00:00/);
  assert.match(log, /crf-lg-history">Runner start failed &lt;test>/);
  assert.match(log, /crf-lg-ok">Recovered/);
  assert.doesNotMatch(log, /crf-lg-err/);
  console.log('Fleet polls in JIT mode, clears stale errors, and shows job steps');
}

main().catch(error => {
  console.error(error);
  process.exitCode = 1;
});

// Keep operational runner information first; deployment and cache maintenance
// are secondary panels in the main column, not in the activity sidebar.
{
  const markup=source.slice(0,source.indexOf('<style>'));
  const order=['id="crf-jit-execution"','id="crf-static-bays"','id="crf-runstats"','id="crf-deployment"','id="crf-host-buildkit"','<aside class="crf-fleet-activity"'];
  const offsets=order.map(id=>markup.indexOf(id));
  assert.ok(offsets.every((n,i)=>n>=0&&(i===0||n>offsets[i-1])), 'Fleet panels must follow runner slots and precede the activity sidebar');
  for(const id of ['id="crf-deployment"','id="crf-host-buildkit"']) assert.equal(markup.split(id).length,2);
}
