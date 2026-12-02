const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const page = fs.readFileSync(path.join(__dirname,
  '../src/usr/local/emhttp/plugins/ci-runner-farm/RunnerFarmDashboard.page'), 'utf8');
const elements = new Map();
let stream;
const element = id => {
  if (!elements.has(id)) elements.set(id, {textContent: '', dataset: {}});
  return elements.get(id);
};
vm.runInNewContext(page.match(/<script>([\s\S]*?)<\/script>/)[1], {
  document: {getElementById: element},
  EventSource: class { constructor() { stream = this; } },
  setInterval() {}
});
const send = data => stream.onmessage({data: JSON.stringify(data)});
const value = id => element('crfw-' + id).textContent;
send({mode: 'jit', state: 'started', allocated: 0, capacity: 4, queued: 0});
assert.equal(value('state'), 'Scheduler online');
assert.equal(value('value-1'), '0 / 4');
assert.equal(value('value-2'), '0');
send({mode: 'jit', state: 'draining', allocated: 1, capacity: 4, queued: null});
assert.equal(value('state'), 'Draining');
assert.equal(value('value-2'), '–');
send({up: 3, busy: 1, idle: 2});
assert.equal(value('label-1'), 'Runners up');
assert.equal(value('value-3'), '2');
stream.onerror();
assert.equal(value('value-1'), '–');
console.log('Dashboard distinguishes a live idle scheduler, draining, static runners, and dropped telemetry');
