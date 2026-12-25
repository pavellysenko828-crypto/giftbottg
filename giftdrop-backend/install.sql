-- Run once as postgres in the linked Supabase project. Does not start the draw.
begin;
create schema giftdrop;
revoke all on schema giftdrop from public, anon, authenticated;
create table giftdrop.players (
  tg bigint primary key check(tg>0), num bigint generated always as identity unique,
  code uuid not null unique default gen_random_uuid(),
  inviter bigint references giftdrop.players(tg) check(inviter<>tg),
  joined timestamptz not null default clock_timestamp(),
  bonus boolean not null default false, member boolean not null default false,
  excluded boolean not null default false,
  check(not member or bonus)
);
create index gd_ref on giftdrop.players(inviter);
create table giftdrop.event (
  id boolean primary key default true check(id), starts timestamptz, ends timestamptz,
  pending bigint references giftdrop.players(tg), winner bigint references giftdrop.players(tg),
  finished timestamptz, challenge uuid, issued timestamptz,
  check ((starts is null and ends is null) or (starts is not null and ends is not null and ends=starts+interval '1080 hours'))
);
insert into giftdrop.event(id) values(true);
alter table giftdrop.players enable row level security;
alter table giftdrop.event enable row level security;
revoke all on all tables in schema giftdrop from public,anon,authenticated;
revoke all on all sequences in schema giftdrop from public,anon,authenticated;

-- Only the Edge Function may supply an authenticated identity and membership.
create function public.giftdrop_visit_v1(uid bigint, referral uuid, subscribed boolean)
returns jsonb language plpgsql security definer set search_path='' as $$
declare e giftdrop.event%rowtype; p giftdrop.players%rowtype; t timestamptz; friends bigint; win_num bigint;
begin
  if uid is null or uid<=0 then raise exception 'missing identity'; end if;
  select * into strict e from giftdrop.event where id for update;
  t:=clock_timestamp();
  if e.starts is null or t<e.starts then return jsonb_build_object('phase','waiting','now',t,'start',e.starts); end if;
  if t<e.ends then
    insert into giftdrop.players(tg,inviter) values(uid,(select tg from giftdrop.players where code=referral and tg<>uid)) on conflict(tg) do nothing;
    if subscribed is not null then
      update giftdrop.players set member=subscribed,bonus=bonus or subscribed where tg=uid;
    end if;
  end if;
  select * into p from giftdrop.players where tg=uid;
  select count(*) into friends from giftdrop.players where inviter=uid;
  select num into win_num from giftdrop.players where tg=e.winner;
  return jsonb_build_object('phase',case when e.finished is not null then 'done' when t>=e.ends then 'checking' else 'open' end,
    'now',t,'end',e.ends,'number',p.num,'code',p.code,'member',p.member,'bonus',p.bonus,'friends',friends,
    'tickets',case when p.tg is null then 0 else 1+friends+p.bonus::int end,'winner',win_num,'won',coalesce(e.winner=uid,false));
end $$;
revoke all on function public.giftdrop_visit_v1(bigint,uuid,boolean) from public,anon,authenticated;
grant execute on function public.giftdrop_visit_v1(bigint,uuid,boolean) to service_role;

-- The deadline freezes the pool. Pick proportionally to tickets; verify the selected
-- account live. A negative check rejects the entire account. Network errors leave
-- the same pending candidate for retry. Only a one-time cron challenge can claim it.
create function public.giftdrop_draw_v1(nonce uuid, candidate bigint, verdict boolean)
returns jsonb language plpgsql security definer set search_path='' as $$
declare e giftdrop.event%rowtype; weight bigint; pos bigint; selected bigint; ceiling constant bigint:=72057594037927936;
begin
  select * into strict e from giftdrop.event where id for update;
  if nonce is null or e.challenge is distinct from nonce or e.ends is null or clock_timestamp()<e.ends or e.finished is not null or e.issued is null or clock_timestamp()>e.issued+interval '55 seconds' then return null; end if;
  if verdict is not null then
    if candidate is null or candidate is distinct from e.pending then return null; end if;
    update giftdrop.players set member=verdict,excluded=not verdict where tg=candidate;
    update giftdrop.event set challenge=null,pending=null,winner=case when verdict then candidate end,finished=case when verdict then clock_timestamp() end where id;
    return jsonb_build_object('accepted',true,'complete',verdict);
  end if;
  if candidate is not null then return null; end if;
  selected:=e.pending;
  if selected is null then
    select sum(2+(select count(*) from giftdrop.players r where r.inviter=p.tg)) into weight from giftdrop.players p where p.bonus and not p.excluded;
    if coalesce(weight,0)=0 then
      update giftdrop.event set finished=clock_timestamp(),challenge=null where id;
      return jsonb_build_object('complete',true);
    end if;
    if weight>ceiling then raise exception 'pool exceeds sampler capacity'; end if;
    loop
      pos:=('x'||encode(extensions.gen_random_bytes(7),'hex'))::bit(56)::bigint;
      exit when pos<ceiling-mod(ceiling,weight);
    end loop;
    pos:=mod(pos,weight);
    select s.tg into strict selected from (
      select p.tg, sum(2+(select count(*) from giftdrop.players r where r.inviter=p.tg)) over(order by p.num) as edge
      from giftdrop.players p where p.bonus and not p.excluded
    ) s where s.edge>pos order by s.edge limit 1;
  end if;
  update giftdrop.event set pending=selected, challenge=gen_random_uuid() where id returning challenge into nonce;
  return jsonb_build_object('candidate',selected::text,'nonce',nonce);
end $$;
revoke all on function public.giftdrop_draw_v1(uuid,bigint,boolean) from public,anon,authenticated;
grant execute on function public.giftdrop_draw_v1(uuid,bigint,boolean) to service_role;

create function giftdrop.tick() returns void language plpgsql security definer set search_path='' as $$
declare token uuid;
begin
  update giftdrop.event set challenge=gen_random_uuid(),issued=clock_timestamp()
    where id and ends<=clock_timestamp() and finished is null and (issued is null or issued<clock_timestamp()-interval '55 seconds') returning challenge into token;
  if token is not null then
    perform net.http_post(url:='https://frgilkcuwfbebncqsnvs.supabase.co/functions/v1/giftdrop-v1',
      headers:='{"Content-Type":"application/json"}'::jsonb,body:=jsonb_build_object('action','draw','nonce',token),timeout_milliseconds:=25000);
  end if;
end $$;
revoke all on function giftdrop.tick() from public,anon,authenticated;
commit;
