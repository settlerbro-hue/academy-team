-- Add questions about the published service standard to the shared final test.
begin;
set local lock_timeout = '10s';
set local statement_timeout = '120s';
select pg_advisory_xact_lock(hashtext('academy-shared-staff-rules-v1'));
\set service_questions ''
\getenv service_questions STAFF_RULES_SERVICE_QUIZ
select set_config('academy.staff_rules_service_quiz', :'service_questions', true) is not null as quiz_loaded;
\unset service_questions

do $publish$
declare
  course public.academy_content;
  quiz public.academy_content;
  incoming jsonb;
  question jsonb;
  answers jsonb;
  previous_keys jsonb;
  new_ids constant text[] := array[
    '94440-service-9','94440-service-10','94440-service-11',
    '94440-service-12','94440-service-13','94440-service-14'
  ];
begin
  select * into strict course from public.academy_content
  where id='guru-43403' and kind='course' for update;
  select * into strict quiz from public.academy_content
  where id='94440' and course_id=course.id and kind='test' for update;
  if not (course.published and quiz.published)
     or course.payload->>'staffRulesServiceVersion' is distinct from '1'
     or course.payload->'lessons'->3->>'id' is distinct from 'staff-rules-high-load'
     or quiz.payload->>'staffRulesSharedQuizRevision' is distinct from '3'
     or quiz.restaurant_id is not null or quiz.department is not null then
    raise exception 'The shared service lesson and quiz must be published before adding questions';
  end if;
  if quiz.payload->>'staffRulesServiceQuizVersion'='1' then return; end if;
  if jsonb_array_length(quiz.payload->'questions') is distinct from 8
     or quiz.payload->>'passCount' is distinct from '8'
     or quiz.payload->>'timeLimitSeconds' is distinct from '240' then
    raise exception 'The earlier quiz settings changed since review';
  end if;

  incoming := nullif(current_setting('academy.staff_rules_service_quiz',true),'')::jsonb;
  if (select array_agg(value->>'id' order by n)
      from jsonb_array_elements(incoming->'questions') with ordinality q(value,n)) is distinct from new_ids
     or incoming->>'passCount' is distinct from '14'
     or incoming->>'timeLimitSeconds' is distinct from '420'
     or jsonb_array_length(incoming->'notes') is distinct from 6 then
    raise exception 'The approved service quiz questions are missing or changed';
  end if;
  select keys into strict previous_keys from academy_private.test_keys where test_id=quiz.id for update;
  if previous_keys ?| new_ids
     or (select array_agg(id order by id) from jsonb_object_keys(incoming->'keys') k(id))
        is distinct from (select array_agg(id order by id) from unnest(new_ids) n(id)) then
    raise exception 'Service question IDs or answer mappings are invalid';
  end if;

  for question in select value from jsonb_array_elements(incoming->'questions') q(value) loop
    answers := incoming->'keys'->(question->>'id');
    if jsonb_typeof(answers) is distinct from 'array' or jsonb_array_length(answers)=0
       or jsonb_typeof(question->'options') is distinct from 'array'
       or coalesce(question->>'type','') not in ('single','multiple')
       or (question->>'type'='single' and jsonb_array_length(answers)<>1)
       or exists(select 1 from jsonb_array_elements_text(answers) a(idx)
          where a.idx::int<0 or a.idx::int>=jsonb_array_length(question->'options'))
       or not exists(select 1 from jsonb_array_elements(incoming->'notes') n(value)
          where n.value->>'id'=question->>'id'
          and n.value->>'lesson'='staff-rules-high-load' and n.value->>'explanation'<>'') then
      raise exception 'A service quiz question has an invalid answer key or lesson reference';
    end if;
  end loop;

  insert into academy_private.audit_log(action,target,details)
  values ('staff_rules_service_quiz_before',quiz.id,jsonb_build_object('payload',quiz.payload));
  update public.academy_content
  set payload=payload||jsonb_build_object(
        'questions',(payload->'questions')||(incoming->'questions'),
        'passCount',incoming->'passCount','timeLimitSeconds',incoming->'timeLimitSeconds',
        'staffRulesServiceQuizVersion',1),
      updated_at=now()
  where id=quiz.id;
  update academy_private.test_keys set keys=previous_keys||(incoming->'keys') where test_id=quiz.id;
  insert into academy_private.test_review_notes(test_id,question_id,question_text_hash,explanation,lesson_id)
  select quiz.id,q.value->>'id',md5(q.value->>'text'),n.value->>'explanation',n.value->>'lesson'
  from jsonb_array_elements(incoming->'questions') q(value)
  join jsonb_array_elements(incoming->'notes') n(value) on n.value->>'id'=q.value->>'id';
end $publish$;

do $verify$
declare
  employee record;
  previous_subject text := current_setting('request.jwt.claim.sub',true);
begin
  if not exists(
    select 1 from public.academy_content c
    join public.academy_content t on t.course_id=c.id
    join academy_private.test_keys k on k.test_id=t.id
    where c.id='guru-43403' and t.id='94440' and c.published and t.published
      and t.restaurant_id is null and t.department is null
      and not (t.payload ?| array['trainingBrand','requiredRestaurantIds','audiencePositions','audienceLevels'])
      and t.payload->>'staffRulesServiceQuizVersion'='1'
      and jsonb_array_length(t.payload->'questions')=14
      and t.payload->>'passCount'='14' and t.payload->>'timeLimitSeconds'='420'
      and t.payload->'completionCredits' @> '[["rvb--94440"]]'::jsonb
      and t.payload->'questions'->8->>'id'='94440-service-9'
      and t.payload->'questions'->13->>'id'='94440-service-14'
      and not exists(select 1 from jsonb_array_elements(t.payload->'questions') q(value)
        where not k.keys ? (q.value->>'id'))
      and c.payload->'sequence'->4 @> '{"type":"test","id":"94440"}'::jsonb
  ) then raise exception 'The service quiz could not be verified'; end if;

  for employee in
    select distinct on (restaurant_id,department,position,role,venue_director,operations_director) id
    from public.academy_profiles where status='active'
    order by restaurant_id,department,position,role,venue_director,operations_director,id
  loop
    perform set_config('request.jwt.claim.sub',employee.id::text,true);
    if not academy_private.can_read_content('94440')
       or not exists(select 1 from public.academy_content_catalog('test',null)
          where id='94440' and published and payload->>'questionCount'='14') then
      raise exception 'The expanded service quiz is inaccessible for an active profile';
    end if;
  end loop;
  perform set_config('request.jwt.claim.sub',coalesce(previous_subject,''),true);
end $verify$;
commit;
