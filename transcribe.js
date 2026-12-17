const driveTranscriptionMinutes=30;
if($('transcribe'))$('transcribe').onclick=()=>transcribe();

function transcript(cues,format){
 function stamp(ms){
  const pad=n=>String(n).padStart(2,'0');
  return [Math.floor(ms/3600000),Math.floor(ms/60000)%60,Math.floor(ms/1000)%60].map(pad).join(':')+
   (format==='srt'?',':'.')+String(ms%1000).padStart(3,'0')
 }
 if(format==='json')return JSON.stringify(cues.map(c=>({...c,start:stamp(c.start),end:stamp(c.end)})),null,2);
 if(format==='txt')return cues.map(c=>c.text).join(' ');
 return (format==='vtt'?'WEBVTT\n\n':'')+cues.map((c,i)=>{
  const range=stamp(c.start)+' --> '+stamp(c.end);
  if(format==='timed')return '['+range+'] '+c.text;
  return (format==='srt'?(i+1)+'\n':'')+range+'\n'+(format==='vtt'?c.text.replaceAll('&','&amp;').replaceAll('<','&lt;'):c.text)
 }).join('\n\n')+'\n'
}

const lightWhisper=/iPhone|iPad|iPod|Android/i.test(navigator.userAgent)||navigator.maxTouchPoints>1;
function driveAudioSource(f,StreamSource,signal){
 const size=Number(f.size);
 if(!Number.isSafeInteger(size)||size<=0)throw Error('Confira o tamanho do vídeo ou escolha o arquivo pelo aparelho.');
 const endpoint=typeof fileUrl12==='function'?fileUrl12(f,{alt:'media'}):API+'files/'+encodeURIComponent(f.id)+'?alt=media&supportsAllDrives=true';
 const key=f.resourceKey?{'X-Goog-Drive-Resource-Keys':f.id+'/'+f.resourceKey}:{};
 return new StreamSource({getSize:()=>size,maxCacheSize:2*1024*1024,prefetchProfile:'network',
  read(start,end){
   let cursor=start;
   return new ReadableStream({async pull(controller){
    signal.throwIfAborted();
    const stop=Math.min(cursor+2*1024*1024,end,size);
    if(stop<=cursor){controller.close();return}
    const r=await req(endpoint,{signal,headers:{...key,Range:'bytes='+cursor+'-'+(stop-1)}});
    if(r.status!==206&&!(cursor===0&&stop===size&&r.status===200)){await r.body?.cancel();throw Error('O Drive não permitiu a leitura parcial. Selecione o vídeo pelo aparelho.')}
    const bytes=new Uint8Array(await r.arrayBuffer());
    if(bytes.length!==stop-cursor)throw Error('Leitura incompleta. Tente novamente.');
    cursor=stop;controller.enqueue(bytes);
    if(cursor>=end)controller.close()
   }})
  }
 })
}

async function extractAudio(blob,update,signal,consume){
 const {Input,ALL_FORMATS,BlobSource,StreamSource,AudioBufferSink}=await import('./vendor/media.mjs');
 const input=new Input({formats:ALL_FORMATS,source:blob instanceof Blob?new BlobSource(blob,{maxCacheSize:2*1024*1024}):driveAudioSource(blob,StreamSource,signal)});
 // Um segundo de tolerância para arredondamento do contêiner.
 const maxSeconds=driveTranscriptionMinutes*60+1;
 const rate=16000,capacity=16*rate,limit=`Escolha um vídeo de até ${driveTranscriptionMinutes} minutos.`;
 let pcm=new Float32Array(capacity),base=0,used=0,duration=0;
 async function flush(final){
  let n=used;
  if(!final){
   let min=Infinity;
   for(let j=used;j>13*rate;j-=800){
    let energy=0;
    for(let i=j-800;i<j;i++)energy+=pcm[i]*pcm[i];
    if(energy<min){min=energy;n=j-400}
   }
  }
  const audio=pcm.slice(0,n);
  pcm.copyWithin(0,n,used);used-=n;pcm.fill(0,used);
  signal.throwIfAborted();
  await consume(audio,base,base+n,duration);
  signal.throwIfAborted();
  base+=n
 }
 async function append(buffer,timestamp){
  const channels=Array.from({length:buffer.numberOfChannels},(_,i)=>buffer.getChannelData(i));
  const start=Math.round(timestamp*rate),stop=Math.round((timestamp+buffer.duration)*rate);
  if(stop>maxSeconds*rate)throw Error(limit);
  while(base+used<stop){
   const end=Math.min(stop,base+capacity);
   for(let i=base+used;i<end;i++){
    if(i<start)continue;
    const j=Math.min(buffer.length-1,Math.floor((i-start)*buffer.sampleRate/rate));
    for(const ch of channels)pcm[i-base]+=ch[j]/channels.length
   }
   used=end-base;
   if(used===capacity)await flush(false)
  }
 }
 try{
  const track=await input.getPrimaryAudioTrack();
  if(!track)throw Error('O vídeo não tem faixa de áudio.');
  if(await input.computeDuration()>maxSeconds)throw Error(limit);
  duration=await track.computeDuration();
  if(!Number.isFinite(duration)||duration<=0||duration>maxSeconds)throw Error(limit);
  if(await track.canDecode()){
   for await(const {buffer,timestamp} of new AudioBufferSink(track).buffers()){
    signal.throwIfAborted();await append(buffer,timestamp)
   }
  }else{
   // Web Audio só em clipes pequenos, para não decodificar um filme inteiro.
   if(!(blob instanceof Blob)||blob.size>24e6||duration>30)throw Error('O navegador não decodifica este áudio em partes. Tente um MP4 com áudio AAC no Safari atualizado.');
   const ctx=new OfflineAudioContext(1,1,rate);
   await append(await ctx.decodeAudioData(await blob.arrayBuffer()),0)
  }
  if(Math.abs((base+used)/rate-duration)>1)throw Error('Áudio com lacunas. Exporte novamente como MP4 com áudio AAC.');
  if(used)await flush(true)
 }finally{pcm=null;input.dispose?.()}
}

// Apenas o último trabalho interrompido. A chave é derivada de amostras do arquivo.
async function resumable(blob){
 const key='drive.transcription.v4.pt',empty={end:0,cues:[]};
 try{
  const samples=blob instanceof Blob?await Promise.all([0,.5,.95].map(async p=>{
   const a=Math.floor(blob.size*p);return new Uint8Array(await blob.slice(a,a+32768).arrayBuffer())
  })):[];
  const bytes=await new Blob([JSON.stringify([blob.id,blob.size,blob.modifiedTime,blob.name]),...samples]).arrayBuffer();
  const hash=await crypto.subtle.digest('SHA-256',bytes);
  const secret=await crypto.subtle.importKey('raw',hash,'AES-GCM',false,['encrypt','decrypt']);
  const read=async()=>{
   try{
    const {iv,data,expires}=JSON.parse(localStorage.getItem(key));
    if(Date.now()>expires){localStorage.removeItem(key);return empty}
    const raw=await crypto.subtle.decrypt({name:'AES-GCM',iv:new Uint8Array(iv)},secret,Uint8Array.from(atob(data),c=>c.charCodeAt(0)));
    return JSON.parse(new TextDecoder().decode(raw))
   }catch{return empty}
  };
  const save=async(end,cues)=>{
   try{
    const iv=crypto.getRandomValues(new Uint8Array(12));
    const raw=new TextEncoder().encode(JSON.stringify({end,cues}));
    const encrypted=new Uint8Array(await crypto.subtle.encrypt({name:'AES-GCM',iv},secret,raw));
    const data=btoa(Array.from(encrypted,x=>String.fromCharCode(x)).join(''));
    localStorage.setItem(key,JSON.stringify({iv:[...iv],data,expires:Date.now()+86400000}))
   }catch{}
  };
  return {state:await read(),save,clear(){try{localStorage.removeItem(key)}catch{}}}
 }catch{return {state:empty,save:async()=>{},clear(){}}}
}
function transcribe(remote){
 const dialog=$('modal'),body=modal('Transcrição'),form=el('div');form.id='trForm';body.append(form);
 let file,worker,url,cues,busy=false;
 const controller=new AbortController();
 const picker=el('input');picker.type='file';picker.accept='video/*,.mov,.mp4,.webm,.mkv';picker.hidden=true;
 const name=el('small',remote?.name||`Até ${driveTranscriptionMinutes} minutos`);
 const choose=btn('Escolher vídeo do aparelho',()=>picker.click());
 choose.hidden=!!remote;
 const formats=el('select');formats.id='outputType';
 for(const [key,label] of Object.entries({srt:'SRT · CapCut',txt:'TXT · Texto completo',timed:'TXT · Com minutagem',vtt:'VTT · Legendas web',json:'JSON · Trechos e tempos'}))formats.add(new Option(label,key));
 const label=el('label','Formato de saída');label.htmlFor=formats.id;
 const note=el('small',lightWhisper?'Português · Por trechos · Whisper Tiny. Cerca de 65 MB no primeiro uso. Mantenha a tela aberta.':'Português · Processamento no aparelho. Cerca de 100 MB no primeiro uso.');
 const status=el('p','');
 const standalone=dialog.tagName==='SECTION';
 const marker='drive.tr.stage';
 function stage(value){try{if(value)localStorage.setItem(marker,value);else localStorage.removeItem(marker)}catch{}}
 try{const last=localStorage.getItem(marker);if(last)note.textContent='Última etapa interrompida — '+last+'. Selecione o mesmo arquivo para continuar.'}catch{}status.setAttribute('role','status');
 const bar=el('progress');bar.max=100;bar.hidden=true;bar.setAttribute('aria-label','Progresso');
 const download=el('a','Baixar transcrição','action primary');download.hidden=true;
 const start=btn('Transcrever',run,'primary');start.disabled=!remote;
 form.append(picker,choose,name,label,formats,note,bar,status,start,download);
 function clear(){if(url)URL.revokeObjectURL(url);url=null;download.hidden=true}
 function prepare(){
  if(!cues)return;
  clear();
  const fmt=formats.value,ext=fmt==='timed'?'txt':fmt;
  url=URL.createObjectURL(new Blob([transcript(cues,fmt)],{type:'application/octet-stream'}));
  download.href=url;download.download=(remote||file).name.replace(/\.[^.]+$/,'')+(fmt==='timed'?'-tempos':'')+'.'+ext;
  download.textContent='Baixar transcrição .'+ext;download.hidden=false
 }
 formats.onchange=prepare;
 picker.onchange=()=>{
  if(!picker.files.length)return;
  file=picker.files[0];name.textContent=file.name;clear();cues=null;
  status.textContent='';bar.hidden=true;start.hidden=false;start.disabled=false
 };
 function update(text,value){status.textContent=text;bar.hidden=false;bar.value=value}
 function finish(error){
  stage();if(standalone)$('close').hidden=true;
  worker?.terminate();worker=null;busy=false;choose.disabled=false;start.disabled=false;$('close').textContent='Fechar';
  if(error){status.textContent=error;bar.hidden=true;return}
  start.hidden=true;update('Transcrição pronta',100);prepare()
 }
 dialog.addEventListener('close',function cleanup(){if(dialog.open&&body.contains(form))return;dialog.removeEventListener('close',cleanup);stage();controller.abort();worker?.terminate();clear();if(body.contains(form))body.replaceChildren();$('close').textContent='Fechar'});
 async function run(){
  if(busy)return;
  busy=true;start.disabled=true;choose.disabled=true;$('close').textContent='Cancelar';
  const {signal}=controller;
  try{
   const blob=file||remote;
   if(standalone)$('close').hidden=false;stage('leitura do áudio');update('Lendo áudio…',1);
   const checkpoint=await resumable(blob);
   let completed=checkpoint.state.end,passes=0;
   const result=checkpoint.state.cues;
   if(completed)update('Retomando em '+Math.floor(completed/16000)+' s…',2);
   await extractAudio(blob,update,signal,async(audio,offset,end,duration)=>{
    if(end<=completed)return;
    if(offset<completed){audio=audio.slice(completed-offset);offset=completed}
    const progress=3+95*offset/16000/duration;
    const message='Transcrevendo · '+Math.floor(offset/16000)+' de '+Math.ceil(duration)+' s';
    update(message,progress);
    if(audio.some(x=>Math.abs(x)>.002)){
     if(!worker){
      signal.throwIfAborted();
      stage('inicialização do Whisper');worker=new Worker('./whisper-worker.js?v=5'+(lightWhisper?'&lite=1':''),{type:'module'});
      update('Iniciando Whisper…',progress)
     }
     const batch=await new Promise((resolve,reject)=>{
      const cancel=()=>reject(new DOMException('Cancelado','AbortError'));
      signal.addEventListener('abort',cancel,{once:true});
      worker.onerror=()=>reject(Error('Não foi possível iniciar o Whisper.'));
      worker.onmessage=({data})=>{
       if(data.error)return reject(Error(data.error));
       if(data.cues){signal.removeEventListener('abort',cancel);resolve(data.cues)}
       else {stage(data.text.startsWith('Carregando')?'carregamento do modelo':'reconhecimento de fala');update(data.text||message,progress)}
      };
      worker.postMessage({audio,offset,previous:result.at(-1)},[audio.buffer])
     });
     result.push(...batch);
     if(lightWhisper&&++passes%5===0){worker.terminate();worker=null}
    }
    stage('leitura do áudio');completed=end;
    await checkpoint.save(end,result);
    update('Concluído · '+Math.floor(end/16000)+' s',Math.min(99,3+95*end/16000/duration))
   });
   signal.throwIfAborted();
   cues=result;checkpoint.clear();
   finish(cues.length?null:'Nenhuma fala reconhecida.')
  }catch(e){if(!signal.aborted)finish(e.message||'Não foi possível processar o vídeo.')}
 }
}
