import React, { useCallback, useEffect, useRef, useState } from 'react';
import { getSupabaseClient } from '../../lib/supabase';

type Draft = { id:string; rpcName:string; rpcArgs:Record<string,any>; createdAt:string; status?:string };
const storageKey = (businessId:string) => 'business-doctor-pos-offline-v1:'+businessId;

export const OfflinePosQueue: React.FC<{businessId:string}> = ({businessId}) => {
  const client=getSupabaseClient();
  const [drafts,setDrafts]=useState<Draft[]>([]);
  const [syncing,setSyncing]=useState(false);
  const [message,setMessage]=useState('');
  const busy=useRef(false);
  const read=useCallback(():Draft[]=>{
    try { const value=JSON.parse(localStorage.getItem(storageKey(businessId))||'[]'); return Array.isArray(value)?value:[]; }
    catch { return []; }
  },[businessId]);
  const refresh=useCallback(()=>setDrafts(read()),[read]);
  useEffect(()=>{refresh();window.addEventListener('online',refresh);window.addEventListener('storage',refresh);return()=>{window.removeEventListener('online',refresh);window.removeEventListener('storage',refresh);};},[refresh]);

  const sync=useCallback(async()=>{
    if(!client || !navigator.onLine || busy.current) return;
    const queue=read();
    if(!queue.length) return;
    busy.current=true;setSyncing(true);setMessage('');
    const remaining:Draft[]=[];
    let completed=0;
    for(const draft of queue){
      try {
        const {data,error}=await client.rpc(draft.rpcName,draft.rpcArgs);
        if(error) throw error;
        const result=Array.isArray(data)?data[0]:data;
        if(!result?.order_id) throw new Error('Server did not confirm the order.');
        completed++;
      } catch(e:any) {
        remaining.push({...draft,status:e?.message||'Sync failed'});
      }
    }
    try { localStorage.setItem(storageKey(businessId),JSON.stringify(remaining)); } catch {}
    setDrafts(remaining);
    setMessage(completed?completed+' offline draft(s) synced successfully. '+(remaining.length?'Some drafts need attention.':''):(remaining.length?'Drafts remain queued; check connection and try again.':''));
    busy.current=false;setSyncing(false);
  },[client,businessId,read]);

  useEffect(()=>{if(navigator.onLine)void sync();window.addEventListener('online',sync);return()=>window.removeEventListener('online',sync);},[sync]);
  if(!drafts.length && !message) return null;
  return <section className="rounded-xl border border-amber-500/20 bg-slate-900/70 p-3 space-y-2">
    <div className="flex items-center justify-between gap-2"><div><h3 className="text-sm font-semibold text-slate-100">Offline bill drafts</h3><p className="text-[10px] text-slate-500">Saved on this device only. These are not completed sales until the server confirms sync.</p></div><button type="button" onClick={()=>void sync()} disabled={syncing||!navigator.onLine||!drafts.length} className="rounded-lg border border-amber-500/30 px-3 py-2 text-xs text-amber-200 disabled:opacity-40">{syncing?'Syncing…':'Sync now'}</button></div>
    {message && <p role="status" className="text-xs text-emerald-300">{message}</p>}
    {drafts.map(draft=><div key={draft.id} className="flex flex-wrap justify-between gap-2 border-t border-slate-800 pt-2 text-xs"><span className="text-slate-300">Draft · {new Date(draft.createdAt).toLocaleString('en-IN')}</span><span className="text-amber-300">{draft.status||'Waiting for internet'}</span></div>)}
  </section>;
};
