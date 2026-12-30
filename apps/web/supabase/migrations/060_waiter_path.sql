\set VERBOSITY terse
begin;
set local lock_timeout='10s';
set local statement_timeout='240s';
select pg_advisory_xact_lock(hashtext('waiter-release-060'));
create temp table waiter_file(raw text) on commit drop;
\copy waiter_file from 'waiter-release.txt'
create temp table waiter_data on commit drop as
 select convert_from(decode(raw,'base64'),'UTF8')::jsonb as body from waiter_file;
do $guard$
begin
 if (select count(*) from waiter_data where jsonb_array_length(body->'courses')=2
  and jsonb_array_length(body->'lessons')=34 and jsonb_array_length(body->'edits')=34
  and jsonb_array_length(body->'tests')=3 and jsonb_array_length(body->'rubric')=29
  and jsonb_array_length(body->'scenarios')=5)<>1 then raise exception 'Missing or invalid release';end if;
end $guard$;
CREATE OR REPLACE FUNCTION academy_private.valid_work(p_restaurant text, p_department text, p_position text)
 RETURNS boolean
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
 select coalesce((p_restaurant='network' and p_department='Руководитель' and p_position='Управляющая компания') or p_restaurant in ('minsk','pushkino','khimki','mytishchi') and (
 (p_department='Зал' and p_position in ('Официант','Старший официант','Администратор зала','Хостес')) or
 (p_department='Бар' and p_position in ('Старший бармен','Барбэк','Бармен','Бар-менеджер')) or
 (p_department='Кухня' and p_position in ('Повар','Шеф-повар')) or
 (p_department='Арт' and p_position='Сотрудник арт') or
 (p_department='Кальян' and p_position in ('Кальянный мастер','Старший кальянный мастер')) or
 (p_department='Руководитель' and p_position in ('Руководитель','Управляющий'))),false)
$function$;
create or replace function academy_private.foundation_audience_for(p public.academy_profiles,c public.academy_content)
returns boolean language sql stable set search_path='' as $audience$
 select case when c.id in ('senior-waiter','senior-waiter-final') then
 p.role='admin' or p.operations_director or p.venue_director or (p.department='Зал' and p.position='Старший официант')
 when c.id in ('waiter-duties','waiter-duties-final','waiter-situations-final','rvb--waiter-situations-final') then
 p.role='admin' or p.operations_director or p.venue_director or (p.department='Зал' and p.position in ('Официант','Старший официант'))
 else c.payload->>'foundationCourse' is distinct from 'true'
 or p.role='admin' or p.operations_director or p.venue_director
 or (p.role='manager' and p.department in ('Бар','Зал'))
 or (p.department='Бар' and p.position='Бармен')
 or (p.department='Зал' and p.position in ('Официант','Старший официант'))
 end
$audience$;
create or replace function academy_private.course_assignment_payload(p jsonb,p_position text,p_level text)
returns jsonb language sql immutable set search_path='' as $assignment$
 select case when p ? 'referenceCompletion' and (p_position not in ('Официант','Старший официант') or (p_level='certified' and not p ? 'waiterRevision')) then
 p||jsonb_build_object('completionLessonIds',p->'referenceCompletion'->'lessonIds','completionTestIds',p->'referenceCompletion'->'testIds','_referenceTrack',true)
 else p end
$assignment$;

create table if not exists academy_private.waiter_practice(
 id uuid primary key default gen_random_uuid(),employee uuid not null references public.academy_profiles(id) on delete cascade,
 venue text not null, job text not null, stage text not null check(stage in ('legacy','pending','retry','approved')),
 director uuid, director_name text, checked_at timestamptz not null default clock_timestamp(),
 operations uuid, operations_name text, reviewed_at timestamptz, report jsonb not null default '{}',
 feedback text, revisit date, current_record boolean not null default true,
 check(stage='legacy' or director is not null and director<>employee),
 check(stage<>'approved' or operations is not null and operations<>director and operations<>employee)
);
create unique index if not exists waiter_current on academy_private.waiter_practice(employee) where current_record;
alter table academy_private.waiter_practice enable row level security;
revoke all on academy_private.waiter_practice from public,anon,authenticated;
lock table public.academy_profiles in share row exclusive mode;
insert into academy_private.waiter_practice(employee,venue,job,stage)
 select id,restaurant_id,position,'legacy' from public.academy_profiles
 where position='Официант' and training_level='certified' and restaurant_id is not null
 and not exists(select from academy_private.audit_log where action='waiter_path_060')
 on conflict do nothing;
create or replace function academy_private.normalize_training_level() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if tg_op='UPDATE' and old.position in ('Официант','Старший официант')
   and (old.position,old.restaurant_id,old.department) is distinct from (new.position,new.restaurant_id,new.department) then
  update academy_private.waiter_practice set current_record=false where employee=old.id and current_record;
 end if;
 if new.department='Руководитель' or new.department is null then new.training_level:=null;
 elsif new.position in ('Официант','Старший официант') then
  new.training_level:=case when exists(select from academy_private.waiter_practice a
    where a.employee=new.id and a.venue=new.restaurant_id and a.job=new.position and a.current_record
    and (a.stage='legacy' or a.stage='approved' and academy_private.waiter_is_certified(new.id,new.restaurant_id,new.department,new.position)))
    then 'certified' else 'trainee' end;
 elsif new.training_level is null then new.training_level:='trainee';end if;
 return new;
end $$;
create or replace function academy_private.sync_learning_attestation() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if tg_op<>'INSERT' then update public.academy_profiles set training_level=training_level where id=old.user_id and position in ('Официант','Старший официант');end if;
 if tg_op<>'DELETE' then update public.academy_profiles set training_level=training_level where id=new.user_id and position in ('Официант','Старший официант');end if;
 return null;
end $$;
create or replace function academy_private.sync_curriculum_attestation() returns trigger language plpgsql security definer set search_path='' as $$
begin
 update public.academy_profiles set training_level=training_level where position in ('Официант','Старший официант');return null;
end $$;
create or replace function public.academy_set_training_level(p_user_id uuid,p_level text) returns void language plpgsql security definer set search_path='' as $$
declare member public.academy_profiles;
begin
 select * into member from public.academy_profiles where id=p_user_id for update;
 if member.id is null or not academy_private.can_manage(p_user_id) then raise exception 'Можно менять уровень только сотрудников своей команды.';end if;
 if member.position in ('Официант','Старший официант') then raise exception 'Уровень официанта определяется аттестациями и допуском руководителей.';end if;
 if member.department='Руководитель' or member.department is null or p_level is null or p_level not in ('trainee','certified') then raise exception 'Выберите стажёра или аттестованного сотрудника.';end if;
 update public.academy_profiles set training_level=p_level,updated_at=now() where id=p_user_id;
 insert into academy_private.audit_log(actor_id,action,target,details) values(auth.uid(),'training_level',p_user_id::text,jsonb_build_object('from',member.training_level,'to',p_level));
end $$;

create table if not exists academy_private.waiter_form(version integer primary key, criteria jsonb, scenarios jsonb);
revoke all on academy_private.waiter_form from public,anon,authenticated;
insert into academy_private.waiter_form select 1,body->'rubric',body->'scenarios' from waiter_data on conflict do nothing;
CREATE OR REPLACE FUNCTION public.academy_oral_data(p_all boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare actor public.academy_profiles; viewer boolean; result jsonb;
begin
 select * into actor from public.academy_profiles where id=auth.uid() and status='active';
 if actor.id is null then raise exception 'Доступ закрыт.';end if;
 viewer:=academy_private.can_view_oral();
 select jsonb_build_object(
 'viewer',viewer,'practiceForm',(select to_jsonb(w) from academy_private.waiter_form w where version=1),
 'members',coalesce((select jsonb_agg(jsonb_build_object('id',p.id,'full_name',p.full_name,'restaurant_id',p.restaurant_id,'department',p.department,'position',p.position,'training_level',p.training_level,'practice',case when p.position in ('Официант','Старший официант') then
 (select to_jsonb(w)-array['employee','director','operations'] from academy_private.waiter_practice w where w.employee=p.id and w.venue=p.restaurant_id and w.job=p.position and w.current_record) end,
 'can_check',p.id<>actor.id and academy_private.venue_scope(actor,p.restaurant_id),
 'can_confirm',p.id<>actor.id and actor.role='manager' and actor.operations_director,
 'general',academy_private.general_training_status(p.id,p.restaurant_id,p.department,p.position),'can_grade_kitchen',academy_private.can_grade_oral(p.restaurant_id,'kitchen') and p.id<>actor.id,'can_grade_bar',academy_private.can_grade_oral(p.restaurant_id,'bar') and p.id<>actor.id) order by p.full_name) from public.academy_profiles p where p.status='active' and (p.id=actor.id or viewer and p_all and (actor.role='admin' or actor.operations_director or academy_private.venue_scope(actor,p.restaurant_id) or p.restaurant_id=actor.restaurant_id))),'[]'::jsonb),
 'assessments',coalesce((select jsonb_agg(to_jsonb(a) order by a.created_at desc,a.id desc) from public.academy_oral_assessments a where a.employee_id=actor.id or viewer and p_all and (actor.role='admin' or actor.operations_director or (academy_private.venue_scope(actor,a.restaurant_id) and exists(select 1 from public.academy_profiles m where m.id=a.employee_id and academy_private.venue_scope(actor,m.restaurant_id))) or a.restaurant_id=actor.restaurant_id and exists(select 1 from public.academy_profiles p where p.id=a.employee_id and p.restaurant_id=actor.restaurant_id))),'[]'::jsonb)) into result;
 return result;
end $function$;
create or replace function public.academy_waiter_review(p_employee uuid,p_expected uuid,p_action text,p_data jsonb)
returns void language plpgsql security definer set search_path='' as $review$
declare
 actor public.academy_profiles; member public.academy_profiles; prev academy_private.waiter_practice;
 note text:=nullif(btrim(p_data->>'note'),''); repeat_on date:=nullif(p_data->>'date','')::date;
 passed boolean; observed integer; succeeded integer; cases integer; decision text;
begin
 select * into actor from public.academy_profiles where id=auth.uid() and status='active' and role='manager' for share;
 select * into member from public.academy_profiles where id=p_employee and status='active' and department='Зал' and position in ('Официант','Старший официант') for update;
 if actor.id is null or member.id is null or actor.id=member.id or p_action is null or
  not (p_action='assess' and academy_private.venue_scope(actor,member.restaurant_id)
   or p_action in ('approve','return') and actor.operations_director is true)
 then raise exception 'Нет прав на этот этап допуска.';end if;
 select * into prev from academy_private.waiter_practice where employee=member.id and current_record for update;
 if prev.id is distinct from p_expected or p_data->>'venue' is distinct from member.restaurant_id or p_data->>'job' is distinct from member.position
 or length(note)>1500 then raise exception 'Проверьте данные и обновите страницу.';end if;
 if p_action<>'return' and not academy_private.waiter_is_certified(member.id,member.restaurant_id,member.department,member.position)
 then raise exception 'Сначала нужны общая аттестация, кухня и бар.';end if;
 if p_action='assess' then
  cases:=case when member.position='Старший официант' then 7 else 5 end;
  if prev.stage in ('legacy','approved','pending') or (prev.revisit is not null and prev.revisit>current_date)
   or jsonb_array_length(p_data->'scores') is distinct from 29 or jsonb_array_length(p_data->'cases') is distinct from cases
   or exists(select from jsonb_array_elements(p_data->'scores') x where x not in ('1'::jsonb,'0'::jsonb,'-1'::jsonb))
   or exists(select from jsonb_array_elements(p_data->'cases') x where x not in ('1'::jsonb,'0'::jsonb))
   or jsonb_typeof(p_data->'critical') is distinct from 'boolean'
  then raise exception 'Проверьте дату и все пункты практики.';end if;
  select count(*) filter(where x<>'-1'),count(*) filter(where x='1') into observed,succeeded from jsonb_array_elements_text(p_data->'scores') x;
  if observed=0 then raise exception 'Нет проверенных критериев.';end if;
  passed:=succeeded*100>=85*observed and not (p_data->>'critical')::boolean and not (p_data->'cases' @> '[0]');
  decision:=case when passed then 'pending' else 'retry' end;
  update academy_private.waiter_practice set current_record=false where id=prev.id;
  insert into academy_private.waiter_practice(employee,venue,job,stage,director,director_name,report,revisit)
   values(member.id,member.restaurant_id,member.position,decision,actor.id,actor.full_name,
    jsonb_build_object('version',1,'scores',p_data->'scores','cases',p_data->'cases','critical',p_data->'critical','observed',observed,'succeeded',succeeded,'note',note),
    case when not passed then repeat_on end);
 else
  if prev.stage is distinct from 'pending' or prev.director=actor.id then raise exception 'Нужно подтверждение другого руководителя.';end if;
  decision:=case when p_action='approve' then 'approved' else 'retry' end;
  update academy_private.waiter_practice set stage=decision,operations=actor.id,operations_name=actor.full_name,reviewed_at=now(),
   feedback=note,revisit=case when decision='retry' then repeat_on end where id=prev.id;
 end if;
 if decision='retry' and (note is null or repeat_on is null or repeat_on<current_date)
 then raise exception 'Укажите, что доработать, с кем и когда пройти повторную проверку.';end if;
 update public.academy_profiles set training_level=training_level where id=member.id;
 insert into academy_private.audit_log(actor_id,action,target,details) values(actor.id,'waiter_practice',member.id::text,jsonb_build_object('stage',decision,'venue',member.restaurant_id));
end $review$;
revoke all on function public.academy_waiter_review(uuid,uuid,text,jsonb) from public,anon;
grant execute on function public.academy_waiter_review(uuid,uuid,text,jsonb) to authenticated;

-- Save only affected source records, including the private answer keys, for rollback.
do $content$
declare
 data jsonb:=(select body from waiter_data); rec public.academy_content; item jsonb; change jsonb;
 tid text; cid text; q jsonb; t jsonb; qs jsonb; keys_json jsonb; pos integer;
 before_items jsonb; revised jsonb; steps jsonb; parent jsonb; p jsonb; v text; pre text;
begin
 if exists(select from academy_private.audit_log where action='waiter_path_060') then return;end if;
 perform 1 from public.academy_content where published and kind in ('course','test') order by id for update;
 insert into academy_private.audit_log(action,target,details)
 select 'waiter_before_060',c.id,jsonb_build_object('content',to_jsonb(c),'keys',k.keys)
 from public.academy_content c left join academy_private.test_keys k on k.test_id=c.id
 where published and kind in ('course','test') and (c.id in ('waiter-internship','rvb--waiter-internship')
 or c.id in (select x->>'test' from jsonb_array_elements(data->'edits') x) or c.payload->'audiencePositions' ? 'Официант');

 for rec in select * from public.academy_content where published and kind in ('course','test')
 and payload->'audiencePositions' ? 'Официант' and not payload->'audiencePositions' ? 'Старший официант' loop
  p:=jsonb_set(rec.payload,'{audiencePositions}',rec.payload->'audiencePositions'||'["Старший официант"]'::jsonb);
  if p->'audiencePriorities' ? 'Официант' then
   p:=jsonb_set(p,'{audiencePriorities,Старший официант}',p#>'{audiencePriorities,Официант}');
  end if;
  for v in select jsonb_object_keys(p->'venueAudiencePriorities') loop
   if p->'venueAudiencePriorities'->v ? 'Официант' then
    p:=jsonb_set(p,array['venueAudiencePriorities',v,'Старший официант'],p->'venueAudiencePriorities'->v->'Официант');
   end if;
  end loop;
  update public.academy_content set payload=p,updated_at=now() where id=rec.id;
 end loop;
 for item in select value from jsonb_array_elements(data->'courses') loop
  if item->>'id' not in ('waiter-duties','senior-waiter') or item::text ~* '(₽|BYN|\mRUB\M)' then raise exception 'Unexpected shared lesson';end if;
  insert into public.academy_content(id,kind,title,department,payload,published) values(item->>'id','course',item->>'title','Зал',item,true);
 end loop;
 foreach pre in array array['','rvb--'] loop
  cid:=pre||'waiter-internship';
  tid:=pre||'waiter-situations-final';
  select * into strict rec from public.academy_content where id=cid and kind='course' and published;
  select jsonb_agg(x->'before' order by i),jsonb_agg(x->'after' order by i) into before_items,revised
   from jsonb_array_elements(data->'lessons') with ordinality as l(x,i) where x->>'course'=cid;
  if rec.payload->'lessons' is distinct from before_items or jsonb_array_length(revised)<>17
   or rec.payload#>>'{sequence,-1,id}' is distinct from '114202' or rec.payload#>>'{sequence,-2,id}' is distinct from '114201'
   or rec.payload->'testIds' ? tid then raise exception 'Stale internship %',cid;end if;
  if (pre<>'' and (revised::text ~* '(₽|\mRUB\M|российск[а-я]* руб)' or revised::text not like '%0 BYN%'))
   or (pre='' and (revised::text like '%BYN%' or revised::text not like '%0 ₽%'))
   then raise exception 'Currency mismatch %',cid;end if;
  select jsonb_agg(case when x->>'type'='lesson' then x||jsonb_build_object('title',l->>'title') else x end order by i)
  into steps from jsonb_array_elements(rec.payload->'sequence') with ordinality as z(x,i)
  left join jsonb_array_elements(revised) l on l->>'id'=x->>'id';
  steps:=jsonb_insert(steps,'{-1}',jsonb_build_object('type','test','id',tid));
  update public.academy_content set payload=payload||jsonb_build_object('lessons',revised,'sequence',steps,'outline',steps,
    'testIds',payload->'testIds'||jsonb_build_array(tid),'waiterRevision',1),updated_at=now() where id=cid;
 end loop;
 for tid in select distinct x->>'test' from jsonb_array_elements(data->'edits') x loop
  select * into strict rec from public.academy_content where id=tid and kind='test' and published and course_id in ('waiter-internship','rvb--waiter-internship');
  select keys into strict keys_json from academy_private.test_keys where test_id=tid for update;
  qs:=rec.payload->'questions';
  for change in select e from jsonb_array_elements(data->'edits') e where e->>'test'=tid loop
   q:=change->'question';
   select i-1 into strict pos from jsonb_array_elements(qs) with ordinality as z(x,i) where x->>'id'=q->>'id';
   if qs->pos is distinct from change->'before' then raise exception 'Stale question %',q->>'id';end if;
   qs:=jsonb_set(qs,array[pos::text],q);
   keys_json:=keys_json||jsonb_build_object(q->>'id',change->'key');
  end loop;
  update public.academy_content set payload=jsonb_set(payload,'{questions}',qs),updated_at=now() where id=tid;
  update academy_private.test_keys set keys=keys_json where test_id=tid;
 end loop;
 create temp table review_data on commit drop as select x->>'test' as test_id,x as body from jsonb_array_elements(data->'edits') x;
 for t in select value from jsonb_array_elements(data->'tests') loop
  foreach pre in array array['','rvb--'] loop
   if pre<>'' and t->>'course'<>'waiter-situations' then continue;end if;
   cid:=case when t->>'course'='waiter-situations' then pre||'waiter-internship' else t->>'course' end;
   tid:=pre||(t->>'id');
   select * into strict rec from public.academy_content where id=cid and published and kind='course' and payload->'testIds' ? tid;
   parent:=rec.payload;
   select jsonb_agg(x->'question' order by i),jsonb_object_agg(x#>>'{question,id}',x->'key') into qs,keys_json
    from jsonb_array_elements(t->'items') with ordinality as z(x,i);
   p:=jsonb_strip_nulls(jsonb_build_object('id',tid,'title',t->'title','questions',qs,'passCount',t->'passCount','timeLimitSeconds',0,
    'priority','attestation','brand',parent->'brand','trainingBrand',parent->'trainingBrand','requiredRestaurantIds',parent->'requiredRestaurantIds',
    'audiencePositions',case when cid='senior-waiter' then parent->'audiencePositions' else '["Официант","Старший официант"]'::jsonb end,
    'audienceLevels',parent->'audienceLevels','departments',parent->'departments'));
   insert into public.academy_content(id,kind,title,restaurant_id,department,course_id,payload,published)
    values(tid,'test',t->>'title',rec.restaurant_id,'Зал',cid,p,true);
   insert into academy_private.test_keys(test_id,keys) values(tid,keys_json);
   insert into review_data select tid,x from jsonb_array_elements(t->'items') x;
  end loop;
 end loop;
 if (select count(*) from review_data)<>84 or exists(
  select from review_data r left join public.academy_content c on c.id=r.test_id
  left join academy_private.test_keys k on k.test_id=c.id
  left join public.academy_content parent_course on parent_course.id=c.course_id
  where not coalesce(c.payload->'questions' @> jsonb_build_array(r.body->'question'),false)
   or k.keys->(r.body#>>'{question,id}') is distinct from r.body->'key'
   or r.body->'key' not in ('[0]'::jsonb,'[1]'::jsonb,'[2]'::jsonb)
   or (r.body->'question')-array['id','type','text','options']<>'{}'::jsonb
   or nullif(r.body->>'explanation','') is null
   or not exists(select from jsonb_array_elements(parent_course.payload->'lessons') l where l->>'id'=r.body->>'lesson')
 ) then raise exception 'Invalid questions, keys or feedback';end if;
 insert into academy_private.test_review_notes(test_id,question_id,question_text_hash,explanation,lesson_id)
  select test_id,body#>>'{question,id}',md5(body#>>'{question,text}'),body->>'explanation',body->>'lesson' from review_data
  on conflict(test_id,question_id,question_text_hash) do update set explanation=excluded.explanation,lesson_id=excluded.lesson_id;
 insert into academy_private.audit_log(action,target,details) values('waiter_path_060','waiter-internship',jsonb_build_object('revision',1));
end $content$;

-- Check published content with temporary employee accounts, then discard all test records.
select id as currency_review_id from public.academy_content
 where published and kind in ('course','test') and (restaurant_id='minsk' or payload->>'brand'='common')
 and payload::text ~* '(₽|\mRUB\M|[0-9]\s*руб)';
savepoint smoke;
do $setup$
declare v text; job text; emp uuid;
begin
 foreach v in array array['minsk','pushkino','khimki','mytishchi'] loop
  foreach job in array array['Официант','Старший официант'] loop
   emp:=gen_random_uuid();
   insert into auth.users(id,email) values(emp,emp::text||'@example.invalid');
   insert into public.academy_profiles(id,full_name,restaurant_id,department,position,training_level,role,status)
    values(emp,'Waiter check',v,'Зал',job,'trainee','employee','active');
   perform set_config('academy.check_'||v||case when job='Официант' then '_base' else '_senior' end,emp::text,true);
  end loop;
 end loop;
 perform set_config('academy.waiter_check',(select jsonb_object_agg(t.id,k.keys) from public.academy_content t join academy_private.test_keys k on k.test_id=t.id
 where t.id in ('waiter-duties-final','senior-waiter-final','waiter-situations-final','rvb--waiter-situations-final'))::text,true);
end $setup$;
set local role authenticated;
do $employee$
declare
 v text; senior boolean; cid text; tid text; course jsonb; lesson jsonb; titles text[]; keyset jsonb; attempt jsonb; result jsonb;
 answers jsonb; target integer; pass integer; feedback jsonb; employee uuid; dossier jsonb; steps_count int;
begin
 foreach v in array array['minsk','pushkino','khimki','mytishchi'] loop
  foreach senior in array array[false,true] loop
   employee:=current_setting('academy.check_'||v||case when senior then '_senior' else '_base' end)::uuid;
   perform set_config('request.jwt.claim.sub',employee::text,true);
   cid:=case when v='minsk' then 'rvb--waiter-internship' else 'waiter-internship' end;
   select array_agg(id) into titles from public.academy_content_catalog('course',null);
   if not ('waiter-duties'=any(titles) and cid=any(titles)) or ('senior-waiter'=any(titles)) is distinct from senior
    or (case when v='minsk' then 'waiter-internship' else 'rvb--waiter-internship' end)=any(titles)
   then raise exception 'Incorrect course access in % senior %',v,senior;end if;
   select m into strict dossier from jsonb_array_elements(public.academy_oral_data(false)->'members') m where m->>'id'=employee::text;
   if dossier->>'training_level' is distinct from 'trainee' or dossier->>'can_check'='true' or dossier->>'can_confirm'='true'
    or not exists(select from jsonb_array_elements(dossier#>'{general,courses}') x where x->>'id'=cid)
    then raise exception 'Bad training scope % senior %',v,senior;end if;
   steps_count:=0;
   for course in select payload from public.academy_content_catalog('course',null) where id in (cid,'waiter-duties','senior-waiter') loop
    for lesson in select value from jsonb_array_elements(course->'lessons') loop
     lesson:=public.academy_lesson_content(course->>'id',lesson->>'id');
     if coalesce(jsonb_array_length(lesson->'blocks'),0)=0
      or v='minsk' and lesson::text ~* '(₽|\mRUB\M|[0-9]\s*руб)' or v<>'minsk' and lesson::text like '%BYN%'
     then raise exception 'Invalid lesson % in %',lesson->>'id',v;end if;
     steps_count:=steps_count+1;
    end loop;
   end loop;
   if steps_count<>(case when senior then 27 else 18 end) then raise exception 'Unexpected lesson count % in %',steps_count,v;end if;
   foreach tid in array array['waiter-duties-final',case when v='minsk' then 'rvb--waiter-situations-final' else 'waiter-situations-final' end,'senior-waiter-final'] loop
    if not senior and tid='senior-waiter-final' then continue;end if;
    if not exists(select from jsonb_array_elements(dossier#>'{general,tests}') x where x->>'id'=tid)
    then raise exception 'Required test missing % in %',tid,v;end if;
    pass:=case when tid='senior-waiter-final' then 16 else 8 end;
    keyset:=current_setting('academy.waiter_check')::jsonb->tid;
    foreach target in array array[pass-1,pass] loop
     attempt:=public.academy_start_test(tid);
     select jsonb_object_agg(q->>'id',case when n<=target then keyset->(q->>'id')
      else jsonb_build_array(((keyset->(q->>'id')->>0)::int+1)%3) end)
      into answers from jsonb_array_elements(attempt->'questions') with ordinality as x(q,n);
     result:=public.academy_submit_test((attempt->>'attempt_id')::uuid,answers);
     feedback:=public.academy_test_mistakes((attempt->>'attempt_id')::uuid);
     if (result->>'score')::int is distinct from target or (result->>'passed')::boolean is distinct from (target>=pass)
      or jsonb_array_length(feedback) is distinct from pass*5/4-target
      or exists(select from jsonb_array_elements(feedback) f where f->>'explanation' is null or f->>'lesson_id' is null)
      then raise exception 'Grading check failed % in %',tid,v;end if;
    end loop;
   end loop;
  end loop;
 end loop;
end $employee$;
rollback to savepoint smoke;
notify pgrst,'reload schema';
commit;
