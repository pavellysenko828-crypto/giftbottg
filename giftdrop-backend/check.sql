-- Optional smoke test after install, BEFORE start.sql, in one SQL Editor run.
-- No Telegram calls or cron jobs. All test rows roll back; sequence gaps are normal.
begin;
do $$
declare a jsonb; b jsonb; d jsonb; k uuid;
begin
  update giftdrop.event set starts=now()-interval '1 minute',ends=now()-interval '1 minute'+interval '1080 hours' where id and starts is null;
  if not found then raise exception 'test only before launch'; end if;
  a:=public.giftdrop_visit_v1(101,null,false);
  if (a->>'tickets')::int<>1 then raise exception 'entry'; end if;
  k:=(a->>'code')::uuid;
  perform public.giftdrop_visit_v1(101,k,true);
  perform public.giftdrop_visit_v1(101,null,false);
  perform public.giftdrop_visit_v1(102,k,false);
  perform public.giftdrop_visit_v1(102,k,false);
  a:=public.giftdrop_visit_v1(101,null,true);
  if (a->>'tickets')::int<>3 or (a->>'friends')::int<>1 then raise exception 'duplicate'; end if;
  k:=gen_random_uuid();
  update giftdrop.event set starts=now()-interval '1081 hours',ends=now()-interval '1 hour',challenge=k,issued=clock_timestamp();
  b:=public.giftdrop_visit_v1(103,k,true);
  if (b->>'tickets')::int<>0 then raise exception 'late entry'; end if;
  d:=public.giftdrop_draw_v1(k,null,null);
  if (d->>'candidate')::bigint is distinct from 101::bigint then raise exception 'selection'; end if;
  perform public.giftdrop_draw_v1((d->>'nonce')::uuid,101,true);
  if not exists(select 1 from giftdrop.event where winner=101 and finished is not null) then raise exception 'final'; end if;
end $$;
rollback;
