begin;
set local lock_timeout = '10s';
set local statement_timeout = '90s';
select pg_advisory_xact_lock(hashtext('academy-bar-duties-v1'));

\set release ''
\getenv release BAR_DUTIES_RELEASE
select set_config('academy.bar_duties', :'release', true) is not null as loaded;
\unset release

do $publish$
declare
  course_doc jsonb;
  course_row public.academy_content;
  employee record;
  old_subject text := current_setting('request.jwt.claim.sub', true);
begin
  select * into course_row from public.academy_content where id = 'bar-duties' for update;
  if not found then
    course_doc := nullif(current_setting('academy.bar_duties', true), '')::jsonb;
    if course_doc->>'id' is distinct from 'bar-duties'
       or coalesce(length(trim(course_doc->>'title')), 0) = 0
       or course_doc->>'brand' is distinct from 'common'
       or course_doc->>'priority' is distinct from 'start'
       or course_doc->'departments' is distinct from '["Бар"]'::jsonb
       or course_doc->'audiencePositions' is distinct from '["Бармен","Старший бармен","Барбэк","Бар-менеджер"]'::jsonb
       or course_doc->'audienceLevels' is distinct from '["trainee","certified"]'::jsonb
       or jsonb_array_length(course_doc->'lessons') is distinct from 1
       or course_doc#>>'{lessons,0,id}' is distinct from 'bar-duties-instruction'
       or coalesce(jsonb_array_length(course_doc#>'{lessons,0,blocks}'), 0) < 3
       or course_doc->'sequence' is distinct from '[{"type":"lesson","id":"bar-duties-instruction"}]'::jsonb
       or course_doc->'testIds' is distinct from '[]'::jsonb
       or course_doc ?| array['requiredRestaurantIds', 'restaurantIds', 'trainingBrand', 'keys', 'answers']
    then
      raise exception 'Missing or invalid bar duties release';
    end if;

    insert into public.academy_content(id, kind, title, restaurant_id, department, payload, published, updated_at)
    values ('bar-duties', 'course', course_doc->>'title', null, 'Бар',
            course_doc || '{"barDutiesRevision":1}'::jsonb, true, now())
    returning * into course_row;

    insert into academy_private.audit_log(action, target, details)
    values ('publish_bar_duties', 'bar-duties', '{"lessons":1}'::jsonb);
  end if;

  if course_row.kind is distinct from 'course' or course_row.restaurant_id is not null
     or course_row.department is distinct from 'Бар' or course_row.published is not true
     or course_row.payload->>'brand' is distinct from 'common'
     or course_row.payload->>'barDutiesRevision' is distinct from '1'
  then
    raise exception 'Bar duties publication does not match the shared course';
  end if;

  for employee in
    select distinct on (restaurant_id, position, role, training_level, venue_director, operations_director) id
    from public.academy_profiles
    where status = 'active' and department = 'Бар'
      and restaurant_id in ('minsk','pushkino','khimki','mytishchi')
      and position in ('Бармен','Барбэк','Старший бармен','Бар-менеджер')
    order by restaurant_id, position, role, training_level, venue_director, operations_director, id
  loop
    perform set_config('request.jwt.claim.sub', employee.id::text, true);
    if not exists (
      select from public.academy_content_catalog('course', null) where id = 'bar-duties' and published
    ) or coalesce(jsonb_array_length(public.academy_lesson_content('bar-duties', 'bar-duties-instruction')->'blocks'), 0) = 0 then
      raise exception 'Bar duties access check failed';
    end if;
  end loop;
  perform set_config('request.jwt.claim.sub', coalesce(old_subject, ''), true);
end $publish$;
commit;
