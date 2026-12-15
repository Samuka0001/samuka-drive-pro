import {pipeline,env} from './vendor/transformers.min.js';
env.allowLocalModels=false;
env.backends.onnx.wasm.numThreads=1;
env.backends.onnx.wasm.wasmPaths=new URL('./vendor/',self.location.href).href;
const lite=new URL(self.location.href).searchParams.has('lite');
const rate=16000;
const update=(text,value)=>postMessage({text,value});
let model;
onmessage=async({data:{audio,offset}})=>{
 try{
  const sizes=new Map();
  const asr=model??=await pipeline('automatic-speech-recognition',lite?'Xenova/whisper-tiny':'Xenova/whisper-base',{
   session_options:{enableCpuMemArena:false,enableMemPattern:false},dtype:'q8',device:'wasm',progress_callback:p=>{
    if(p.status!=='progress')return;
    sizes.set(p.file,p.loaded);
    const mb=Math.round([...sizes.values()].reduce((x,y)=>x+y,0)/1e6);
    update('Carregando Whisper · '+mb+' MB',20+Math.min(30,mb*.36))
   }
  });
  const cues=[];
  postMessage({text:'Transcrevendo · '+Math.floor(offset/rate)+' s'});
  const result=await asr(audio,{language:'portuguese',task:'transcribe',return_timestamps:true});
  const chunks=result.chunks?.length?result.chunks:[{text:result.text,timestamp:[0,null]}];
  for(const {text,timestamp:[s,e]} of chunks){
   const start=Math.max(cues.at(-1)?.end||0,Math.round((offset/rate+(s??0))*1000));
   const end=Math.round(Math.min((offset+audio.length)/rate,offset/rate+(e??Infinity))*1000);
   if(text.trim()&&end>start)cues.push({start,end,text:text.trim()})
  }
  postMessage({cues})
 }catch(e){console.error(e);postMessage({error:'O Whisper não iniciou ou ficou sem memória. Confira a rede e tente novamente com um vídeo menor.'})}
}
