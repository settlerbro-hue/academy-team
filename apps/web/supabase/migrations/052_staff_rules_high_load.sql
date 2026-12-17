-- Append the approved high-load lesson to the shared staff rules course.
begin;
set local lock_timeout = '10s';
set local statement_timeout = '120s';
select pg_advisory_xact_lock(hashtext('academy-shared-staff-rules-v1'));
\set staff_rules_lesson ''
\getenv staff_rules_lesson STAFF_RULES_LESSON
select set_config('academy.staff_rules_lesson', :'staff_rules_lesson', true) is not null as lesson_loaded;
\unset staff_rules_lesson

do $publish$
declare
  course public.academy_content;
  lesson jsonb;
  old_sequence constant jsonb :=
    '[{"type":"lesson","id":"101496"},{"type":"lesson","id":"101495"},{"type":"lesson","id":"101616"},{"type":"test","id":"94440"}]';
begin
  select * into strict course from public.academy_content where id='guru-43403' and kind='course' for update;
  if not course.published or course.payload->>'sharedStaffRulesVersion' is distinct from '1' then
    raise exception 'The shared staff rules course must be published before adding the high-load lesson';
  end if;
  if exists(select 1 from jsonb_array_elements(course.payload->'lessons') l(value)
            where l.value->>'id'='staff-rules-high-load') then
    return;
  end if;
  if jsonb_array_length(course.payload->'lessons') is distinct from 3
     or course.payload->'sequence' is distinct from old_sequence
     or not exists(select 1 from public.academy_content
                   where id='94440' and course_id=course.id and kind='test' and published) then
    raise exception 'The staff rules course order changed since review';
  end if;

  lesson := nullif(current_setting('academy.staff_rules_lesson',true),'')::jsonb;
  if lesson->>'id' is distinct from 'staff-rules-high-load'
     or lesson->>'title' is distinct from 'Правила при высокой загрузке'
     or jsonb_array_length(lesson->'blocks') is distinct from 14
     or lesson::text like '%https://%' then
    raise exception 'The approved high-load lesson is missing or invalid';
  end if;

  insert into academy_private.audit_log(action,target,details)
  values ('staff_rules_high_load_before',course.id,jsonb_build_object(
    'lessons',course.payload->'lessons','sequence',course.payload->'sequence'
  ));
  update public.academy_content
  set payload=jsonb_set(
      jsonb_set(payload,'{lessons}',(payload->'lessons')||jsonb_build_array(lesson)),
      '{sequence}',jsonb_insert(payload->'sequence','{3}','{"type":"lesson","id":"staff-rules-high-load"}')),
      updated_at=now()
  where id=course.id;
end $publish$;

do $verify$
declare
  employee record;
  previous_subject text := current_setting('request.jwt.claim.sub',true);
begin
  if not exists(
    select 1 from public.academy_content c
    join public.academy_content q on q.course_id=c.id
    where c.id='guru-43403' and q.id='94440' and c.published and q.published
      and c.restaurant_id is null and c.department is null
      and c.payload->'lessons'->3->>'id'='staff-rules-high-load'
      and c.payload->'sequence'->3 @> '{"type":"lesson","id":"staff-rules-high-load"}'::jsonb
      and exists(select 1 from jsonb_array_elements(c.payload->'sequence') with ordinality as s(value,n)
                 where s.n>4 and s.value @> '{"type":"test","id":"94440"}'::jsonb)
      and c.payload->'completionTestIds' ? '94440'
      and (not (c.payload ? 'completionLessonIds') or c.payload->'completionLessonIds' ? 'staff-rules-high-load')
  ) then raise exception 'The fourth lesson or its position before the test could not be verified'; end if;

  for employee in
    select distinct on (restaurant_id,department,position,role,venue_director,operations_director) id
    from public.academy_profiles where status='active'
    order by restaurant_id,department,position,role,venue_director,operations_director,id
  loop
    perform set_config('request.jwt.claim.sub',employee.id::text,true);
    if not academy_private.can_read_content('guru-43403') or not academy_private.can_read_content('94440')
       or jsonb_array_length(public.academy_lesson_content('guru-43403','staff-rules-high-load')->'blocks') is distinct from 14 then
      raise exception 'The high-load lesson or final test is inaccessible for an active profile';
    end if;
  end loop;
  perform set_config('request.jwt.claim.sub',coalesce(previous_subject,''),true);
end $verify$;
commit;
