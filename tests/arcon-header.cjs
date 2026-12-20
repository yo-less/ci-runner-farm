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
    getElementById: id => id === 'header' ? boot.root : null,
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

 // Compact logo: mock actual desktop WebGUI geometry, without a browser.
 {
   let bottom=90, rightStart=1000, position='sticky', navWidth=1200;
   let compact, indicators, scroll, resize, stream, timer;
   let time=Date.now();
   const rect=(left,right,top=0,height=40)=>({left,right,top,height,width:right-left});
   const left={background:'rgb(20, 23, 30)',scrollWidth:1000,clientWidth:1000,
     getBoundingClientRect:()=>rect(0,rightStart,Math.max(0,bottom)),
     querySelectorAll:()=>[{getBoundingClientRect:()=>rect(500,600)}]};
   const right={getBoundingClientRect:()=>rect(rightStart,navWidth,Math.max(0,bottom))};
   const menu={getBoundingClientRect:()=>rect(0,navWidth,Math.max(0,bottom)),
     querySelector:s=>s.includes('not(')?left:right,
     appendChild:node=>{if(node.className==='arcon-compact-logo')compact=node;else indicators=node;node.isConnected=true;}};
   const h={querySelector:()=>null,getBoundingClientRect:()=>({bottom})};
   const ctx={document:{getElementById:id=>id==='header'?h:id==='menu'?menu:null,
       currentScript:{dataset:{version:'test'}},addEventListener(){},
       createElement:()=>({dataset:{},style:{setProperty(n,v){this[n]=v;}},setAttribute(n,v){this[n]=v;},
         appendChild(node){this.image=node;},replaceChildren(...nodes){this.children=nodes;},querySelector(){return this.image;},addEventListener(){}})},
     window:{addEventListener(type,fn){if(type==='scroll')scroll=fn;else resize=fn;}},
     getComputedStyle:node=>node===menu?{position}:{backgroundColor:node.background||'rgb(20, 23, 30)'},
     matchMedia:()=>({matches:true,addEventListener(){}}),
     Image:class{dataset={};getAttribute(n){return this[n];}},
     MutationObserver:class{observe(){}},
     Date:{now:()=>time},EventSource:class{constructor(url){assert.equal(url,'/sub/ci_runner_farm');stream=this;}},
     setInterval:fn=>{timer=fn;},
     requestAnimationFrame:fn=>{ctx.raf=fn;return 1;}};
   vm.runInNewContext(source,ctx);
   assert.equal(compact.dataset.visible,'false');
   assert.equal(compact.tabIndex,-1);
   const tick=fn=>{fn();ctx.raf();};
   bottom=0;tick(scroll);
   assert.equal(compact.dataset.visible,'true');
   assert.equal(compact.style.left,'800px');
   assert.equal(compact.style.top,'20px');
   assert.equal(compact.style.width,'120px');
   assert.equal(compact.image.src,'/plugins/ci-runner-farm/assets/arcon-fold-dark.svg?v=test');
   rightStart=700;tick(resize);
   assert.equal(compact.dataset.visible,'false');
   rightStart=1000;position='static';tick(resize);
   assert.equal(compact.dataset.visible,'false');
   position='sticky';bottom=0;tick(scroll);
   assert.equal(compact.dataset.visible,'true');
   bottom=50;tick(scroll);
   assert.equal(compact.dataset.visible,'false');
   const send=(count,sample=Math.floor(time/1000))=>tick(()=>stream.onmessage({data:JSON.stringify({navbar_active:count,sampled_at:sample})}));
   assert.equal(indicators.dataset.visible,'false');
   send(3);
   assert.equal(indicators.dataset.visible,'true');
   assert.equal(indicators.style.left,'800px');
   assert.equal(indicators.children.map(x=>x.textContent).join(','),'1,2,3');
   assert.match(indicators['aria-label'],/3 active runners/);
   assert.equal(indicators.href,'/RunnerFarm');
   bottom=0;tick(scroll);
   assert.equal(compact.dataset.visible,'true');
   assert.equal(compact.style.left,'756.5px');
   assert.equal(indicators.style.left,'867px');
   rightStart=660;tick(resize);
   assert.equal(compact.dataset.visible,'false');
   assert.equal(indicators.dataset.visible,'true');
   assert.equal(indicators.children.map(x=>x.textContent).join(','),'3');
   rightStart=620;tick(resize);
   assert.equal(indicators.dataset.visible,'false');
   rightStart=1000;tick(resize);
   send(0);
   assert.equal(indicators.dataset.visible,'false');
   assert.equal(compact.style.left,'800px');
   send(4);
   assert.equal(indicators.children.map(x=>x.textContent).join(','),'1,2,3,4');
   tick(()=>stream.onerror());
   assert.equal(indicators.dataset.visible,'false');
   send(2,Math.floor(time/1000)-30);
   assert.equal(indicators.dataset.visible,'false');
   send(2);time+=30000;tick(timer);
   assert.equal(indicators.dataset.visible,'false');
   send(null);
   assert.equal(indicators.dataset.visible,'false');
   ctx.csrf_token = 'test-token';
   ctx.URLSearchParams = URLSearchParams;
   ctx.AbortSignal = AbortSignal;
   let closed = false;
   stream.close = () => { closed = true; };
   ctx.fetch = async (url, options) => {
     assert.equal(closed, true);
     assert.equal(url, '/plugins/ci-runner-farm/include/exec.php');
     assert.equal(options.body.get('action'), 'dashboard-json');
     return {ok:true,json:async()=>({navbar_active:1,sampled_at:Math.floor(time/1000)})};
   };
   timer().then(() => {
     ctx.raf();
     assert.equal(indicators.dataset.visible,'true');
     assert.equal(indicators.children[0].textContent,'1');
   });
 }
