-- Run ONLY once the new Mini App is ready. This is the live start switch.
begin;
do $$
declare t timestamptz:=clock_timestamp();
begin
  update giftdrop.event set starts=t,ends=t+interval '1080 hours' where id and starts is null;
  if not found then raise exception 'GiftDrop already started'; end if;
  perform cron.schedule('giftdrop-v1-final','* * * * *','select giftdrop.tick()');
end $$;
commit;
select starts,ends from giftdrop.event;
