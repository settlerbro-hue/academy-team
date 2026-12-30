\set VERBOSITY terse
begin;
set local statement_timeout='240s';
set local lock_timeout='10s';
select pg_advisory_xact_lock(hashtext('academy-hostess-062'));
create temp table hostess_file(raw text) on commit drop;
\copy hostess_file from 'hostess-release.txt'
create temp table hostess_data on commit drop as select convert_from(decode(raw,'base64'),'UTF8')::jsonb body from hostess_file;
CREATE OR REPLACE FUNCTION academy_private.valid_work(p_restaurant text, p_department text, p_position text)
 RETURNS boolean
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
 select coalesce((p_restaurant='network' and p_department='Руководитель' and p_position='Управляющая компания') or p_restaurant in ('minsk','pushkino','khimki','mytishchi') and (
 (p_department='Зал' and p_position in ('Официант','Старший официант','Администратор зала','Хостес','Старшая хостес')) or
 (p_department='Бар' and p_position in ('Старший бармен','Барбэк','Бармен','Бар-менеджер')) or
 (p_department='Кухня' and p_position in ('Повар','Шеф-повар')) or
 (p_department='Арт' and p_position='Сотрудник арт') or
 (p_department='Кальян' and p_position in ('Кальянный мастер','Старший кальянный мастер')) or
 (p_department='Руководитель' and p_position in ('Руководитель','Управляющий'))),false)
$function$;

create table if not exists academy_private.hostess_signoff(
 id uuid primary key default gen_random_uuid(),employee uuid not null references public.academy_profiles(id) on delete cascade,
 venue text not null,job text not null,stage text not null check(stage in ('legacy','pending','retry','approved')),
 assessor uuid, assessor_name text, assessment text, assessed_at timestamptz default clock_timestamp(),
 director uuid, director_name text, feedback text, decided_at timestamptz, current_record boolean not null default true,
 check(stage='legacy' or assessor is not null and assessor<>employee),
 check(stage not in ('approved','retry') or director is not null and director<>employee and director<>assessor)
);
create unique index if not exists hostess_current on academy_private.hostess_signoff(employee) where current_record;
alter table academy_private.hostess_signoff enable row level security;
revoke all on academy_private.hostess_signoff from public,anon,authenticated;
lock table public.academy_profiles in share row exclusive mode;
insert into academy_private.hostess_signoff(employee,venue,job,stage)
 select id,restaurant_id,position,'legacy' from public.academy_profiles
 where position='Хостес' and training_level='certified' and restaurant_id is not null
 and not exists(select from academy_private.audit_log where action='hostess_062') on conflict do nothing;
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
 if new.position in ('Хостес','Старшая хостес') then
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
 if member.position in ('Хостес','Старшая хостес') then raise exception 'Допуск хостес оформляется в разделе аттестации.';end if;
 if member.department='Руководитель' or member.department is null or p_level is null or p_level not in ('trainee','certified') then raise exception 'Выберите стажёра или аттестованного сотрудника.';end if;
 update public.academy_profiles set training_level=p_level,updated_at=now() where id=p_user_id;
 insert into academy_private.audit_log(actor_id,action,target,details) values(auth.uid(),'training_level',p_user_id::text,jsonb_build_object('from',member.training_level,'to',p_level));
end $$;


create or replace function academy_private.hostess_manager(a public.academy_profiles,p public.academy_profiles)
returns boolean language sql stable set search_path='' as $$
 select coalesce(a.id<>p.id and a.role='manager' and a.status='active' and not a.venue_director and not a.operations_director
 and a.department='Зал' and a.restaurant_id=p.restaurant_id and p.department='Зал' and p.position in ('Хостес','Старшая хостес')
 and p.status='active' and p.role='employee',false)
$$;
revoke all on function academy_private.hostess_manager(public.academy_profiles,public.academy_profiles) from public,anon,authenticated;
create or replace function academy_private.guard_hostess_mark() returns trigger language plpgsql security definer set search_path='' as $$
declare a public.academy_profiles; p public.academy_profiles;
begin
 if old.needs_review and not new.needs_review and old.snapshot->>'hostessRevision'='1' and old.snapshot#>>'{questions,0,type}'='text' then
  select * into a from public.academy_profiles where id=auth.uid();
  select * into p from public.academy_profiles where id=old.user_id;
  if not academy_private.hostess_manager(a,p) or not (old.snapshot->'requiredRestaurantIds' ? p.restaurant_id)
    or new.reviewed_by is distinct from a.id then raise exception 'Практику проверяет менеджер зала своего заведения.';end if;
  if not new.passed and nullif(btrim(new.feedback),'') is null then raise exception 'Напишите, что нужно повторить.';end if;
  if new.passed and nullif(btrim(old.answers->>(old.snapshot#>>'{questions,0,id}')),'') is null then raise exception 'Пустой ответ нельзя зачесть.';end if;
 end if;
 return new;
end $$;
revoke all on function academy_private.guard_hostess_mark() from public,anon,authenticated;
create or replace trigger guard_hostess_mark before update of needs_review on public.academy_attempts
 for each row execute function academy_private.guard_hostess_mark();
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
 'practice',case when p.position in ('Официант','Старший официант') then
 (select to_jsonb(w)-array['employee','director','operations'] from academy_private.waiter_practice w where w.employee=p.id and w.venue=p.restaurant_id and w.job=p.position and w.current_record) end,
 'can_check',p.id<>actor.id and academy_private.venue_scope(actor,p.restaurant_id),
 'can_confirm',p.id<>actor.id and actor.role='manager' and actor.operations_director,
 'general',academy_private.general_training_status(p.id,p.restaurant_id,p.department,p.position),'can_grade_kitchen',academy_private.can_grade_oral(p.restaurant_id,'kitchen') and p.id<>actor.id,'can_grade_bar',academy_private.can_grade_oral(p.restaurant_id,'bar') and p.id<>actor.id) order by p.full_name) from public.academy_profiles p where p.status='active' and (p.id=actor.id or viewer and p_all and (actor.role='admin' or actor.operations_director or academy_private.venue_scope(actor,p.restaurant_id) or p.restaurant_id=actor.restaurant_id))),'[]'::jsonb),
 'assessments',coalesce((select jsonb_agg(to_jsonb(a) order by a.created_at desc,a.id desc) from public.academy_oral_assessments a where a.employee_id=actor.id or viewer and p_all and (actor.role='admin' or actor.operations_director or (academy_private.venue_scope(actor,a.restaurant_id) and exists(select 1 from public.academy_profiles m where m.id=a.employee_id and academy_private.venue_scope(actor,m.restaurant_id))) or a.restaurant_id=actor.restaurant_id and exists(select 1 from public.academy_profiles p where p.id=a.employee_id and p.restaurant_id=actor.restaurant_id))),'[]'::jsonb)) into result;
 return result;
end $function$;

create or replace function public.academy_hostess_signoff(p_employee uuid,p_expected uuid,p_action text,p_venue text,p_job text,p_note text)
returns void language plpgsql security definer set search_path='' as $$
declare a public.academy_profiles; p public.academy_profiles; prev academy_private.hostess_signoff; g jsonb; tid text;
begin
 select * into a from public.academy_profiles where id=auth.uid() and status='active' and role='manager' for share;
 select * into p from public.academy_profiles where id=p_employee and status='active' and role='employee'
  and department='Зал' and position in ('Хостес','Старшая хостес') for update;
 if a.id is null or p.id is null or p.id=a.id or p.restaurant_id is distinct from p_venue or p.position is distinct from p_job or
  p_action is null or not (p_action='assess' and academy_private.hostess_manager(a,p) or p_action in ('approve','return') and academy_private.venue_scope(a,p.restaurant_id))
 then raise exception 'Нет доступа к этому этапу.';end if;
 select * into prev from academy_private.hostess_signoff where employee=p_employee and current_record for update;
 if prev.id is distinct from p_expected then raise exception 'Решение изменилось. Обновите страницу.';end if;
 if length(p_note)>1200 or (p_action<>'approve' and nullif(btrim(p_note),'') is null) then raise exception 'Добавьте комментарий до 1200 знаков.';end if;
 if p_action<>'return' then
  g:=academy_private.general_training_status(p.id,p.restaurant_id,p.department,p.position);
  tid:=case when p.restaurant_id='minsk' then 'rvb-hostess-practice' else 'hostess-practice' end;
  if g->>'passed' is distinct from 'true'
   or (select count(*) from jsonb_array_elements(g->'tests') x where x->>'course_id'=tid and x->>'passed'='true')<>8
   or exists(select from public.academy_attempts att join public.academy_content c on c.id=att.test_id where att.user_id=p.id and c.course_id=tid and att.needs_review)
  then raise exception 'Завершите обучение и проверку восьми практических заданий.';end if;
 end if;
 if p_action='assess' then
  if prev.stage is not null and prev.stage<>'retry' then raise exception 'Практика уже принята.';end if;
  update academy_private.hostess_signoff set current_record=false where id=prev.id;
  insert into academy_private.hostess_signoff(employee,venue,job,stage,assessor,assessor_name,assessment)
   values(p.id,p.restaurant_id,p.position,'pending',a.id,a.full_name,btrim(p_note));
 else
  if prev.stage is distinct from 'pending' or prev.assessor=a.id then raise exception 'Нужна проверка менеджера зала.';end if;
  update academy_private.hostess_signoff set stage=case when p_action='approve' then 'approved' else 'retry' end,
   director=a.id,director_name=a.full_name,decided_at=now(),feedback=btrim(p_note) where id=prev.id;
 end if;
 update public.academy_profiles set training_level=training_level,updated_at=now() where id=p.id;
 insert into academy_private.audit_log(actor_id,action,target,details) values(a.id,'hostess_signoff',p.id::text,jsonb_build_object('action',p_action,'venue',p.restaurant_id));
end $$;
revoke all on function public.academy_hostess_signoff(uuid,uuid,text,text,text,text) from public,anon;
grant execute on function public.academy_hostess_signoff(uuid,uuid,text,text,text,text) to authenticated;

create or replace function academy_private.foundation_audience_for(p public.academy_profiles,c public.academy_content)
returns boolean language sql stable set search_path='' as $audience$
 select case when c.payload->>'hostessRevision'='1' then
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
declare data jsonb:=(select body from hostess_data); item jsonb; p jsonb; ident text; k text; v text; prev public.academy_content; optional boolean;
begin
 if jsonb_array_length(data->'courses')<>12 or jsonb_array_length(data->'tests')<>28 or jsonb_array_length(data->'retire')<>4 then raise exception 'Wrong file';end if;
 perform set_config('academy.host_keys',(select jsonb_object_agg(x#>>'{payload,id}',x->'keys') from jsonb_array_elements(data->'tests') x)::text,true);
 if exists(select from academy_private.audit_log where action='hostess_062') then
  if exists(select from jsonb_array_elements((data->'courses')||(data->'tests')) x left join public.academy_content c on c.id=x#>>'{payload,id}' where c.published is not true or c.payload is distinct from x->'payload') then raise exception 'Hostess content changed after release'; end if;
  return;
 end if;
 for item in select value from jsonb_array_elements(data->'menu') loop
  if not exists(select from public.academy_content where id=item->>'id' and published and kind='menu' and title=item->>'title' and coalesce(payload->>'brand',case when restaurant_id='minsk' then 'rvb' else '90' end)=item->>'brand') then raise exception 'Review menu %',item->>'id';end if;
 end loop;
 lock table public.academy_content in share row exclusive mode;
 insert into academy_private.audit_log(action,target,details)
 select 'hostess_062_before',c.id,jsonb_build_object('content',to_jsonb(c),'keys',k.keys)
 from public.academy_content c left join academy_private.test_keys k on k.test_id=c.id
 where c.kind in ('course','test') and c.published and (c.payload->'audiencePositions' ? 'Хостес'
 or c.id in (select coalesce(x->>'id',x#>>'{payload,id}') from jsonb_array_elements((data->'courses')||(data->'tests')||(data->'retire')) x));
 for prev in select * from public.academy_content where published and kind in ('course','test') and payload->'audiencePositions' ? 'Хостес' loop
  p:=prev.payload;
  if not p->'audiencePositions' ? 'Старшая хостес' then p:=jsonb_set(p,'{audiencePositions}',(p->'audiencePositions')||'["Старшая хостес"]'::jsonb);end if;
  optional:=prev.id in ('guru-50012','rvb-waiter-bar-menu','rvb-waiter-kitchen-menu','guru-50011');
  if optional or p->'audiencePriorities' ? 'Хостес' then
   p:=jsonb_set(p,'{audiencePriorities}',coalesce(p->'audiencePriorities','{}')||case when optional then '{"Хостес":"additional","Старшая хостес":"additional"}'::jsonb else jsonb_build_object('Старшая хостес',p#>>'{audiencePriorities,Хостес}') end);
  end if;
  for v in select jsonb_object_keys(p->'venueAudiencePriorities') loop
   if optional or p->'venueAudiencePriorities'->v ? 'Хостес' then
    p:=jsonb_set(p,array['venueAudiencePriorities',v],(p->'venueAudiencePriorities'->v)||case when optional then '{"Хостес":"additional","Старшая хостес":"additional"}'::jsonb else jsonb_build_object('Старшая хостес',p->'venueAudiencePriorities'->v->>'Хостес') end);
   end if;
  end loop;
  update public.academy_content set payload=p,updated_at=now() where id=prev.id and payload is distinct from p;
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
  if p->>'hostessRevision' is distinct from '1' or p->'requiredRestaurantIds' is distinct from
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
 insert into academy_private.audit_log(action,target,details) values('hostess_062','all','{"courses":12,"assessments":28}');
end $publish$;

-- Transient users, submissions, reviews and admission decisions never persist.
savepoint hostess_check;
do $setup$
declare v text; i int; emp uuid;
begin
 foreach v in array array['minsk','mytishchi','khimki','pushkino'] loop
  for i in 1..4 loop
   emp:=gen_random_uuid();
   insert into auth.users(id,email) values(emp,emp::text||'@example.invalid');
   insert into public.academy_profiles(id,full_name,restaurant_id,department,position,training_level,role,status,venue_director)
   values(emp,'Course check',v,case when i=4 then 'Руководитель' else 'Зал' end,
    (array['Хостес','Старшая хостес','Администратор зала','Управляющий'])[i],'trainee',case when i<3 then 'employee' else 'manager' end,'active',i=4);
   perform set_config('academy.host_'||v||i,emp::text,true);
  end loop;
 end loop;
end $setup$;
set local role authenticated;
do $smoke$
declare v text; i int; pre text; course jsonb; cid text; tid text; lesson jsonb; job text; ids text[];
 answer_key jsonb; attempt jsonb; supplied jsonb; score jsonb; mistakes jsonb; target int; total int; threshold int; checks int; emp text; tasks int;
begin
 foreach v in array array['minsk','mytishchi','khimki','pushkino'] loop
  pre:=case when v='minsk' then 'rvb--' else '' end;
  for i in 1..2 loop
   emp:=current_setting('academy.host_'||v||i);
   perform set_config('request.jwt.claim.sub',emp,true);
   job:=(array['Хостес','Старшая хостес'])[i];
   select array_agg(id) into ids from public.academy_content_catalog('course',null) where id like '%hostess-%';
   total:=0;tasks:=0;checks:=0;
   foreach cid in array array['welcome-90','guru-43403','adaptation',pre||'hostess-standards',pre||'hostess-booking',pre||'hostess-menu',pre||'hostess-safety',case when v='minsk' then 'rvb-hostess-practice' else 'hostess-practice' end,pre||'hostess-lead'] loop
    if cid like '%hostess-lead' and i=1 then
     if cid=any(ids) then raise exception 'Lead course visible to trainee %',v;end if;
     continue;
    end if;
    select payload into course from public.academy_content_catalog('course',null) where id=cid;
    if course is null or (course ? 'audiencePositions' and not course->'audiencePositions' ? job)
     or coalesce(jsonb_array_length(course->'lessons'),0)=0 then raise exception 'Audience mismatch % % role %',v,cid,i;end if;
    for lesson in select value from jsonb_array_elements(course->'lessons') loop
     lesson:=public.academy_lesson_content(cid,lesson->>'id');
     if lesson is null or coalesce(jsonb_array_length(lesson->'blocks'),0)=0 then raise exception 'Lesson unavailable %',cid;end if;
     if cid like '%hostess-%' then total:=total+1;end if;
    end loop;
    if cid not like '%hostess-%' then continue;end if;
    for tid,threshold in select id,(payload->>'passCount')::int from public.academy_content_catalog('test',null) where course_id=cid loop
     answer_key:=current_setting('academy.host_keys')::jsonb->tid;
     if cid like '%hostess-practice' then
      tasks:=tasks+1;
      attempt:=public.academy_start_test(tid);
      score:=public.academy_submit_test((attempt->>'attempt_id')::uuid,jsonb_build_object(attempt#>>'{questions,0,id}','Учебный ответ'));
      if score->>'needs_review' is distinct from 'true' then raise exception 'Manual check missing %',tid;end if;
      perform set_config('request.jwt.claim.sub',current_setting('academy.host_'||v||3),true);
      perform public.academy_review_attempt((attempt->>'attempt_id')::uuid,1,'Зачтено');
      perform set_config('request.jwt.claim.sub',emp,true);
      continue;
     end if;
     checks:=checks+1;
     foreach target in array array[threshold-1,threshold] loop

     attempt:=public.academy_start_test(tid);
     select jsonb_object_agg(x->>'id',case when j<=target then answer_key->(x->>'id')
      else jsonb_build_array(((answer_key->(x->>'id')->>0)::int+1)%3) end)
      into supplied from jsonb_array_elements(attempt->'questions') with ordinality as z(x,j);
     score:=public.academy_submit_test((attempt->>'attempt_id')::uuid,supplied);
     mistakes:=public.academy_test_mistakes((attempt->>'attempt_id')::uuid);
     if (score->>'score')::int is distinct from target or (score->>'passed')::boolean is distinct from (target>=threshold)
      or jsonb_array_length(mistakes) is distinct from jsonb_array_length(attempt->'questions')-target
      or exists(select from jsonb_array_elements(mistakes) m where m->>'explanation' is null or m->>'lesson_id' is null
       or m->'correct' is distinct from answer_key->(attempt->'questions'->((m->>'index')::int)->>'id'))
      then raise exception 'Grading check failed % role % at %',tid,i,target;end if;

     end loop;
    end loop;
   end loop;
   if total<>31+5*i or checks<>4+i or tasks<>8 or cardinality(ids)<>4+i then raise exception 'Path % role % lessons % quizzes % tasks % courses %',v,i,total,checks,tasks,ids;end if;
  end loop;
 end loop;
end $smoke$;
reset role;
do $admission$
declare v text; i int; emp uuid; job text; g jsonb; decision uuid; t text; got boolean;
begin
 foreach v in array array['minsk','mytishchi','khimki','pushkino'] loop
  for i in 1..2 loop
   emp:=current_setting('academy.host_'||v||i)::uuid;
   job:=(array['Хостес','Старшая хостес'])[i];
   g:=academy_private.general_training_status(emp,v,'Зал',job);
   if (select count(*) from jsonb_array_elements(g->'tests') x where x->>'course_id' like '%hostess-%' and x->>'passed'='true')<>12+i
    or exists(select from jsonb_array_elements(g->'courses') x where x->>'id' in ('guru-50012','rvb-waiter-bar-menu','rvb-waiter-kitchen-menu','guru-50011'))
    then raise exception 'Required tests mismatch % %: %',v,i,(select string_agg(x->>'id',',') from jsonb_array_elements(g->'tests') x);end if;
   perform set_config('request.jwt.claim.sub',current_setting('academy.host_'||v||3),true);
   got:=false;
   begin
    perform public.academy_hostess_signoff(emp,null,'assess',v,job,'Проверка');
   exception when raise_exception then got:=true;
   end;
   if not got then raise exception 'Premature admission';end if;
   insert into public.academy_progress(user_id,course_id,lesson_id)
    select emp,c.id,l->>'id' from public.academy_content c cross join lateral jsonb_array_elements(c.payload->'lessons') l
    where c.id in (select x->>'id' from jsonb_array_elements(g->'courses') x);
   for t in select x->>'id' from jsonb_array_elements(g->'tests') x where x->>'passed'='false' loop
    insert into public.academy_attempts(user_id,test_id,submitted_at,score,total,passed,snapshot)
    select emp,t,now(),1,1,true,payload from public.academy_content where id=t;
   end loop;
   perform public.academy_hostess_signoff(emp,null,'assess',v,job,'Практика пройдена');
   select id into strict decision from academy_private.hostess_signoff where employee=emp and stage='pending';
   if exists(select from public.academy_profiles where id=emp and training_level='certified') then raise exception 'Missing director stage';end if;
   perform set_config('request.jwt.claim.sub',current_setting('academy.host_'||v||4),true);
   perform public.academy_hostess_signoff(emp,decision,'approve',v,job,'');
   if not exists(select from public.academy_profiles where id=emp and training_level='certified') then raise exception 'Admission failed %',v;end if;
  end loop;
 end loop;
end $admission$;
rollback to savepoint hostess_check;
notify pgrst,'reload schema';
commit;
