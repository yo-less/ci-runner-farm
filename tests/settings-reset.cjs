const assert=require('node:assert/strict');
const fs=require('node:fs');
const vm=require('node:vm');
const path=require('node:path');
const source=fs.readFileSync(path.join(__dirname,'../src/usr/local/emhttp/plugins/ci-runner-farm/RunnerFarmSettings.page'),'utf8');
const reset=source.slice(source.indexOf('function crfResetDefaults(){'),source.indexOf('function crfTokState('));
assert.ok(reset.includes('window.confirm'));
let confirm=false, calls=0, resetEditor=0, provider=0, image=0, inputs=0;
const fields={GH_REPOS:{value:'yo-less/compass'},GITHUB_ALLOCATION:{value:'jit'},RUNNER_COUNT:{value:'4',dispatchEvent(){inputs++;}},DEPLOY_RULES:{value:'saved-rules'}};
const context=vm.createContext({
  CRF_DEFAULTS:{GH_REPOS:'unraid/repo-a unraid/repo-b',GITHUB_ALLOCATION:'static',RUNNER_COUNT:'2',DEPLOY_RULES:''},
  window:{confirm(message){calls++;assert.match(message,/ALL sections/);assert.match(message,/deployment rules/);assert.match(message,/until you click Apply/);return confirm;},crfResetDeploymentEditor(){resetEditor++;}},
  document:{getElementsByName(n){return fields[n]?[fields[n]]:[];}},
  crfProviderChange(){provider++;},crfImgSrc(){image++;},Event:class{}
});
vm.runInContext(reset,context);
context.crfResetDefaults();
assert.equal(calls,1);
assert.equal(fields.GH_REPOS.value,'yo-less/compass');
assert.equal(fields.GITHUB_ALLOCATION.value,'jit');
assert.equal(fields.DEPLOY_RULES.value,'saved-rules');
assert.equal(resetEditor+provider+image+inputs,0);
confirm=true;
context.crfResetDefaults();
assert.equal(calls,2);
assert.equal(fields.GH_REPOS.value,'unraid/repo-a unraid/repo-b');
assert.equal(fields.GITHUB_ALLOCATION.value,'static');
assert.equal(fields.DEPLOY_RULES.value,'');
assert.equal(resetEditor,1);assert.equal(provider,1);assert.equal(image,1);assert.equal(inputs,1);
assert.match(source,/class="crf-control crfs-reset" type="button" onclick="crfResetDefaults\(\)"/);
assert.match(source,/class="crf-control crf-control-primary crfs-apply" type="submit" name="Apply"/);
assert.ok(source.indexOf('class="crf-control crfs-reset"')<source.indexOf('class="crf-control crf-control-primary crfs-apply"'));
assert.match(source,/button\.crfs-reset\{[^}]*background:transparent/);
assert.match(source,/button\.crfs-apply\{[^}]*background:var\(--crf-ok\)/);
console.log('Settings reset: cancel preserves edits, confirmation restores defaults, Apply remains the primary submit action');

// The deployment editor is plain JS; compile it to detect syntax errors before packaging.
const editor=source.slice(source.lastIndexOf('<script>')+8,source.lastIndexOf('</script>'));
new vm.Script(editor);
assert.match(editor,/Automatic image publication/);
assert.match(editor,/action:'deployment-choices'/);
console.log('Deployment editor syntax and discovery controls checked');

assert.match(editor,/action:'deployment-catalog'/);
assert.match(editor,/action:'deployment-targets'/);
assert.match(editor,/rule.enabled='false'/);

// Execute the monitoring decisions in isolation, including case-insensitive
// repository matching and preservation of other rules.
{
  const helpers=editor.slice(editor.indexOf('const monitoredRepos='),editor.indexOf('function applyTarget('));
  const ctx=vm.createContext({form:{elements:{GH_REPOS:{value:'yo-less/Compass yo-less/verso'},GITHUB_ALLOCATION:{value:'jit'},DIND:{value:'true'},SHARE_DOCKER_SOCK:{value:'false'}}},rules:[{repo:'yo-less/verso'},{repo:'yo-less/compass'}]});
  vm.runInContext(helpers+'\nthis.check=canMonitor;this.add=addMonitoring;this.remove=removeRuleAt;this.restrict=restricted;',ctx);
  assert.equal(ctx.check({private:false},ctx.restrict()),false);
  assert.equal(ctx.check(null,ctx.restrict()),false);
  assert.equal(ctx.check({private:true},ctx.restrict()),true);
  ctx.add('yo-less/compass');
  assert.equal(ctx.form.elements.GH_REPOS.value,'yo-less/Compass yo-less/verso');
  ctx.remove(0,()=>false);
  assert.equal(ctx.form.elements.GH_REPOS.value,'yo-less/Compass yo-less/verso');
  ctx.rules.push({repo:'yo-less/verso'},{repo:'yo-less/verso'});
  ctx.remove(1,()=>{throw Error('must not ask while another rule exists');});
  ctx.remove(1,()=>true);
  assert.equal(ctx.form.elements.GH_REPOS.value,'yo-less/Compass');
  assert.equal(ctx.rules.length,1);
}
assert.match(source,/type="checkbox" id="crfs-deploy-monitor"/);
assert.match(editor,/wantsMonitoring&&canMonitor/);
console.log('Deployment monitoring is explicit; public repositories and shared deployment rules are protected');
