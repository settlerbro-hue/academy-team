\set VERBOSITY terse
begin;
set local statement_timeout='240s';
set local lock_timeout='8s';
select pg_advisory_xact_lock(hashtext('academy-bm-064'));
create temp table bm_file(raw text) on commit drop;
\copy bm_file from 'bm-release.txt'
create temp table bm_data on commit drop as select convert_from(decode(raw,'base64'),'UTF8')::jsonb body from bm_file;
-- Separate the reviewer designation from the normal bar manager job.
create table academy_private.bm_jury(
 venue text primary key check(venue in ('minsk','mytishchi','pushkino','khimki')),
 reviewer uuid references public.academy_profiles(id) on delete cascade
);
create table academy_private.bm_record(
 employee uuid references public.academy_profiles(id) on delete cascade,venue text,rev int not null default 0,
 body jsonb not null default '{}',primary key(employee,venue)
);
create table academy_private.bm_events(
 employee uuid references public.academy_profiles(id) on delete cascade,venue text,actor uuid,
 event text, created timestamptz not null default clock_timestamp(), info jsonb
);
create index bm_events_member on academy_private.bm_events(employee,venue,created);
alter table academy_private.bm_record enable row level security;
alter table academy_private.bm_events enable row level security;
alter table academy_private.bm_jury enable row level security;
revoke all on academy_private.bm_record,academy_private.bm_events,academy_private.bm_jury from public,anon,authenticated;
insert into academy_private.bm_record(employee,venue,body)
 select id,restaurant_id,'{"legacy":true}' from public.academy_profiles
 where position='Бар-менеджер' and department='Бар' and restaurant_id is not null and training_level='certified';
create or replace function academy_private.bm_guard() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if tg_op='UPDATE' and old.position='Бар-менеджер' and (old.position,old.restaurant_id,old.department) is distinct from (new.position,new.restaurant_id,new.department) then
  insert into academy_private.bm_events(employee,venue,actor,event,info) select employee,venue,auth.uid(),'transfer',body from academy_private.bm_record where employee=old.id;
  delete from academy_private.bm_record where employee=old.id;
 end if;
 if tg_op='UPDATE' and (old.position,old.role,old.status) is distinct from (new.position,new.role,new.status) then
  delete from academy_private.bm_jury where reviewer=old.id;
 end if;
 if new.position='Бар-менеджер' then
  new.training_level:=case when exists(select from academy_private.bm_record where employee=new.id and venue=new.restaurant_id and (body->>'legacy'='true' or body->>'admitted'='true')) then 'certified' else 'trainee' end;
 end if;
 return new;
end $$;
revoke all on function academy_private.bm_guard() from public,authenticated,anon;
create trigger zz_bm_guard before insert or update on public.academy_profiles for each row execute function academy_private.bm_guard();
create or replace function academy_private.bm_scope(a public.academy_profiles,v text) returns text language sql stable security definer set search_path='' as $$
 select case when a.status='active' then case
 when a.operations_director and a.role='manager' then 'ops'
 when academy_private.venue_scope(a,v) then 'director'
 when a.position='Бар-менеджер' and a.role in ('manager','admin') and exists(select from academy_private.bm_jury j where j.venue=v and j.reviewer=a.id) then 'brand'
 end end
$$;
revoke all on function academy_private.bm_scope(public.academy_profiles,text) from public,authenticated,anon;
create or replace function academy_private.bm_attempt() returns trigger language plpgsql security definer set search_path='' as $$
declare p public.academy_profiles;
begin
 if tg_op='INSERT' then
  select * into p from public.academy_profiles where id=new.user_id;
  if p.position='Бар-менеджер' and exists(select from public.academy_content t where t.id=new.test_id and t.course_id in
    ('welcome-90','guru-43403','adaptation','guru-25811','rvb--guru-25811','rvb-bar-assortment','guru-50011'))
  then new.snapshot:=jsonb_set(new.snapshot,'{passCount}',to_jsonb(ceil(jsonb_array_length(new.snapshot->'questions')*.85)::int));end if;
  if new.snapshot ? 'bmRevision' then new.snapshot:=new.snapshot||jsonb_build_object('bmVenue',p.restaurant_id);end if;
 elsif old.snapshot ? 'bmRevision' and old.snapshot#>>'{questions,0,type}'='text' then
  if old.submitted_at is null and new.submitted_at is not null then
   if nullif(btrim(new.answers->>(old.snapshot#>>'{questions,0,id}')),'') is null then raise exception 'Введите письменный ответ.';end if;
   if exists(select from public.academy_attempts where user_id=old.user_id and test_id=old.test_id and id<>old.id and needs_review and snapshot->>'bmVenue'=old.snapshot->>'bmVenue') then raise exception 'Ответ уже ожидает проверки.';end if;
  end if;
  if old.needs_review and not new.needs_review and not exists(select from academy_private.bm_events where employee=old.user_id and actor=auth.uid() and event='grade' and info->>'attempt'=old.id::text and info->>'result'=new.passed::text) then raise exception 'Проверяйте работу в кабинете бар-менеджера.';end if;
 end if;
 return new;
end $$;
revoke all on function academy_private.bm_attempt() from public,authenticated,anon;
create trigger bm_attempt before insert or update on public.academy_attempts for each row execute function academy_private.bm_attempt();
-- Public RPC returns only the selected employee's records to their authorised reviewers.
create or replace function public.academy_bm(p_action text,p_employee uuid default null,p_data jsonb default '{}')
returns jsonb language plpgsql security definer set search_path='' as $bm$
declare
 a public.academy_profiles; p public.academy_profiles; v text; scope text; rec academy_private.bm_record; b jsonb; x jsonb;
 note text:=nullif(btrim(p_data->>'note'),''); tag text; n int; state text; dt date; idx text; t public.academy_attempts;
 yes boolean; sign jsonb; elected uuid; g jsonb; answer jsonb; reason text; result text; final_date date;
begin
 select * into a from public.academy_profiles where id=auth.uid() and status='active';
 if a.id is null or p_action is null or p_data is null or jsonb_typeof(p_data)<>'object' or octet_length(p_data::text)>26000 or length(note)>3000 then raise exception 'Проверьте доступ и размер записи.';end if;
 if p_action='list' then
  return jsonb_build_object('members',coalesce((select jsonb_agg(jsonb_build_object('id',u.id,'name',u.full_name,'venue',u.restaurant_id,'scope',case when u.id=a.id then 'self' else academy_private.bm_scope(a,u.restaurant_id) end) order by u.full_name) from public.academy_profiles u where u.status='active' and u.position='Бар-менеджер' and u.department='Бар' and (u.id=a.id or academy_private.bm_scope(a,u.restaurant_id) is not null)),'[]'),
   'jury',case when a.role='admin' then coalesce((select jsonb_object_agg(venue,reviewer) from academy_private.bm_jury),'{}') end,
   'choices',case when a.role='admin' then coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',full_name,'venue',restaurant_id)) from public.academy_profiles where status='active' and department='Бар' and position='Бар-менеджер' and role in ('manager','admin') and not operations_director and not venue_director),'[]') end);
 end if;
 if p_action='assign' and a.role='admin' then
  v:=p_data->>'venue';elected:=nullif(p_data->>'reviewer','')::uuid;
  if elected is not null and not exists(select from public.academy_profiles where id=elected and status='active' and department='Бар' and position='Бар-менеджер' and role in ('manager','admin') and not operations_director and not venue_director) then raise exception 'Нужен действующий руководитель бара.';end if;
  insert into academy_private.bm_jury values(v,elected) on conflict(venue) do update set reviewer=excluded.reviewer;
  insert into academy_private.audit_log(actor_id,action,target,details) values(a.id,'bm_assign',v,jsonb_build_object('reviewer',elected));
  return '{}';
 end if;
 select * into p from public.academy_profiles where id=p_employee and position='Бар-менеджер' and department='Бар' and status='active' for update;
 v:=p.restaurant_id;scope:=case when a.id=p.id then 'self' else academy_private.bm_scope(a,v) end;
 if p.id is null or scope is null or v is null then raise exception 'Доступ к сотруднику закрыт.';end if;
 select * into rec from academy_private.bm_record where employee=p.id and venue=v for update;
 b:=coalesce(rec.body,'{}');
 if p_action='view' then
  return jsonb_build_object('rev',coalesce(rec.rev,0),'scope',scope,'venue',v,'name',p.full_name,'body',b,
  'now',current_date,'brand',(select u.full_name from academy_private.bm_jury j join public.academy_profiles u on u.id=j.reviewer where j.venue=v),
  'general',academy_private.general_training_status(p.id,v,p.department,p.position),
  'work',coalesce((select jsonb_agg(jsonb_build_object('id',id,'title',snapshot->>'title','question',snapshot#>>'{questions,0,text}','answer',answers->>(snapshot#>>'{questions,0,id}'),'date',submitted_at,'pending',needs_review,'feedback',feedback,'passed',passed,'score',score,'total',total) order by submitted_at desc)
    from public.academy_attempts where user_id=p.id and submitted_at is not null and snapshot->>'bmVenue'=v and (test_id like '%bm-case-%' or test_id like '%bm-exam-test')),'[]'),
  'history',coalesce((select jsonb_agg(jsonb_build_object('date',created,'kind',event,'details',info) order by created desc) from academy_private.bm_events where employee=p.id and venue=v and event in ('decision','efficiency','admission','appointment','retry')),'[]'));
 end if;
 if p_data->>'venue' is distinct from v or (p_data->>'rev')::int is distinct from coalesce(rec.rev,0) then raise exception 'Данные изменились. Обновите кабинет.';end if;
 sign:=jsonb_build_object('by',a.id,'name',a.full_name,'date',current_date,'note',note);
 if p_action='diary' and scope='self' then
  n:=(p_data->>'shift')::int;idx:='s'||n;dt:=(p_data->>'date')::date;
  if n is null or n not between 1 and 15 or dt is null or dt>current_date or note is null or b ? 'admission' or b->idx ? 'checked'
    or (n>1 and (not b ? ('s'||(n-1)) or dt<=(b->('s'||(n-1))->>'date')::date or not b ? 'brief'))
    or (n<15 and b ? ('s'||(n+1)) and dt>=(b->('s'||(n+1))->>'date')::date)
    or (n>1 and dt>(b#>>'{s1,date}')::date+20)
   then raise exception 'Проверьте порядок смен, даты в пределах 21 дня, зачёт и содержание записи.';end if;
  b:=b||jsonb_build_object(idx,jsonb_build_object('date',dt,'note',note));
 elsif p_action='observe' and scope='director' then
  n:=(p_data->>'shift')::int;idx:='s'||n;state:=p_data->>'result';
  if n is null or not b ? idx or b ? 'admission' or b->idx ? 'checked' or state is null or state not in ('ok','error','critical','return') or (state<>'ok' and note is null) then raise exception 'Проверьте смену и комментарий.';end if;
  x:=b->idx;
  if state='return' then x:=x||jsonb_build_object('redo',note);
  else x:=(x-'redo')||jsonb_build_object('checked',sign,'result',state,'errors',case when state='error' then greatest(1,(p_data->>'errors')::int) else 0 end);end if;
  b:=b||jsonb_build_object(idx,x);
 elsif p_action='brief' and scope='director' and b#>>'{s1,result}'='ok' and not b ? 'brief' then b:=b||jsonb_build_object('brief',sign);
 elsif p_action='stock' and scope='director' and b ? 'brief' and note is not null and not b ? 'admission' then b:=b||jsonb_build_object('stock',sign);
 elsif p_action='grade' and scope in ('director','brand') then
  select * into t from public.academy_attempts where user_id=p.id and id=(p_data->>'attempt')::uuid and test_id like '%bm-case-%' and snapshot->>'bmVenue'=v and needs_review for update;
  if t.id is null or p_data->>'result' is null or p_data->>'result' not in ('ok','return') then raise exception 'Нет работы для проверки.';end if;
  idx:='paper-'||t.id;
  if (scope='director' and b ? idx) or (scope='brand' and (not b ? idx or b->idx->>'by'=a.id::text)) then raise exception 'Сначала нужна проверка управляющего, затем отдельное подтверждение бренд-бар-менеджера.';end if;
  yes:=p_data->>'result'='ok';
  if not yes and note is null then raise exception 'Укажите, что доработать.';end if;
  if yes and scope='director' then b:=b||jsonb_build_object(idx,sign);
  else
   insert into academy_private.bm_events values(p.id,v,a.id,'grade',clock_timestamp(),sign||jsonb_build_object('attempt',t.id,'result',yes,'first',b->idx));
   update public.academy_attempts set score=yes::int,passed=yes,needs_review=false,reviewed_by=a.id,reviewed_at=now(),
    feedback=concat_ws(E'\n',b->idx->>'note',coalesce(note,'Зачтено')) where id=t.id;
   b:=b-idx;
  end if;

 elsif p_action='reset' and scope='director' and note is not null and b ? 's1' and not b ? 'admitted' then
  insert into academy_private.bm_events values(p.id,v,a.id,'retry',clock_timestamp(),sign||jsonb_build_object('prior',b));
  select coalesce(jsonb_object_agg(key,value),'{}') into b from jsonb_each(b) where key like 'paper-%' or key in ('legacy','assessment','efficiency');
 elsif p_action='adapt' and scope in ('director','brand') then
  if not (b ? 'stock' and b ? 'brief') or b ? 'admission'
    or exists(select from generate_series(1,15) i where b->('s'||i)->>'result' is null or b->('s'||i)->>'result'='critical' or (i>11 and b->('s'||i)->>'result'<>'ok'))
    or (select count(*) from generate_series(2,11) i where b->('s'||i)->>'result'='ok')<8
    or (select sum((b->('s'||i)->>'errors')::int) from generate_series(2,11) i)>3
    then raise exception 'Нужны зачёт, чистая инвентаризация, 15 оценённых смен, 8 успешных из 10, не более 3 ошибок, финальные смены без замечаний и отсутствие критических нарушений.';end if;
  if scope='director' and not b ? 'director' then b:=b||jsonb_build_object('director',sign);
  elsif scope='brand' and b ? 'director' and b#>>'{director,by}'<>a.id::text then
   b:=b||jsonb_build_object('admission',sign);
   insert into academy_private.bm_events values(p.id,v,a.id,'admission',clock_timestamp(),sign||jsonb_build_object('director',b->'director'));
  else raise exception 'Проверьте очередь подписей.';end if;
 elsif p_action in ('appointment','plan','efficiency') and scope='director' then
  tag:='open-'||p_action;dt:=(p_data->>'date')::date;
  if b ? tag or note is null or dt is null or dt>current_date or p_action='appointment' and not b ? 's1' then raise exception 'Нужны дата, обоснование и открытый период.';end if;
  if p_action='appointment' and (dt<(b#>>'{s1,date}')::date or (select count(*) from generate_series(1,15) i where (b->('s'||i)->>'date')::date<=dt)>14) then raise exception 'Проверка при назначении проводится в первые 14 рабочих дней.';end if;
  if p_action='plan' then
   g:=academy_private.general_training_status(p.id,v,p.department,p.position);
   select * into t from public.academy_attempts where user_id=p.id and submitted_at is not null and test_id like '%bm-exam-test' and snapshot->>'bmVenue'=v and submitted_at>coalesce((b#>>'{decision,closed}')::timestamptz,'-infinity') order by submitted_at desc,score desc,id desc limit 1;
   if t.id is null or t.total<>50 or exists(select from jsonb_array_elements(g->'courses') c where c->>'id' not like '%bm-exam' and c->>'complete' is distinct from 'true')
    or exists(select from public.academy_attempts where user_id=p.id and test_id like '%bm-case-%' and snapshot->>'bmVenue'=v and needs_review)
    or (select count(distinct test_id) from public.academy_attempts where user_id=p.id and test_id like '%bm-case-%' and snapshot->>'bmVenue'=v and passed and not needs_review)<10
    then raise exception 'Завершите курсы, 10 работ своего заведения и новую попытку теории.';end if;
   sign:=sign||jsonb_build_object('score',t.score,'theory',t.passed,'attempt',t.id);
  end if;
  n:=case p_action when 'appointment' then 6 when 'plan' then 10 else 12 end;
  if jsonb_array_length(p_data->'marks') is distinct from n or exists(select from jsonb_array_elements_text(p_data->'marks') y where y is null or y not in ('yes','no','critical')) then raise exception 'Заполните лист целиком.';end if;
  b:=b||jsonb_build_object(tag,jsonb_build_object('director',sign,'day',dt,'marks',p_data->'marks'));
 elsif p_action='sign' and scope in ('brand','ops') then
  state:=p_data->>'form';tag:='open-'||state;x:=b->tag;result:=p_data->>'result';
  if x is null or state not in ('plan','appointment','efficiency') or note is null or result is null or x#>>'{director,by}'=a.id::text
    or (scope='brand' and x ? 'brand') or (scope='ops' and (not x ? 'brand' or x#>>'{brand,by}'=a.id::text or state='appointment'))
   then raise exception 'Проверьте полномочия, очерёдность и комментарий.';end if;
  if result='revise' then
   b:=b-tag;
   insert into academy_private.bm_events values(p.id,v,a.id,'retry',clock_timestamp(),sign||jsonb_build_object('form',state,'prior',x));
  elsif scope='brand' and state<>'appointment' and result='sign' then b:=b||jsonb_build_object(tag,x||jsonb_build_object('brand',sign));
  else
   if state='plan' then
    if result not in ('excellent','passed','conditional','failed') or
     (result in ('excellent','passed') and (x#>>'{director,theory}' is distinct from 'true' or x->'marks' ?| array['critical','no'])) or
     (result<>'failed' and ((x#>>'{director,score}')::int<35 or x->'marks' ? 'critical' or exists(select from jsonb_array_elements_text(x->'marks') with ordinality r(y,i) where i<=6 and y='no')))
    then raise exception 'Решение не соответствует теории, практике или критическим замечаниям.';end if;
    tag:='decision';
   elsif state='appointment' then
    if result not in ('passed','failed') or result='passed' and x->'marks' ?| array['critical','no'] then raise exception 'Проверьте шесть результатов.';end if;
    tag:='appointment';
   else
    if result not in ('effective','ineffective') or result='effective' and x->'marks' ? 'critical' then raise exception 'Проверьте критические замечания.';end if;
    tag:='efficiency';
   end if;
   final_date:=case when result in ('conditional','ineffective','failed') then (current_date+interval '1 month')::date when state='plan' then (current_date+interval '6 months')::date when state='efficiency' then (current_date+case when current_date<coalesce((b#>>'{s1,date}')::date,p.created_at::date)+365 then interval '3 months' else interval '6 months' end)::date end;
   answer:=x||jsonb_build_object(scope,sign,'result',result,'closed',clock_timestamp(),'next',final_date);
   b:=(b-('open-'||state))||jsonb_build_object(tag,answer);
   insert into academy_private.bm_events values(p.id,v,a.id,tag,clock_timestamp(),answer);
  end if;
 else raise exception 'Действие недоступно.';end if;
 if b ? 'admission' and b#>>'{appointment,result}'='passed' and not b ? 'admitted' then
  b:=b||jsonb_build_object('admitted',true,'firstReview',(current_date+interval '1 month')::date);
 end if;
 insert into academy_private.bm_record(employee,venue,body,rev) values(p.id,v,b,coalesce(rec.rev,0)+1)
 on conflict(employee,venue) do update set rev=excluded.rev,body=excluded.body;
 if b ? 'admitted' and p.training_level is distinct from 'certified' then update public.academy_profiles set training_level='certified' where id=p.id;end if;
 insert into academy_private.audit_log(actor_id,action,target,details) values(a.id,'bm_'||p_action,p.id::text,jsonb_build_object('venue',v,'revision',coalesce(rec.rev,0)+1));
 return jsonb_build_object('rev',coalesce(rec.rev,0)+1);
end $bm$;
revoke all on function public.academy_bm(text,uuid,jsonb) from public,anon;
grant execute on function public.academy_bm(text,uuid,jsonb) to authenticated;

-- BM curriculum
create or replace function academy_private.foundation_audience_for(p public.academy_profiles,c public.academy_content)
returns boolean language sql stable set search_path='' as $audience$
 select case when c.payload->>'bmRevision'='1' then
 p.role='admin' or p.operations_director or p.venue_director or (p.department='Бар' and p.position='Бар-менеджер')
 when c.payload->>'floorRevision'='1' then
 p.role='admin' or p.operations_director or p.venue_director or (p.department='Зал' and p.position='Администратор зала')
 when c.payload->>'hostessRevision'='1' then
 p.role='admin' or p.operations_director or p.venue_director or (p.role='manager' and p.department='Зал')
 or (p.department='Зал' and c.payload->'audiencePositions' ? p.position)
 when c.id in ('senior-waiter','senior-waiter-final') then
 p.role='admin' or p.operations_director or p.venue_director or (p.department='Зал' and p.position='Старший официант')
 when c.id in ('waiter-duties','waiter-duties-final','waiter-situations-final','rvb--waiter-situations-final') then
 p.role='admin' or p.operations_director or p.venue_director or (p.department='Зал' and p.position in ('Официант','Старший официант'))
 else c.payload->>'foundationCourse' is distinct from 'true'
 or p.role='admin' or p.operations_director or p.venue_director
 or (p.role='manager' and p.department in ('Бар','Зал'))
 or (p.department='Бар' and p.position in ('Бармен','Бар-менеджер'))
 or (p.department='Зал' and p.position in ('Официант','Старший официант'))
 end
$audience$;
create or replace function academy_private.course_assignment_payload(p jsonb,p_position text,p_level text)
returns jsonb language sql immutable set search_path='' as $assignment$
 select case when p_position='Бар-менеджер' and p->>'id'='guru-50011' then p-array['completionLessonIds','completionTestIds'] when p ? 'referenceCompletion' and (p_position not in ('Официант','Старший официант') or (p_level='certified' and not p ? 'waiterRevision')) then
 p||jsonb_build_object('completionLessonIds',p->'referenceCompletion'->'lessonIds','completionTestIds',p->'referenceCompletion'->'testIds','_referenceTrack',true)
 else p end
$assignment$;
do $publish$
declare data jsonb:=(select body from bm_data); item jsonb; p jsonb; ident text; k text; v text; prev public.academy_content; pos text:='Бар-менеджер';
begin
 if jsonb_array_length(data->'courses')<>26 or jsonb_array_length(data->'tests')<>44 then raise exception 'Incorrect release';end if;
 for prev in select * from public.academy_content where published and kind in ('course','test') and
  (payload->'audiencePositions' ? pos or id like '%bar-%-foundations' or course_id like '%bar-%-foundations' or payload ? 'foundationCourse') loop
  p:=prev.payload;
  if prev.id like '%bar-%-foundations' or prev.course_id like '%bar-%-foundations' or p->>'foundationCourse'='true' then
   if p ? 'audiencePositions' and not p->'audiencePositions' ? pos then p:=jsonb_set(p,'{audiencePositions}',(p->'audiencePositions')||jsonb_build_array(pos));end if;
  end if;
  if prev.kind='course' and p->'audiencePositions' ? pos then
   k:=case when prev.id in ('welcome-90','guru-43403','adaptation','rvb--guru-25811','guru-25811','guru-50011','rvb-bar-assortment') then 'start' else 'additional' end;
   p:=jsonb_set(p,'{audiencePriorities}',coalesce(p->'audiencePriorities','{}')||jsonb_build_object(pos,k));
   for v in select jsonb_object_keys(p->'venueAudiencePriorities') loop p:=jsonb_set(p,array['venueAudiencePriorities',v,pos],to_jsonb(k));end loop;
  end if;
  if p is distinct from prev.payload then
   insert into academy_private.audit_log(action,target,details) values('bm_064_before',prev.id,jsonb_build_object('prior',prev.payload));
   update public.academy_content set payload=p,updated_at=now() where id=prev.id;
  end if;
 end loop;
 for item in select value from jsonb_array_elements((data->'courses')||(data->'tests')) loop
  p:=item->'payload';ident:=p->>'id'; k:=case when item ? 'course' then 'test' else 'course' end;
  select * into prev from public.academy_content where id=ident;
  if (prev.id is not null)<>(coalesce(item->'before','null')<>'null') or prev.id is not null and
   (prev.kind<>k or not prev.published or prev.payload->(case when k='course' then 'lessons' else 'questions' end) is distinct from item->'before')
   then raise exception 'Stale content %',ident;end if;
  if p->>'bmRevision' is distinct from '1' or p->'requiredRestaurantIds' is distinct from
   (case when ident like 'rvb-%' then '["minsk"]'::jsonb else '["pushkino","khimki","mytishchi"]'::jsonb end)
   or (p->>'trainingBrand'='rvb')<>(ident like 'rvb-%') then raise exception 'Venue mismatch %',ident;end if;
  if k='test' and not exists(select from public.academy_content where id=item->>'course' and payload->'testIds' ? ident and payload->'requiredRestaurantIds'=p->'requiredRestaurantIds') then raise exception 'Link %',ident;end if;
  insert into public.academy_content(id,kind,title,department,restaurant_id,course_id,payload,published,updated_at)
  values(ident,k,p->>'title','Бар',case when ident like 'rvb-%' then 'minsk' end,item->>'course',p,true,now())
  on conflict(id) do update set title=excluded.title,department=excluded.department,restaurant_id=excluded.restaurant_id,course_id=excluded.course_id,payload=excluded.payload,updated_at=now();
  if k='test' then
   insert into academy_private.test_keys(test_id,keys) values(ident,item->'keys') on conflict(test_id) do update set keys=excluded.keys;
   insert into academy_private.test_review_notes(test_id,question_id,question_text_hash,explanation,lesson_id)
    select ident,x->>'id',md5(x->>'text'),item->'notes'->(x->>'id')->>'explanation',item->'notes'->(x->>'id')->>'lesson'
    from jsonb_array_elements(p->'questions') x where x->>'type'<>'text'
    on conflict(test_id,question_id,question_text_hash) do update set explanation=excluded.explanation,lesson_id=excluded.lesson_id;
  end if;
 end loop;
 insert into academy_private.audit_log(action,target,details) values('bm_064','all','{"courses":26,"tests":44}');
end $publish$;
do $ref$
begin
 perform set_config('qa.keys',(select jsonb_object_agg(c.id,k.keys) from public.academy_content c join academy_private.test_keys k on k.test_id=c.id where c.published and c.kind='test' and (c.course_id like '%bm-%' or c.course_id like '%guru-25811' or c.course_id in ('guru-50011','rvb-bar-assortment') or c.course_id in ('guru-43403','welcome-90','adaptation')))::text,true);
end $ref$;
-- Transient users, submissions, reviews and admission decisions never persist.
savepoint bm_check;
do $setup$
declare v text; i int; emp uuid;
begin
 foreach v in array array['minsk','mytishchi','khimki','pushkino'] loop
  for i in 1..4 loop
   emp:=gen_random_uuid();
   insert into auth.users(id,email) values(emp,emp::text||'@example.invalid');
   insert into public.academy_profiles(id,full_name,restaurant_id,department,position,training_level,role,status,venue_director)
   values(emp,'Course check',v,case when i=4 then 'Руководитель' else 'Бар' end,
    (array['Бар-менеджер','Бар-менеджер','Бар-менеджер','Управляющий'])[i],'trainee',case when i=1 then 'employee' else 'manager' end,'active',i=4);
   perform set_config('academy.host_'||v||i,emp::text,true); if i=3 then insert into academy_private.bm_jury values(v,emp);end if;
  end loop;
 end loop;
end $setup$;
set local role authenticated;

do $qa$
declare
 decision uuid; form jsonb; blocked boolean; v text; i int; emp uuid; job text; prefix text; cs text[]; cid text; lid text; lesson jsonb; tid text; cat jsonb; att jsonb; a uuid; answers jsonb; keys jsonb; pass int; n int; target int; result jsonb; wrong jsonb; g jsonb; num int; qcount int; manual int; grade int; snap jsonb; report jsonb:='[]'; courses jsonb; progress jsonb; history jsonb;
begin
 foreach v in array array['minsk','mytishchi','khimki','pushkino'] loop
  prefix:=case when v='minsk' then 'rvb--' else '' end;
  for i in 1..2 loop
   job:='Бар-менеджер';
   emp:=current_setting('academy.host_'||v||i)::uuid;
   perform set_config('request.jwt.claim.sub',emp::text,true);
   cs:=array['welcome-90','guru-43403','adaptation',prefix||'bm-duties',prefix||'bm-adapt',prefix||'bm-shift',prefix||'guru-25811',case when v='minsk' then 'rvb-bar-assortment' else 'guru-50011' end,prefix||'bm-tech',prefix||'bm-buy',prefix||'bm-stock',prefix||'bm-economy',prefix||'bm-analytics',prefix||'bm-menu',prefix||'bm-equipment',prefix||'bm-kpi',prefix||'bm-practice',prefix||'bm-exam'];
   select jsonb_agg(to_jsonb(d)) into cat from public.academy_content_catalog(null,null) d where published and kind in ('course','test');
   if exists(select from jsonb_array_elements(cat) d where (d->>'kind'='course' and d->>'id' like '%bm-%' and not d->>'id'=any(cs)) or (d->>'kind'='test' and d->>'course_id' like '%bm-%' and not d->>'course_id'=any(cs))) then raise exception 'Unexpected role or venue % %',v,i;end if;
   if (select count(*) from jsonb_array_elements(cat) c where c->>'kind'='course' and c#>>'{payload,foundationCourse}'='true' and c#>'{payload,audiencePositions}' ? job and c#>'{payload,requiredRestaurantIds}' ? v)<3 then raise exception 'Foundations %',v;end if;
   num:=0;qcount:=0;manual:=0;
   foreach cid in array cs loop
    select d->'payload' into strict courses from jsonb_array_elements(cat) d where d->>'id'=cid;
    if cid='guru-50011' then courses:=courses-array['completionTestIds','completionLessonIds'];end if; for lid in select l->>'id' from jsonb_array_elements(courses->'lessons') l loop
     lesson:=public.academy_lesson_content(cid,lid);
     if coalesce(jsonb_array_length(lesson->'blocks'),0)=0 then raise exception 'Empty lesson % % % %',v,i,cid,lid;end if;
     perform public.academy_complete_lesson(cid,lid);
     num:=num+1;
    end loop;
    for tid,pass in select d->>'id',(d#>>'{payload,passCount}')::int from jsonb_array_elements(cat) d where d->>'course_id'=cid and d->>'kind'='test' and (not courses ? 'completionTestIds' or courses->'completionTestIds' ? (d->>'id')) loop
     if cid in ('guru-50011','rvb-bar-assortment','welcome-90','guru-43403','adaptation','guru-25811','rvb--guru-25811') then
      select ceil((d#>>'{payload,questionCount}')::int*0.85)::int into pass from jsonb_array_elements(cat) d where d->>'id'=tid;
     end if;
     keys:=current_setting('qa.keys')::jsonb->tid;
     if cid like '%bm-practice' then
      manual:=manual+1;
      for grade in 0..1 loop
       att:=public.academy_start_test(tid);a:=(att->>'attempt_id')::uuid;
       if att#>>'{questions,0,type}' is distinct from 'text' then raise exception 'Not text %',tid;end if;
       result:=public.academy_submit_test(a,jsonb_build_object(att#>>'{questions,0,id}','Учебная проверка'));
       if manual=10 and grade=1 and (public.academy_oral_data(false)#>>'{members,0,general,passed}') is distinct from 'false' then raise exception 'Pending assignment counted %',tid;end if;
       if result->>'needs_review' is distinct from 'true' or result->>'passed' is distinct from 'false' then raise exception 'Manual status %',tid;end if;
       perform set_config('request.jwt.claim.sub',current_setting('academy.host_'||v||4),true);
       snap:=public.academy_bm('view',emp);
       perform public.academy_bm('grade',emp,jsonb_build_object('venue',v,'rev',snap->'rev','attempt',a,'result',case when grade=0 then 'return' else 'ok' end,'note','QA'));
       if grade=1 then
        if not exists(select from public.academy_attempts where id=a and needs_review and not passed) then raise exception 'Single signoff';end if;
        perform set_config('request.jwt.claim.sub',current_setting('academy.host_'||v||3),true);
        snap:=public.academy_bm('view',emp);
        perform public.academy_bm('grade',emp,jsonb_build_object('venue',v,'rev',snap->'rev','attempt',a,'result','ok','note','QA'));
       end if;
       perform set_config('request.jwt.claim.sub',emp::text,true);
       if not exists(select from public.academy_attempts where id=a and user_id=emp and not needs_review and passed=(grade=1) and score=grade) then raise exception 'Review not counted %',tid;end if;
      end loop;
     else
      qcount:=qcount+1;
      if pass is null or pass<1 or keys is null then raise exception 'Threshold or key %',tid;end if;
      if cid like '%bm-exam' and pass<>45 then raise exception 'Unexpected threshold %',tid;end if;
      foreach target in array array[pass-1,pass] loop
       att:=public.academy_start_test(tid);a:=(att->>'attempt_id')::uuid;n:=jsonb_array_length(att->'questions');
       if n is null or n<pass or exists(select from jsonb_array_elements(att->'questions') x where nullif(btrim(x->>'text'),'') is null or coalesce(jsonb_array_length(x->'options'),0)<2 or keys->(x->>'id') is null) then raise exception 'Empty quiz or option %',tid;end if;
       select jsonb_object_agg(x->>'id',case when j<=target then keys->(x->>'id') else '[]'::jsonb end) into answers from jsonb_array_elements(att->'questions') with ordinality as z(x,j);
       result:=public.academy_submit_test(a,answers);
       wrong:=public.academy_test_mistakes(a);
       if (result->>'score')::int is distinct from target or (result->>'passed')::boolean is distinct from (target>=pass) or (result->>'needs_review')::boolean is distinct from false
        or jsonb_array_length(wrong) is distinct from n-target or not exists(select from public.academy_attempts where id=a and user_id=emp and score=target and passed=(target>=pass) and submitted_at is not null)
        then raise exception 'Wrong result % role % for % target % of %',v,i,tid,target,n;end if;
       if cid like '%bm-%' and exists(select from jsonb_array_elements(wrong) m where m->>'explanation' is null or m->>'lesson_id' is null or m->'correct' is distinct from keys->(att->'questions'->((m->>'index')::int)->>'id')) then raise exception 'Review %',tid;end if;
      end loop;
     end if;
    end loop;
   end loop;
   select jsonb_agg(jsonb_build_object('course_id',course_id,'lesson_id',lesson_id)) into progress from public.academy_progress where user_id=emp;
   select jsonb_agg(jsonb_build_object('test_id',test_id,'passed',passed,'needs_review',needs_review)) into history from public.academy_attempts where user_id=emp;
   g:=public.academy_oral_data(false)#>'{members,0,general}';
   if jsonb_array_length(progress)<>num or num<120 or manual<>10 or qcount<29 then raise exception 'Totals % % lessons % checks % tasks %',v,i,num,qcount,manual;end if;
   raise notice 'QA % role % lessons % auto % manual % general %',v,i,num,qcount,manual,g->>'passed';
   if g->>'passed' is distinct from 'true' then raise notice 'QA pending % %', (select string_agg(x->>'id',',') from jsonb_array_elements(g->'courses') x where x->>'complete'='false'),(select string_agg(x->>'id',',') from jsonb_array_elements(g->'tests') x where x->>'passed'='false');end if;

   if g->>'passed' is distinct from 'true' or jsonb_array_length(g->'courses')<>18 then raise exception 'Required courses mismatch %: %',v,(select string_agg(x->>'id',',') from jsonb_array_elements(g->'courses') x);end if;
   snap:=public.academy_bm('view',emp);
   for n in 1..15 loop
    perform set_config('request.jwt.claim.sub',emp::text,true);
    snap:=public.academy_bm('diary',emp,jsonb_build_object('venue',v,'rev',snap->'rev','shift',n,'date',current_date-15+n,'note','QA'));
    perform set_config('request.jwt.claim.sub',current_setting('academy.host_'||v||4),true);
    snap:=public.academy_bm('observe',emp,jsonb_build_object('venue',v,'rev',snap->'rev','shift',n,'result','ok'));
    if n=1 then
     snap:=public.academy_bm('brief',emp,jsonb_build_object('venue',v,'rev',snap->'rev'));
    end if;
   end loop;
   foreach job in array array['stock','adapt','appointment','plan','efficiency'] loop
    snap:=public.academy_bm('view',emp);
    perform public.academy_bm(job,emp,jsonb_build_object('venue',v,'rev',snap->'rev','date',current_date-2,'note','QA','marks',array_fill('yes'::text,array[case job when 'appointment' then 6 when 'plan' then 10 else 12 end])));
   end loop;
   perform set_config('request.jwt.claim.sub',current_setting('academy.host_'||v||3),true);
   foreach job in array array['adapt','appointment','plan','efficiency'] loop
    snap:=public.academy_bm('view',emp);
    perform public.academy_bm(case when job='adapt' then 'adapt' else 'sign' end,emp,jsonb_build_object('venue',v,'rev',snap->'rev','note','QA','form',job,'result',case when job='appointment' then 'passed' else 'sign' end));
   end loop;
   perform set_config('request.jwt.claim.sub',emp::text,true);
   snap:=public.academy_bm('view',emp);
   if snap#>>'{body,admitted}' is distinct from 'true' or snap#>>'{body,open-plan,director,score}' is distinct from '45' or not exists(select from public.academy_profiles where id=emp and training_level='certified') then raise exception 'Signoffs % admission % score % certified %',v,snap#>>'{body,admitted}',snap#>>'{body,open-plan,director,score}',(select training_level from public.academy_profiles where id=emp);end if;
   blocked:=false;
   begin perform public.academy_bm('sign',emp,jsonb_build_object('venue',v,'rev',snap->'rev','form','plan','result','passed','note','QA'));exception when raise_exception then blocked:=true;end;
   if not blocked then raise exception 'Self-grading';end if;
   perform set_config('request.jwt.claim.sub',current_setting('academy.host_'||case when v='minsk' then 'pushkino' else 'minsk' end||4),true);
   blocked:=false;
   begin perform public.academy_bm('view',emp);exception when raise_exception then blocked:=true;end;
   if not blocked then raise exception 'Other brand';end if;
   raise notice 'QA % % diary, approval, role checks OK',v,i;
  end loop;
 end loop;
end $qa$;
rollback to savepoint bm_check;
notify pgrst,'reload schema';
commit;
