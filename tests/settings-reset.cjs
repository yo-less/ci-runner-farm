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
