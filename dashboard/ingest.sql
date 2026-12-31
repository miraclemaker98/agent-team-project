begin;
create table ads.zhh_notices (
 notice_id text primary key check (notice_id ~ '^[a-f0-9]{20}$'),
 source_url text unique not null check (source_url ~ '^https?://'),
 payload jsonb not null,
 city_name text generated always as (payload->>'city') stored not null,
 title text generated always as (payload->>'title') stored not null,
 stage text generated always as (payload->>'type') stored not null check(stage in ('采购公告','招标公告','采购计划','资格预审公告')),
 is_intent boolean generated always as ((payload->>'intent')::boolean) stored,
 publish_date date not null,
 section_amount_yuan numeric generated always as ((payload->>'lot')::numeric) stored,
 project_total_yuan numeric generated always as ((payload->>'total')::numeric) stored,
 budget_yuan numeric generated always as ((payload->>'budget')::numeric) stored,
 updated_at timestamptz default now()
);
alter table ads.zhh_notices enable row level security;
revoke all on ads.zhh_notices from public,anon,authenticated;
create function ads.zhh_sync(batch jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare n int;
begin
 if encode(sha256(convert_to(coalesce(current_setting('request.headers',true)::jsonb->>'x-board-token',''),'UTF8')),'hex') is distinct from 'TOKEN_SHA256' then raise exception 'unauthorized' using errcode='42501'; end if;
 if jsonb_array_length(batch)>200 then raise exception 'batch too large'; end if;
 insert into ads.zhh_notices as t(notice_id,source_url,publish_date,payload)
 select x->>'id',x->>'url',(x->>'date')::date,x from jsonb_array_elements(batch) x
 on conflict(notice_id) do update set source_url=excluded.source_url,publish_date=excluded.publish_date,payload=excluded.payload,updated_at=now()
 where t.payload is distinct from excluded.payload;
 get diagnostics n=row_count;
 return jsonb_build_object('changed',n,'total',(select count(*) from ads.zhh_notices),'matched',(select count(*) from jsonb_array_elements(batch) x join ads.zhh_notices t on t.notice_id=x->>'id' and t.payload=x));
end $$;
revoke all on function ads.zhh_sync(jsonb) from public,authenticated;
grant execute on function ads.zhh_sync(jsonb) to anon;
notify pgrst,'reload schema';
commit;
select count(*) as history from ads.v_dashboard_notices;
