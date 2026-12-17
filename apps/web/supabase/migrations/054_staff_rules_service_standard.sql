-- Expand the existing fourth staff rules lesson without changing its ID or the quiz.
begin;
set local lock_timeout = '10s';
set local statement_timeout = '120s';
select pg_advisory_xact_lock(hashtext('academy-shared-staff-rules-v1'));
\set staff_rules_service ''
\getenv staff_rules_service STAFF_RULES_SERVICE
select set_config('academy.staff_rules_service', :'staff_rules_service', true) is not null as lesson_loaded;
\unset staff_rules_service

do $publish$
declare
  course public.academy_content;
  existing_lesson jsonb;
  incoming_lesson jsonb;
begin
  select * into strict course from public.academy_content
  where id='guru-43403' and kind='course' for update;
  if not course.published or course.payload->>'sharedStaffRulesVersion' is distinct from '1' then
    raise exception 'The shared staff rules course is unavailable';
  end if;
  existing_lesson := course.payload->'lessons'->3;
  if existing_lesson->>'id' is distinct from 'staff-rules-high-load' then
    raise exception 'The fourth staff rules lesson changed since review';
  end if;
  if course.payload->>'staffRulesServiceVersion'='1' then return; end if;
  if existing_lesson->>'title' is distinct from 'Правила при высокой загрузке'
     or jsonb_array_length(existing_lesson->'blocks') is distinct from 14 then
    raise exception 'The previous version of the fourth staff rules lesson changed';
  end if;

  incoming_lesson := nullif(current_setting('academy.staff_rules_service',true),'')::jsonb;
  if incoming_lesson->>'id' is distinct from existing_lesson->>'id'
     or incoming_lesson->>'title' is distinct from 'Единый стандарт сервиса'
     or jsonb_array_length(incoming_lesson->'blocks') is distinct from 77
     or incoming_lesson::text like '%https://%' then
    raise exception 'The approved service standard lesson is missing or invalid';
  end if;

  insert into academy_private.audit_log(action,target,details)
  values ('staff_rules_service_standard_before',course.id,jsonb_build_object('lesson',existing_lesson));
  update public.academy_content
  set payload=jsonb_set(payload,'{lessons,3}',incoming_lesson)||jsonb_build_object('staffRulesServiceVersion',1),
      updated_at=now()
  where id=course.id;
end $publish$;

do $verify$
declare
  employee record;
  headings text[];
  lesson jsonb;
  previous_subject text := current_setting('request.jwt.claim.sub',true);
begin
  select c.payload->'lessons'->3 into strict lesson
  from public.academy_content c
  join public.academy_content q on q.course_id=c.id
  where c.id='guru-43403' and q.id='94440' and c.published and q.published
    and c.restaurant_id is null and c.department is null
    and c.payload->'sequence'->3 @> '{"type":"lesson","id":"staff-rules-high-load"}'::jsonb
    and c.payload->'sequence'->4 @> '{"type":"test","id":"94440"}'::jsonb
    and c.payload->>'staffRulesServiceVersion'='1'
    and c.payload->'completionTestIds' ? '94440';
  select array_agg(value->>'text' order by n) into headings
  from jsonb_array_elements(lesson->'blocks') with ordinality b(value,n)
  where value->>'type'='heading' and value->>'level'='2';
  if lesson->>'title' is distinct from 'Единый стандарт сервиса'
     or headings is distinct from array[
      'Скрипты общения с гостями','Обработка жалоб','Правила возвратов денег за услугу',
      'Первое впечатление','Стандарты скорости обслуживания','Правила при высокой загрузке'
     ] or lesson::text like '%https://%' then
    raise exception 'The fourth lesson lacks a reviewed section or contains deferred links';
  end if;

  for employee in
    select distinct on (restaurant_id,department,position,role,venue_director,operations_director) id
    from public.academy_profiles where status='active'
    order by restaurant_id,department,position,role,venue_director,operations_director,id
  loop
    perform set_config('request.jwt.claim.sub',employee.id::text,true);
    if not academy_private.can_read_content('guru-43403') or not academy_private.can_read_content('94440')
       or public.academy_lesson_content('guru-43403','staff-rules-high-load') is distinct from lesson then
      raise exception 'The complete service standard lesson is inaccessible for an active profile';
    end if;
  end loop;
  perform set_config('request.jwt.claim.sub',coalesce(previous_subject,''),true);
end $verify$;
commit;
