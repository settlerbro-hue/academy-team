\set VERBOSITY terse
begin;
set local statement_timeout='240s';
set local lock_timeout='10s';
select pg_advisory_xact_lock(hashtext('academy-floor-063'));
create temp table floor_file(raw text) on commit drop;
\copy floor_file from 'floor-release.txt'
create temp table floor_data on commit drop as select convert_from(decode(raw,'base64'),'UTF8')::jsonb body from floor_file;
create table if not exists academy_private.floor_practice(
 id uuid primary key default gen_random_uuid(),employee uuid not null references public.academy_profiles(id) on delete cascade,
 venue text not null, job text not null, stage text not null check(stage in ('legacy','pending','retry','approved')),
 director uuid, director_name text, checked_at timestamptz not null default clock_timestamp(),
 operations uuid, operations_name text, reviewed_at timestamptz, report jsonb not null default '{}',
 feedback text, revisit date, current_record boolean not null default true,
 check(stage='legacy' or director is not null and director<>employee),
 check(stage<>'approved' or operations is not null and operations<>director and operations<>employee)
);
create unique index if not exists floor_current on academy_private.floor_practice(employee) where current_record;
alter table academy_private.floor_practice enable row level security;
revoke all on academy_private.floor_practice from public,anon,authenticated;
lock table public.academy_profiles in share row exclusive mode;
insert into academy_private.floor_practice(employee,venue,job,stage)
 select id,restaurant_id,position,'legacy' from public.academy_profiles
 where position='Администратор зала' and training_level='certified' and restaurant_id is not null
 and not exists(select from academy_private.audit_log where action='floor_063')
 on conflict do nothing;
create or replace function academy_private.normalize_training_level() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if tg_op='UPDATE' and old.position in ('Официант','Старший официант')
   and (old.position,old.restaurant_id,old.department) is distinct from (new.position,new.restaurant_id,new.department) then
  update academy_private.waiter_practice set current_record=false where employee=old.id and current_record;
 end if;
 if tg_op='UPDATE' and old.position in ('Хостес','Старшая хостес')
 and (old.position,old.restaurant_id,old.department) is distinct from (new.position,new.restaurant_id,new.department) then
  update academy_private.hostess_signoff set current_record=false where employee=old.id and current_record;
 end if;
 if tg_op='UPDATE' and old.position='Администратор зала' and (old.position,old.restaurant_id,old.department) is distinct from (new.position,new.restaurant_id,new.department) then
  update academy_private.floor_practice set current_record=false where employee=old.id and current_record;
 end if;
 if new.position='Администратор зала' then
  new.training_level:=case when exists(select from academy_private.floor_practice f where f.employee=new.id and f.current_record and f.venue=new.restaurant_id and f.job=new.position and f.stage in ('legacy','approved')) then 'certified' else 'trainee' end;
 elsif new.position in ('Хостес','Старшая хостес') then
  new.training_level:=case when exists(select from academy_private.hostess_signoff h
   where h.employee=new.id and h.venue=new.restaurant_id and h.job=new.position and h.current_record
   and h.stage in ('legacy','approved')) then 'certified' else 'trainee' end;
 elsif new.department='Руководитель' or new.department is null then new.training_level:=null;
 elsif new.position in ('Официант','Старший официант') then
  new.training_level:=case when exists(select from academy_private.waiter_practice a
    where a.employee=new.id and a.venue=new.restaurant_id and a.job=new.position and a.current_record
    and (a.stage='legacy' or a.stage='approved' and academy_private.waiter_is_certified(new.id,new.restaurant_id,new.department,new.position)))
    then 'certified' else 'trainee' end;
 elsif new.training_level is null then new.training_level:='trainee';end if;
 return new;
end $$;
create or replace function public.academy_set_training_level(p_user_id uuid,p_level text) returns void language plpgsql security definer set search_path='' as $$
declare member public.academy_profiles;
begin
 select * into member from public.academy_profiles where id=p_user_id for update;
 if member.id is null or not academy_private.can_manage(p_user_id) then raise exception 'Можно менять уровень только сотрудников своей команды.';end if;
 if member.position in ('Официант','Старший официант') then raise exception 'Уровень официанта определяется аттестациями и допуском руководителей.';end if;
 if member.position='Администратор зала' then raise exception 'Допуск менеджера зала оформляется через аттестацию.';end if;
 if member.position in ('Хостес','Старшая хостес') then raise exception 'Допуск хостес оформляется в разделе аттестации.';end if;
 if member.department='Руководитель' or member.department is null or p_level is null or p_level not in ('trainee','certified') then raise exception 'Выберите стажёра или аттестованного сотрудника.';end if;
 update public.academy_profiles set training_level=p_level,updated_at=now() where id=p_user_id;
 insert into academy_private.audit_log(actor_id,action,target,details) values(auth.uid(),'training_level',p_user_id::text,jsonb_build_object('from',member.training_level,'to',p_level));
end $$;


create or replace function academy_private.guard_floor_mark() returns trigger language plpgsql security definer set search_path='' as $$
declare a public.academy_profiles; p public.academy_profiles;
begin
 if old.needs_review and not new.needs_review and old.snapshot->>'floorRevision'='1' and old.snapshot#>>'{questions,0,type}'='text' then
  select * into a from public.academy_profiles where id=auth.uid();
  select * into p from public.academy_profiles where id=old.user_id;
  if a.id is null or a.id=p.id or p.position is distinct from 'Администратор зала' or p.status is distinct from 'active' or not coalesce(academy_private.venue_scope(a,p.restaurant_id),false) or not (old.snapshot->'requiredRestaurantIds' ? p.restaurant_id)
    or new.reviewed_by is distinct from a.id then raise exception 'Практику проверяет управляющий заведения.';end if;
  if not new.passed and nullif(btrim(new.feedback),'') is null then raise exception 'Напишите, что нужно повторить.';end if;
  if new.passed and nullif(btrim(old.answers->>(old.snapshot#>>'{questions,0,id}')),'') is null then raise exception 'Пустой ответ нельзя зачесть.';end if;
 end if;
 return new;
end $$;
revoke all on function academy_private.guard_floor_mark() from public,anon,authenticated;
create or replace trigger guard_floor_mark before update of needs_review on public.academy_attempts
 for each row execute function academy_private.guard_floor_mark();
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
 'members',coalesce((select jsonb_agg(jsonb_build_object('id',p.id,'full_name',p.full_name,'restaurant_id',p.restaurant_id,'department',p.department,'position',p.position,'training_level',p.training_level,'hostess',case when p.position in ('Хостес','Старшая хостес') then
 (select to_jsonb(h)-array['employee','assessor','director'] from academy_private.hostess_signoff h where h.employee=p.id and h.venue=p.restaurant_id and h.job=p.position and h.current_record) end,
 'can_assess_hostess',academy_private.hostess_manager(actor,p),
 'can_approve_hostess',actor.id<>p.id and academy_private.venue_scope(actor,p.restaurant_id),
 'practice',case when p.position='Администратор зала' and (actor.id=p.id or actor.operations_director or academy_private.venue_scope(actor,p.restaurant_id)) then (select to_jsonb(f)-array['employee','director','operations'] from academy_private.floor_practice f where f.employee=p.id and f.venue=p.restaurant_id and f.job=p.position and f.current_record) when p.position in ('Официант','Старший официант') then
 (select to_jsonb(w)-array['employee','director','operations'] from academy_private.waiter_practice w where w.employee=p.id and w.venue=p.restaurant_id and w.job=p.position and w.current_record) end,
 'can_check',p.id<>actor.id and academy_private.venue_scope(actor,p.restaurant_id),
 'can_confirm',p.id<>actor.id and actor.role='manager' and actor.operations_director,
 'general',academy_private.general_training_status(p.id,p.restaurant_id,p.department,p.position),'can_grade_kitchen',academy_private.can_grade_oral(p.restaurant_id,'kitchen') and p.id<>actor.id,'can_grade_bar',academy_private.can_grade_oral(p.restaurant_id,'bar') and p.id<>actor.id) order by p.full_name) from public.academy_profiles p where p.status='active' and (p.id=actor.id or viewer and p_all and (actor.role='admin' or actor.operations_director or academy_private.venue_scope(actor,p.restaurant_id) or p.restaurant_id=actor.restaurant_id))),'[]'::jsonb),
 'assessments',coalesce((select jsonb_agg(to_jsonb(a) order by a.created_at desc,a.id desc) from public.academy_oral_assessments a where a.employee_id=actor.id or viewer and p_all and (actor.role='admin' or actor.operations_director or (academy_private.venue_scope(actor,a.restaurant_id) and exists(select 1 from public.academy_profiles m where m.id=a.employee_id and academy_private.venue_scope(actor,m.restaurant_id))) or a.restaurant_id=actor.restaurant_id and exists(select 1 from public.academy_profiles p where p.id=a.employee_id and p.restaurant_id=actor.restaurant_id))),'[]'::jsonb)) into result;
 return result;
end $function$;


create or replace function academy_private.floor_ready(p public.academy_profiles) returns boolean language sql stable security definer set search_path='' as $ready$
 with g as (select academy_private.general_training_status(p.id,p.restaurant_id,p.department,p.position) as status)
 select coalesce((status->>'passed')::boolean,false)
 and (select count(*) from jsonb_array_elements(status->'courses') c where c->>'complete'='true' and c->>'id' like '%floor-%')=11
 and (select count(*) from jsonb_array_elements(status->'tests') t where t->>'passed'='true' and t->>'course_id' like '%floor-practice')=10
 and not exists(select from public.academy_attempts a join public.academy_content c on c.id=a.test_id where a.user_id=p.id and a.needs_review and c.course_id like '%floor-practice' and c.payload->'requiredRestaurantIds' ? p.restaurant_id)
 from g
$ready$;
revoke all on function academy_private.floor_ready(public.academy_profiles) from public,anon,authenticated;
create or replace function public.academy_floor_review(p_employee uuid,p_expected uuid,p_action text,p_data jsonb)
returns void language plpgsql security definer set search_path='' as $review$
declare
 actor public.academy_profiles; member public.academy_profiles; prev academy_private.floor_practice;
 note text:=nullif(btrim(p_data->>'note'),''); repeat_on date:=nullif(p_data->>'date','')::date;
 passed boolean; observed integer; succeeded integer; cases integer; decision text;
begin
 select * into actor from public.academy_profiles where id=auth.uid() and status='active' and role='manager' for share;
 select * into member from public.academy_profiles where id=p_employee and status='active' and department='Зал' and position='Администратор зала' and role in ('employee','manager') and not operations_director and not venue_director for update;
 if actor.id is null or member.id is null or actor.id=member.id or p_action is null or
  not (p_action='assess' and academy_private.venue_scope(actor,member.restaurant_id)
   or p_action in ('approve','return') and actor.operations_director is true)
 then raise exception 'Нет прав на этот этап допуска.';end if;
 select * into prev from academy_private.floor_practice where employee=member.id and current_record for update;
 if prev.id is distinct from p_expected or p_data->>'venue' is distinct from member.restaurant_id or p_data->>'job' is distinct from member.position
 or length(note)>1500 then raise exception 'Проверьте данные и обновите страницу.';end if;
 if p_action<>'return' and not academy_private.floor_ready(member) then raise exception 'Нужно завершить обучение, десять письменных работ и экзамен.'; end if;
 if p_action='assess' then
  cases:=8;
  if prev.stage in ('legacy','approved','pending') or (prev.revisit is not null and prev.revisit>current_date)
   or jsonb_array_length(p_data->'scores') is distinct from 30 or jsonb_array_length(p_data->'cases') is distinct from cases
   or exists(select from jsonb_array_elements(p_data->'scores') x where x not in ('1'::jsonb,'0'::jsonb,'-1'::jsonb))
   or exists(select from jsonb_array_elements(p_data->'cases') x where x not in ('1','2','3','4','5'))
   or jsonb_typeof(p_data->'comments') is distinct from 'array' or jsonb_array_length(p_data->'comments')<>30
   or exists(select from jsonb_array_elements(p_data->'comments') x where jsonb_typeof(x)<>'string' or length(x#>>'{}')>300)
   or jsonb_typeof(p_data->'critical') is distinct from 'boolean'
  then raise exception 'Проверьте дату и все пункты практики.';end if;
  select count(*) filter(where x<>'-1'),count(*) filter(where x='1') into observed,succeeded from jsonb_array_elements_text(p_data->'scores') x;
  if observed=0 then raise exception 'Нет проверенных критериев.';end if;
  passed:=succeeded*100>=85*observed and not (p_data->>'critical')::boolean and not exists(select from jsonb_array_elements(p_data->'scores') with ordinality t(x,j) where j<=20 and x='-1');
  decision:=case when passed then 'pending' else 'retry' end;
  update academy_private.floor_practice set current_record=false where id=prev.id;
  insert into academy_private.floor_practice(employee,venue,job,stage,director,director_name,report,revisit)
   values(member.id,member.restaurant_id,member.position,decision,actor.id,actor.full_name,
    jsonb_build_object('version',1,'comments',p_data->'comments','scores',p_data->'scores','cases',p_data->'cases','critical',p_data->'critical','observed',observed,'succeeded',succeeded,'note',note),
    case when not passed then repeat_on end);
 else
  if prev.stage is distinct from 'pending' or prev.director=actor.id then raise exception 'Нужно подтверждение другого руководителя.';end if;
  decision:=case when p_action='approve' then 'approved' else 'retry' end;
  update academy_private.floor_practice set stage=decision,operations=actor.id,operations_name=actor.full_name,reviewed_at=now(),
   feedback=note,revisit=case when decision='retry' then repeat_on end where id=prev.id;
 end if;
 if decision='retry' and (note is null or repeat_on is null or repeat_on<current_date)
 then raise exception 'Укажите, что доработать, с кем и когда пройти повторную проверку.';end if;
 update public.academy_profiles set training_level=training_level where id=member.id;
 insert into academy_private.audit_log(actor_id,action,target,details) values(actor.id,'floor_practice',member.id::text,jsonb_build_object('stage',decision,'venue',member.restaurant_id));
end $review$;
revoke all on function public.academy_floor_review(uuid,uuid,text,jsonb) from public,anon;
grant execute on function public.academy_floor_review(uuid,uuid,text,jsonb) to authenticated;

-- Shared quizzes keep the original passCount for every other position and for existing attempts.
create or replace function academy_private.floor_shared_threshold() returns trigger
 language plpgsql security definer set search_path='' as $threshold$
begin
 if new.submitted_at is null and exists(select from public.academy_profiles p where p.id=new.user_id and p.department='Зал' and p.position='Администратор зала')
 and exists(select from public.academy_content t join public.academy_content c on c.id=t.course_id
   where t.id=new.test_id and t.published and c.id in ('welcome-90','guru-43403','adaptation','guru-25811','rvb--guru-25811')
   and (not c.payload ? 'completionTestIds' or c.payload->'completionTestIds' ? t.id))
 then
  new.snapshot:=jsonb_set(new.snapshot,'{passCount}',to_jsonb(ceil(jsonb_array_length(new.snapshot->'questions')*0.85)::int));
 end if;
 return new;
end $threshold$;
revoke all on function academy_private.floor_shared_threshold() from public,anon,authenticated;
create or replace trigger floor_shared_threshold before insert on public.academy_attempts for each row execute function academy_private.floor_shared_threshold();

create or replace function academy_private.foundation_audience_for(p public.academy_profiles,c public.academy_content)
returns boolean language sql stable set search_path='' as $audience$
 select case when c.payload->>'floorRevision'='1' then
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
 or (p.department='Бар' and p.position='Бармен')
 or (p.department='Зал' and p.position in ('Официант','Старший официант'))
 end
$audience$;
do $publish$
declare data jsonb:=(select body from floor_data); item jsonb; p jsonb; ident text; k text; v text; prev public.academy_content; optional boolean;
begin
 if jsonb_array_length(data->'courses')<>24 or jsonb_array_length(data->'tests')<>50 or jsonb_array_length(data->'retire')<>10 or jsonb_array_length(data->'menu')<>120 then raise exception 'Wrong file';end if;
 perform set_config('academy.host_keys',(select jsonb_object_agg(x#>>'{payload,id}',x->'keys') from jsonb_array_elements(data->'tests') x)::text,true);
 if exists(select from academy_private.audit_log where action='floor_063') then
  if exists(select from jsonb_array_elements((data->'courses')||(data->'tests')) x left join public.academy_content c on c.id=x#>>'{payload,id}' where c.published is not true or c.payload is distinct from x->'payload') then raise exception 'Manager content changed after release'; end if;
  return;
 end if;

 select string_agg(x->>'id',',') into ident from jsonb_array_elements(data->'menu') x
  where not exists(select from public.academy_content c where c.id=x->>'id' and c.published and c.kind='menu' and c.title=x->>'title' and c.payload->>'brand'=x->>'brand'
   and c.payload->>'menuSection'=x->>'section' and c.payload->>'subcategory' is not distinct from x->>'subcategory'
   and case when c.id in ('90-bar-r103-1','90-bar-r104-1') then
     c.payload->>'composition' ilike case c.id when '90-bar-r103-1' then '%Балчуг%' else '%Aberfort%' end
     and c.payload->>'composition' ilike case c.id when '90-bar-r103-1' then '%водк%' else '%виски%' end
   else c.payload->>'volume' is not distinct from x->>'volume' and coalesce(nullif(c.payload->>'composition',''),c.payload->>'description','')=x->>'source' end);
 if ident is not null then raise exception 'Review menu %',ident;end if;
 lock table public.academy_content in share row exclusive mode;
 insert into academy_private.audit_log(action,target,details)
 select 'floor_063_before',c.id,jsonb_build_object('content',to_jsonb(c),'keys',k.keys)
 from public.academy_content c left join academy_private.test_keys k on k.test_id=c.id
 where c.kind in ('course','test') and c.published and (c.payload->'audiencePositions' ? 'Администратор зала'
 or c.course_id in ('guru-25811','rvb--guru-25811','guru-42932','rvb--guru-42932'));
 for prev in select * from public.academy_content where published and kind='course' and payload->'audiencePositions' ? 'Администратор зала'
  and (id like '%guru-25811' or id in ('guru-50012','guru-50011','rvb-waiter-kitchen-menu','rvb-waiter-bar-menu','guru-51132','rvb--guru-51132','waiter-internship','rvb--waiter-internship','hostess-standards','rvb--hostess-standards','waiter-standards','rvb--waiter-standards')) loop
  p:=prev.payload;
  k:=case when prev.id like '%guru-25811' then 'start' else 'additional' end;
  p:=jsonb_set(p,'{audiencePriorities}',coalesce(p->'audiencePriorities','{}')||jsonb_build_object('Администратор зала',k));
  for v in select jsonb_object_keys(p->'venueAudiencePriorities') loop
   p:=jsonb_set(p,array['venueAudiencePriorities',v,'Администратор зала'],to_jsonb(k));
  end loop;
  update public.academy_content set payload=p,updated_at=now() where id=prev.id and payload is distinct from p;
 end loop;
 for item in select value from jsonb_array_elements(data->'hr') loop
  update public.academy_content set payload=payload||jsonb_build_object('lessons',item->'lessons','sequence',item->'seq','outline',item->'seq'),updated_at=now()
   where id=item->>'id' and kind='course' and published and payload->'lessons'=item->'before' and jsonb_array_length(payload->'completionTestIds')=7;
  if not found then raise exception 'Stale HR course %',item->>'id';end if;
  for ident,k in select * from jsonb_each_text(item->'names') loop
   update public.academy_content set title=k,payload=payload||jsonb_build_object('title',k),updated_at=now() where id=ident and course_id=item->>'id' and kind='test' and published;
   if not found then raise exception 'Missing HR check %',ident;end if;
  end loop;
 end loop;
 for item in select value from jsonb_array_elements(data->'retire') loop
  update public.academy_content set published=false,updated_at=now() where id=item->>'id' and published and kind='test' and payload->'questions'=item->'before';
  if not found then raise exception 'Review old test %',item->>'id';end if;
 end loop;
 for item in select value from jsonb_array_elements((data->'courses')||(data->'tests')) loop
  p:=item->'payload';ident:=p->>'id'; k:=case when item ? 'course' then 'test' else 'course' end;
  select * into prev from public.academy_content where id=ident;
  if (prev.id is not null)<>(coalesce(item->'before','null')<>'null') or prev.id is not null and
   (prev.kind<>k or not prev.published or prev.payload->(case when k='course' then 'lessons' else 'questions' end) is distinct from item->'before')
   then raise exception 'Stale content %',ident;end if;
  if p->>'floorRevision' is distinct from '1' or p->'requiredRestaurantIds' is distinct from
   (case when ident like 'rvb-%' then '["minsk"]'::jsonb else '["pushkino","khimki","mytishchi"]'::jsonb end)
   or (p->>'trainingBrand'='rvb')<>(ident like 'rvb-%') then raise exception 'Venue mismatch %',ident;end if;
  if k='test' and not exists(select from public.academy_content where id=item->>'course' and payload->'testIds' ? ident and payload->'requiredRestaurantIds'=p->'requiredRestaurantIds') then raise exception 'Link %',ident;end if;
  insert into public.academy_content(id,kind,title,department,restaurant_id,course_id,payload,published,updated_at)
  values(ident,k,p->>'title','Зал',case when ident like 'rvb-%' then 'minsk' end,item->>'course',p,true,now())
  on conflict(id) do update set title=excluded.title,department=excluded.department,restaurant_id=excluded.restaurant_id,course_id=excluded.course_id,payload=excluded.payload,updated_at=now();
  if k='test' then
   insert into academy_private.test_keys(test_id,keys) values(ident,item->'keys') on conflict(test_id) do update set keys=excluded.keys;
   insert into academy_private.test_review_notes(test_id,question_id,question_text_hash,explanation,lesson_id)
    select ident,x->>'id',md5(x->>'text'),item->'notes'->(x->>'id')->>'explanation',item->'notes'->(x->>'id')->>'lesson'
    from jsonb_array_elements(p->'questions') x where x->>'type'<>'text'
    on conflict(test_id,question_id,question_text_hash) do update set explanation=excluded.explanation,lesson_id=excluded.lesson_id;
  end if;
 end loop;
 insert into academy_private.audit_log(action,target,details) values('floor_063','all','{"courses":24,"assessments":50}');
end $publish$;

do $ref$
begin
 perform set_config('qa.keys',(select jsonb_object_agg(c.id,k.keys) from public.academy_content c join academy_private.test_keys k on k.test_id=c.id where c.published and c.kind='test' and (c.course_id like '%floor-%' or c.course_id like '%guru-25811' or c.course_id like '%guru-42932' or c.course_id in ('guru-43403','welcome-90','adaptation')))::text,true);
end $ref$;
-- Transient users, submissions, reviews and admission decisions never persist.
savepoint floor_check;
do $setup$
declare v text; i int; emp uuid;
begin
 foreach v in array array['minsk','mytishchi','khimki','pushkino'] loop
  for i in 1..4 loop
   emp:=gen_random_uuid();
   insert into auth.users(id,email) values(emp,emp::text||'@example.invalid');
   insert into public.academy_profiles(id,full_name,restaurant_id,department,position,training_level,role,status,venue_director)
   values(emp,'Course check',v,case when i=4 then 'Руководитель' else 'Зал' end,
    (array['Администратор зала','Администратор зала','Официант','Управляющий'])[i],'trainee',case when i in (1,3) then 'employee' else 'manager' end,'active',i=4);
   perform set_config('academy.host_'||v||i,emp::text,true);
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
   job:='Администратор зала';
   emp:=current_setting('academy.host_'||v||i)::uuid;
   perform set_config('request.jwt.claim.sub',emp::text,true);
   cs:=array['welcome-90','guru-43403','adaptation',prefix||'floor-duties',prefix||'guru-42932',prefix||'guru-25811',prefix||'floor-control',prefix||'floor-booking',prefix||'floor-cash',prefix||'floor-conflict',prefix||'floor-kitchen',prefix||'floor-bar',prefix||'floor-safety',prefix||'floor-kpi',prefix||'floor-practice',prefix||'floor-exam'];
   select jsonb_agg(to_jsonb(d)) into cat from public.academy_content_catalog(null,null) d where published and kind in ('course','test');
   if exists(select from jsonb_array_elements(cat) d where (d->>'kind'='course' and d->>'id' like '%floor-%' and not d->>'id'=any(cs)) or (d->>'kind'='test' and d->>'course_id' like '%floor-%' and not d->>'course_id'=any(cs))) then raise exception 'Unexpected role or venue % %',v,i;end if;
   num:=0;qcount:=0;manual:=0;
   foreach cid in array cs loop
    select d->'payload' into strict courses from jsonb_array_elements(cat) d where d->>'id'=cid;
    for lid in select l->>'id' from jsonb_array_elements(courses->'lessons') l loop
     lesson:=public.academy_lesson_content(cid,lid);
     if coalesce(jsonb_array_length(lesson->'blocks'),0)=0 then raise exception 'Empty lesson % % % %',v,i,cid,lid;end if;
     perform public.academy_complete_lesson(cid,lid);
     num:=num+1;
    end loop;
    for tid,pass in select d->>'id',(d#>>'{payload,passCount}')::int from jsonb_array_elements(cat) d where d->>'course_id'=cid and d->>'kind'='test' and (not courses ? 'completionTestIds' or courses->'completionTestIds' ? (d->>'id')) loop
     if cid in ('welcome-90','guru-43403','adaptation','guru-25811','rvb--guru-25811') then
      select ceil((d#>>'{payload,questionCount}')::int*0.85)::int into pass from jsonb_array_elements(cat) d where d->>'id'=tid;
     end if;
     keys:=current_setting('qa.keys')::jsonb->tid;
     if cid like '%floor-practice' then
      manual:=manual+1;
      for grade in 0..1 loop
       att:=public.academy_start_test(tid);a:=(att->>'attempt_id')::uuid;
       if att#>>'{questions,0,type}' is distinct from 'text' then raise exception 'Not text %',tid;end if;
       result:=public.academy_submit_test(a,jsonb_build_object(att#>>'{questions,0,id}','Учебная проверка'));
       if manual=10 and grade=1 and (public.academy_oral_data(false)#>>'{members,0,general,passed}') is distinct from 'false' then raise exception 'Pending assignment counted %',tid;end if;
       if result->>'needs_review' is distinct from 'true' or result->>'passed' is distinct from 'false' then raise exception 'Manual status %',tid;end if;
       perform set_config('request.jwt.claim.sub',current_setting('academy.host_'||v||4),true);
       perform public.academy_review_attempt(a,grade,case when grade=0 then 'Повторить' else 'Зачтено' end);
       perform set_config('request.jwt.claim.sub',emp::text,true);
       if not exists(select from public.academy_attempts where id=a and user_id=emp and not needs_review and passed=(grade=1) and score=grade) then raise exception 'Review not counted %',tid;end if;
      end loop;
     else
      qcount:=qcount+1;
      if pass is null or pass<1 or keys is null then raise exception 'Threshold or key %',tid;end if;
      if (cid like '%floor-kitchen' or cid like '%floor-bar') and pass<>26 or cid like '%floor-exam' and pass<>34 or cid like '%floor-cash' and pass<>8 or cid like '%floor-safety' and pass<>5 then raise exception 'Unexpected threshold %',tid;end if;
      foreach target in array array[pass-1,pass] loop
       att:=public.academy_start_test(tid);a:=(att->>'attempt_id')::uuid;n:=jsonb_array_length(att->'questions');
       if n is null or n<pass or exists(select from jsonb_array_elements(att->'questions') x where nullif(btrim(x->>'text'),'') is null or coalesce(jsonb_array_length(x->'options'),0)<2 or keys->(x->>'id') is null) then raise exception 'Empty quiz or option %',tid;end if;
       select jsonb_object_agg(x->>'id',case when j<=target then keys->(x->>'id') else '[]'::jsonb end) into answers from jsonb_array_elements(att->'questions') with ordinality as z(x,j);
       result:=public.academy_submit_test(a,answers);
       wrong:=public.academy_test_mistakes(a);
       if (result->>'score')::int is distinct from target or (result->>'passed')::boolean is distinct from (target>=pass) or (result->>'needs_review')::boolean is distinct from false
        or jsonb_array_length(wrong) is distinct from n-target or not exists(select from public.academy_attempts where id=a and user_id=emp and score=target and passed=(target>=pass) and submitted_at is not null)
        then raise exception 'Wrong result % role % for % target % of %',v,i,tid,target,n;end if;
       if cid like '%floor-%' and exists(select from jsonb_array_elements(wrong) m where m->>'explanation' is null or m->>'lesson_id' is null or m->'correct' is distinct from keys->(att->'questions'->((m->>'index')::int)->>'id')) then raise exception 'Review %',tid;end if;
      end loop;
     end if;
    end loop;
   end loop;
   select jsonb_agg(jsonb_build_object('course_id',course_id,'lesson_id',lesson_id)) into progress from public.academy_progress where user_id=emp;
   select jsonb_agg(jsonb_build_object('test_id',test_id,'passed',passed,'needs_review',needs_review)) into history from public.academy_attempts where user_id=emp;
   g:=public.academy_oral_data(false)#>'{members,0,general}';
   if jsonb_array_length(progress)<>num or num<>98 or manual<>10 or qcount<>25 then raise exception 'Totals % % lessons % checks % tasks %',v,i,num,qcount,manual;end if;
   raise notice 'QA % role % lessons % auto % manual % general %',v,i,num,qcount,manual,g->>'passed';
   if g->>'passed' is distinct from 'true' then raise notice 'QA pending % %', (select string_agg(x->>'id',',') from jsonb_array_elements(g->'courses') x where x->>'complete'='false'),(select string_agg(x->>'id',',') from jsonb_array_elements(g->'tests') x where x->>'passed'='false');end if;

   if g->>'passed' is distinct from 'true' or jsonb_array_length(g->'courses')<>16 then raise exception 'Required courses mismatch %: %',v,(select string_agg(x->>'id',',') from jsonb_array_elements(g->'courses') x);end if;
   form:=jsonb_build_object('venue',v,'job',job,'scores',array_fill(1,array[30]),'comments',array_fill(''::text,array[30]),'cases',array_fill(4,array[8]),'critical',false,'note','QA','date',current_date);
   blocked:=false;
   begin perform public.academy_floor_review(emp,null,'assess',form); exception when raise_exception then blocked:=true;end;
   if not blocked then raise exception 'Self-grading';end if;
   perform set_config('request.jwt.claim.sub',current_setting('academy.host_'||v||4),true);
   perform public.academy_floor_review(emp,null,'assess',jsonb_set(form,'{scores,0}','-1'));
   perform set_config('request.jwt.claim.sub',emp::text,true);
   snap:=public.academy_oral_data(false)#>'{members,0,practice}';
   if snap->>'stage' is distinct from 'retry' then raise exception 'Mandatory observation';end if;
   perform set_config('request.jwt.claim.sub',current_setting('academy.host_'||v||4),true);
   perform public.academy_floor_review(emp,(snap->>'id')::uuid,'assess',form);
   perform set_config('request.jwt.claim.sub',emp::text,true);
   snap:=public.academy_oral_data(false)#>'{members,0,practice}';
   if snap->>'stage' is distinct from 'pending' then raise exception 'Missing director stage';end if;
   decision:=(snap->>'id')::uuid;
   perform set_config('request.jwt.claim.sub',current_setting('academy.host_'||v||4),true);
   blocked:=false;
   begin perform public.academy_floor_review(emp,decision,'approve',form); exception when raise_exception then blocked:=true;end;
   if not blocked then raise exception 'Separation of authority';end if;
   perform set_config('request.jwt.claim.sub',emp::text,true);
   if not exists(select from public.academy_profiles where id=emp and training_level='trainee') then raise exception 'Unexpected certification %',v;end if;
  end loop;
  perform set_config('request.jwt.claim.sub',current_setting('academy.host_'||v||3),true);
  if exists(select from public.academy_content_catalog('course',null) where payload ? 'floorRevision') then raise exception 'Waiter scope %',v;end if;
 end loop;
end $qa$;
rollback to savepoint floor_check;
notify pgrst,'reload schema';
commit;
