import {pipeline,env} from './vendor/transformers.min.js';
env.allowLocalModels=false;
env.backends.onnx.wasm.numThreads=1;
env.backends.onnx.wasm.wasmPaths=new URL('./vendor/',self.location.href).href;
const lite=new URL(self.location.href).searchParams.has('lite');
const rate=16000;
const update=(text,value)=>postMessage({text,value});
// O Whisper pode repetir a última frase durante uma pausa.
// Não remover repetições apenas por coincidência de texto.
function acceptCue(cue,previous,audio,offset){
 const words=text=>text.toLocaleLowerCase('pt-BR').match(/[\p{L}\p{N}]+/gu)||[];
 const tokens=words(cue.text);
 if(!tokens.length)return false;
 if(!previous||cue.start-previous.end>1500||tokens.join(' ')!==words(previous.text).join(' '))return true;
 const from=Math.max(0,Math.round(cue.start*rate/1000)-offset);
 const to=Math.min(audio.length,Math.round(cue.end*rate/1000)-offset);
 if(to<=from)return true;
 const samples=audio.subarray(from,to);
 if(!samples.some(x=>Math.abs(x)>.0001))return false;
 // Uma frase longa inteira em uma fração de segundo indica um eco do modelo.
 return !(tokens.length>=5&&cue.end-cue.start<tokens.length*70)
}

let model;
onmessage=async({data:{audio,offset,previous}})=>{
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
   const cue={start,end,text:text.trim()};
   if(end>start&&acceptCue(cue,cues.at(-1)??previous,audio,offset))cues.push(cue)
  }
  postMessage({cues})
 }catch(e){console.error(e);postMessage({error:'O Whisper não iniciou ou ficou sem memória. Confira a rede e tente novamente com um vídeo menor.'})}
}
