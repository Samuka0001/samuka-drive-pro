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

async function extractAudio(blob,update,signal){
 const {Input,ALL_FORMATS,BlobSource,AudioBufferSink}=await import('./vendor/media.mjs');
 const input=new Input({formats:ALL_FORMATS,source:new BlobSource(blob)});
 const limit='Escolha um vídeo de até 10 minutos.';
 try{
  const track=await input.getPrimaryAudioTrack();
  if(!track)throw Error('Sem áudio');
  const duration=await input.computeDuration();
  if(duration>600.1)throw Error(limit);
  if(!await track.canDecode())throw Error('Codec');
  const rate=16000,pcm=new Float32Array(601*rate);
  let end=0;
  for await(const {buffer,timestamp} of new AudioBufferSink(track).buffers()){
   signal.throwIfAborted();
   const channels=Array.from({length:buffer.numberOfChannels},(_,i)=>buffer.getChannelData(i));
   const start=Math.round(timestamp*rate);
   const stop=Math.round((timestamp+buffer.duration)*rate);
   if(stop>pcm.length)throw Error(limit);
   for(let i=Math.max(0,start);i<stop;i++){
    const j=Math.min(buffer.length-1,Math.floor((i-start)*buffer.sampleRate/rate));
    for(const ch of channels)pcm[i]+=ch[j]/channels.length
   }
   if(Math.floor(stop/rate)!==Math.floor(end/rate))update('Extraindo áudio…',5+14*stop/(rate*duration));
   end=Math.max(stop,end)
  }
  if(end)return pcm.slice(0,end)
 }catch(e){
  signal.throwIfAborted();
  if(e.message===limit)throw e
 }finally{input.dispose?.()}
 if(blob.size>180e6)throw Error('Este formato precisa de mais memória. Exporte em MP4 com áudio AAC.');
 try{
  const ctx=new OfflineAudioContext(1,1,16000);
  const buffer=await ctx.decodeAudioData(await blob.arrayBuffer());
  if(buffer.duration>600.1)throw Error(limit);
  const output=new OfflineAudioContext(1,Math.ceil(buffer.duration*16000),16000);
  const src=output.createBufferSource();src.buffer=buffer;src.connect(output.destination);src.start();
  return (await output.startRendering()).getChannelData(0)
 }catch(e){throw Error(e.message===limit?limit:'Não consegui ler o áudio. Use um vídeo MP4 ou MOV com áudio AAC.')}
}

function transcribe(remote){
 const dialog=$('modal'),body=modal('Transcrição'),form=el('div');form.id='trForm';body.append(form);
 let file,worker,url,cues,busy=false;
 const controller=new AbortController();
 const picker=el('input');picker.type='file';picker.accept='video/*,.mov,.mp4,.webm,.mkv';picker.hidden=true;
 const name=el('small',remote?.name||'Até 10 minutos');
 const choose=btn('Escolher vídeo do aparelho',()=>picker.click());
 choose.hidden=!!remote;
 const formats=el('select');formats.id='outputType';
 for(const [key,label] of Object.entries({srt:'SRT · CapCut',txt:'TXT · Texto completo',timed:'TXT · Com minutagem',vtt:'VTT · Legendas web',json:'JSON · Trechos e tempos'}))formats.add(new Option(label,key));
 const label=el('label','Formato de saída');label.htmlFor=formats.id;
 const note=el('small','Processamento no aparelho. Primeiro uso baixa cerca de 100 MB. Mantenha a tela aberta.');
 const status=el('p','');status.setAttribute('role','status');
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
  worker?.terminate();busy=false;choose.disabled=false;start.disabled=false;$('close').textContent='Fechar';
  if(error){status.textContent=error;bar.hidden=true;return}
  start.hidden=true;update('Transcrição pronta',100);prepare()
 }
 dialog.addEventListener('close',()=>{controller.abort();worker?.terminate();clear();body.replaceChildren();$('close').textContent='Fechar'},{once:true});
 async function run(){
  if(busy)return;
  busy=true;start.disabled=true;choose.disabled=true;$('close').textContent='Cancelar';
  const {signal}=controller;
  try{
   let blob=file;
   if(remote){
    update('Baixando vídeo do Drive…',2);
    if(typeof fetchMedia16==='function')blob=await fetchMedia16(remote,Number.MAX_SAFE_INTEGER,signal,(n,total)=>update('Baixando vídeo · '+Math.round(n*100/total)+'%',5*n/total));else{
    const headers=remote.resourceKey?{'X-Goog-Drive-Resource-Keys':remote.id+'/'+remote.resourceKey}:{};
    const response=await req(API+'files/'+encodeURIComponent(remote.id)+'?alt=media&supportsAllDrives=true',{headers,signal});
    blob=await response.blob()}
   }
   update('Extraindo áudio…',5);
   const audio=await extractAudio(blob,update,signal);
   signal.throwIfAborted();
   if(!audio.some(x=>Math.abs(x)>.002))throw Error('Áudio silencioso. Escolha outro vídeo.');
   update('Iniciando Whisper…',20);
   worker=new Worker('./whisper-worker.js',{type:'module'});
   worker.onerror=()=>finish('Não foi possível iniciar o Whisper. Atualize o navegador e tente de novo.');
   worker.onmessage=({data})=>{
    if(data.error)return finish(data.error);
    if(data.cues){cues=data.cues;return finish(cues.length?null:'Nenhuma fala reconhecida.')}
    update(data.text,data.value)
   };
   worker.postMessage(audio,[audio.buffer])
  }catch(e){if(!signal.aborted)finish(e.message||'Não foi possível processar o vídeo.')}
 }
}
