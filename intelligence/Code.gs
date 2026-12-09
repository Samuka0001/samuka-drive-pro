// Samuka Intelligence Core 0.1 — Google Apps Script V8.
// Deploy as owner. A separate high-entropy pairing token is required for every POST.
const MODEL = 'nvidia/nemotron-3-ultra-550b-a55b';
const ENDPOINT = 'https://integrate.api.nvidia.com/v1/chat/completions';
const VERSION = 'samuka-core-v1';
const MAX_PROMPT = 350000;
const MAX_DAILY = 10;
function setupSamuka() {
  const p = PropertiesService.getScriptProperties();
  if (!p.getProperty('PAIR_TOKEN')) p.setProperty('PAIR_TOKEN', Utilities.getUuid().replace(/-/g,'') + Utilities.getUuid().replace(/-/g,''));
  if (!p.getProperty('MEMORY_FOLDER_ID')) p.setProperty('MEMORY_FOLDER_ID', DriveApp.createFolder('Samuka Memory — Intelligence').getId());
  // Read the token privately in Project settings > Script properties. Never log it.
  return 'Setup complete. Add NVIDIA_API_KEY in Script properties and deploy.';
}
function reply(x) { return ContentService.createTextOutput(JSON.stringify(x)).setMimeType(ContentService.MimeType.JSON); }
function fail(code) { return {ok:false,code}; }
function equalToken(a,b) {
  if(typeof a!=='string'||typeof b!=='string'||b.length!==64||a.length!==64) return false;
  let n=0; for(let i=0;i<64;i++) n|=a.charCodeAt(i)^b.charCodeAt(i); return n===0;
}
function digest(s) { return Utilities.computeDigest(Utilities.DigestAlgorithm.SHA_256,s,Utilities.Charset.UTF_8).map(b=>(b&255).toString(16).padStart(2,'0')).join(''); }
function doGet() { return reply(fail('POST_REQUIRED')); }
function doPost(e) {
  try {
    const raw=e&&e.postData&&e.postData.contents;
    if(typeof raw!=='string'||raw.length>MAX_PROMPT*2+10000) return reply(fail('REQUEST_SIZE'));
    let q;try{q=JSON.parse(raw);}catch{return reply(fail('BAD_JSON'));}
    const p=PropertiesService.getScriptProperties();
    if(!q||!equalToken(q.token,p.getProperty('PAIR_TOKEN'))) return reply(fail('UNAUTHORIZED'));
    if(q.version!==VERSION) return reply(fail('VERSION_MISMATCH'));
    if(q.action==='ping') return reply({ok:true,version:VERSION,model:MODEL,configured:!!(p.getProperty('NVIDIA_API_KEY')&&p.getProperty('MEMORY_FOLDER_ID')),dailyLimit:MAX_DAILY});
    if(q.action!=='analyze') return reply(fail('ACTION_NOT_ALLOWED'));
    if(typeof q.prompt!=='string'||q.prompt.length<100||q.prompt.length>MAX_PROMPT||!q.prompt.includes('"analysisId":"samuka-core-v1"')) return reply(fail('PROMPT_INVALID'));
    const api=p.getProperty('NVIDIA_API_KEY'), folderId=p.getProperty('MEMORY_FOLDER_ID');
    if(!api||!folderId) return reply(fail('NOT_CONFIGURED'));
    const lock=LockService.getScriptLock();if(!lock.tryLock(1000)) return reply(fail('BUSY'));
    try {
      const folder=DriveApp.getFolderById(folderId);
      const name='analysis-'+digest(VERSION+'\n'+MODEL+'\n'+q.prompt)+'.json';
      const files=folder.getFilesByName(name);let prior=null;
      if(files.hasNext()) { prior=files.next(); if(files.hasNext()) return reply(fail('MEMORY_DUPLICATE')); }
      if(prior&&q.refresh!==true) {
        let old;try{old=JSON.parse(prior.getBlob().getDataAsString());}catch{}
        if(old&&old.model===MODEL&&validDraft(old.draft))return reply({ok:true,model:MODEL,cached:true,draft:old.draft});
      }
      const day=Utilities.formatDate(new Date(),'UTC','yyyy-MM-dd');
      const countKey='COUNT_'+day; const count=Number(p.getProperty(countKey)||0);
      if(!Number.isFinite(count)||count>=MAX_DAILY)return reply(fail('DAILY_LIMIT'));
      // Reserve one request before the call. Never retry automatically.
      p.setProperty(countKey,String(count+1));
      Object.keys(p.getProperties()).filter(k=>/^COUNT_\d{4}-\d{2}-\d{2}$/.test(k)&&k!==countKey).forEach(k=>p.deleteProperty(k));
      let r;try{r=UrlFetchApp.fetch(ENDPOINT,{method:'post',contentType:'application/json',headers:{Authorization:'Bearer '+api},payload:JSON.stringify({model:MODEL,messages:[{role:'user',content:q.prompt}],temperature:0.6,max_tokens:16384,chat_template_kwargs:{enable_thinking:true},stream:false}),muteHttpExceptions:true,followRedirects:false});}catch{return reply(fail('PROVIDER_NETWORK'));}
      const status=r.getResponseCode();if(status!==200)return reply(fail('NVIDIA_HTTP_'+status));
      let body;try{body=JSON.parse(r.getContentText());}catch{return reply(fail('PROVIDER_JSON'));}
      const choice=body.choices&&body.choices[0];if(!choice||choice.finish_reason!=='stop')return reply(fail('PROVIDER_INCOMPLETE'));
      const draft=parseDraft(choice.message&&choice.message.content);if(!validDraft(draft))return reply(fail('DRAFT_INVALID'));
      // Cache the draft only, not the original transcript or the API key. Client revalidates editorial criteria.
      const record=JSON.stringify({model:MODEL,version:VERSION,createdAt:new Date().toISOString(),draft});
      let saved=true;try{if(prior)prior.setContent(record);else folder.createFile(name,record,MimeType.PLAIN_TEXT);}catch{saved=false;}
      return reply({ok:true,model:MODEL,cached:false,memorySaved:saved,draft});
    }finally{lock.releaseLock();}
  }catch{return reply(fail('CORE_ERROR'));}
}
function parseDraft(t) {
  if(typeof t!=='string'||t.length>100000)return null;
  t=t.trim().replace(/^```(?:json)?\s*/i,'').replace(/\s*```$/,'');
  try{return JSON.parse(t);}catch{return null;}
}
function validDraft(d) {
  return !!d&&d.analysisId===VERSION&&Array.isArray(d.cuts)&&d.cuts.length>0&&d.cuts.length<=30&&d.cuts.every(c=>c&&Number.isSafeInteger(c.startId)&&Number.isSafeInteger(c.endId)&&c.startId>0&&c.endId>c.startId&&typeof c.c==='string'&&c.c.length<=40&&Array.isArray(c.r)&&c.r.length===5&&c.r.every(n=>Number.isInteger(n)&&n>=0&&n<=4)&&['title','reason','hook','caption'].every(k=>typeof c[k]==='string'&&c[k].trim()&&c[k].length<=1000));
}
