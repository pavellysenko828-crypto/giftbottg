// Deploy as giftdrop-v1 with gateway JWT verification OFF. Telegram is verified below.
const env = (name:string) => {const v=Deno.env.get(name); if(!v) throw new Error('configuration'); return v};
const enc=new TextEncoder();
const cors={'Access-Control-Allow-Origin':'*','Access-Control-Allow-Headers':'content-type','Access-Control-Allow-Methods':'POST, OPTIONS','Cache-Control':'no-store'};
const reply=(body:unknown,status=200)=>Response.json(body,{status,headers:cors});
const uuid=/^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/i;
async function verify(raw:string,token:string){
  const data=new URLSearchParams(raw), hash=data.get('hash')||'';
  if(!/^[a-f0-9]{64}$/i.test(hash)||new Set(data.keys()).size!==[...data.keys()].length) return null;
  data.delete('hash');data.sort();
  const msg=[...data].map(([key,v])=>key+'='+v).join('\n');
  const algo={name:'HMAC',hash:'SHA-256'};
  const key=await crypto.subtle.importKey('raw',enc.encode('WebAppData'),algo,false,['sign']);
  const secret=await crypto.subtle.sign('HMAC',key,enc.encode(token));
  const mac=await crypto.subtle.importKey('raw',secret,algo,false,['verify']);
  const bytes=Uint8Array.from(hash.match(/../g)!,h=>parseInt(h,16));
  if(!await crypto.subtle.verify('HMAC',mac,bytes,enc.encode(msg))) return null;
  const age=Date.now()/1000-Number(data.get('auth_date'));
  if(!Number.isFinite(age)||age < -30 ||age>3600) return null;
  const user=JSON.parse(data.get('user')||'null');
  if(!Number.isSafeInteger(user?.id)||user.id<1||user.is_bot) return null;
  const s=data.get('start_param')||'';
  return {uid:user.id,referral:s.startsWith('ref_')&&uuid.test(s.slice(4))?s.slice(4):null};
}
async function rpc(name:string,args:Record<string,unknown>){
  const key=env('SUPABASE_SERVICE_ROLE_KEY');
  const res=await fetch(env('SUPABASE_URL')+'/rest/v1/rpc/giftdrop_'+name+'_v1',{method:'POST',headers:{apikey:key,Authorization:'Bearer '+key,'Content-Type':'application/json'},body:JSON.stringify(args),signal:AbortSignal.timeout(6000)});
  if(!res.ok) throw new Error('storage');return await res.json();
}
async function bot(method:string,args:Record<string,unknown>={}){
  const res=await fetch('https://api.telegram.org/bot'+env('GIFTDROP_BOT_TOKEN')+'/'+method,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(args),signal:AbortSignal.timeout(6000)});
  const json=await res.json();if(!res.ok||!json.ok) throw new Error('telegram');return json.result;
}
let botName='';let checkedAt=0;
async function ready(){
  if(botName&&Date.now()-checkedAt<60000) return botName;
  const me=await bot('getMe');
  const admin=await bot('getChatMember',{chat_id:'@giftdefence',user_id:me.id});
  if(!['creator','administrator'].includes(admin.status)||!/^[a-z0-9_]+$/i.test(me.username)) throw new Error('admin');
  botName=me.username;checkedAt=Date.now();return botName;
}
async function member(uid:number){
  const m=await bot('getChatMember',{chat_id:'@giftdefence',user_id:uid});
  if(m.user?.id!==uid) throw new Error('telegram');
  if(['member','administrator','creator'].includes(m.status)) return true;
  if(m.status==='restricted'&&typeof m.is_member==='boolean') return m.is_member;
  if(['left','kicked'].includes(m.status)) return false;
  throw new Error('telegram');
}
Deno.serve(async req=>{
  if(req.method==='OPTIONS')return new Response(null,{headers:cors});
  if(req.method!=='POST'||!req.headers.get('content-type')?.startsWith('application/json'))return reply({error:'request'},400);
  if(Number(req.headers.get('content-length'))>20000)return reply({error:'size'},413);
  const body=await req.json().catch(()=>null);
  try{
    if(body?.action==='draw'){
      if(typeof body.nonce!=='string'||!uuid.test(body.nonce))return reply({error:'request'},400);
      const task=await rpc('draw',{nonce:body.nonce,candidate:null,verdict:null});
      if(!task)return reply({error:'expired'},403);
      if(!task.complete){
        await ready();
        const verdict=await member(Number(task.candidate));
        const saved=await rpc('draw',{nonce:task.nonce,candidate:task.candidate,verdict});
        if(!saved?.accepted)throw new Error('storage');
      }
      return reply({ok:true});
    }
    if(body?.action!=='visit'||typeof body.initData!=='string'||body.initData.length>16000)return reply({error:'request'},400);
    const auth=await verify(body.initData,env('GIFTDROP_BOT_TOKEN'));
    if(!auth)return reply({error:'auth'},401);
    const name=await ready();
    let subscribed:boolean|null=null;
    try{subscribed=await member(auth.uid)}catch{ /* Store the entry, never convert a failed lookup to an unsubscribe. */ }
    const record=await rpc('visit',{...auth,subscribed});
    return reply({...record,bot:name,checked:subscribed!==null});
  }catch(err){
    const code=err instanceof Error&&['configuration','storage','telegram','admin'].includes(err.message)?err.message:'unavailable';
    return reply({error:code},503);
  }
});
