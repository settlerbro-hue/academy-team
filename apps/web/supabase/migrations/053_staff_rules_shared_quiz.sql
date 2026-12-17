-- Revise the shared quiz with scenarios applicable to both brands.
begin;
set local lock_timeout = '10s';
set local statement_timeout = '120s';
select pg_advisory_xact_lock(hashtext('academy-shared-staff-rules-v1'));
\set staff_rules_quiz ''
\getenv staff_rules_quiz STAFF_RULES_QUIZ
select set_config('academy.staff_rules_quiz', :'staff_rules_quiz', true) is not null as quiz_loaded;
\unset staff_rules_quiz

do $publish$
declare
  course public.academy_content;
  quiz public.academy_content;
  release_data jsonb;
  next_questions jsonb;
  next_keys jsonb;
  previous_keys jsonb;
  item jsonb;
  expected_old_ids constant text[] := array['94440-v2-2','94440-v2-6','94440-v2-7','94440-v2-8'];
  expected_new_ids constant text[] := array['94440-v3-2','94440-v3-6','94440-v3-7','94440-v3-8'];
begin
  select * into strict course from public.academy_content
  where id='guru-43403' and kind='course' for update;
  select * into strict quiz from public.academy_content
  where id='94440' and course_id=course.id and kind='test' for update;
  if not (course.published and quiz.published)
     or course.payload->'lessons'->3->>'id' is distinct from 'staff-rules-high-load'
     or quiz.restaurant_id is not null or quiz.department is not null
     or quiz.payload ?| array['trainingBrand','requiredRestaurantIds','audiencePositions','audienceLevels'] then
    raise exception 'The quiz and its fourth lesson must be shared before revising the questions';
  end if;
  if quiz.payload->>'staffRulesSharedQuizRevision'='3' then return; end if;
  if (select array_agg(value->>'id' order by n)
      from jsonb_array_elements(quiz.payload->'questions') with ordinality q(value,n))
     is distinct from (select array_agg('94440-v2-'||i order by i) from generate_series(1,8) i) then
    raise exception 'The existing test questions changed since review';
  end if;

  release_data := nullif(current_setting('academy.staff_rules_quiz',true),'')::jsonb;
  if jsonb_array_length(release_data) is distinct from 4
     or (select array_agg(value->>'oldId' order by n)
         from jsonb_array_elements(release_data) with ordinality q(value,n)) is distinct from expected_old_ids
     or (select array_agg(value->'question'->>'id' order by n)
         from jsonb_array_elements(release_data) with ordinality q(value,n)) is distinct from expected_new_ids then
    raise exception 'The approved quiz revisions do not match the reviewed questions';
  end if;
  select keys into strict previous_keys from academy_private.test_keys where test_id=quiz.id for update;
  if previous_keys ?| expected_new_ids then
    raise exception 'Updated question IDs are already in use';
  end if;
  for item in select value from jsonb_array_elements(release_data) q(value) loop
    if item->'answer' is distinct from previous_keys->(item->>'oldId')
       or jsonb_typeof(item->'question'->'options') is distinct from 'array'
       or exists(select 1 from jsonb_array_elements_text(item->'answer') a(idx)
          where a.idx::int<0 or a.idx::int>=jsonb_array_length(item->'question'->'options'))
       or not exists(select 1 from jsonb_array_elements(course.payload->'lessons') l(value)
          where l.value->>'id'=item->>'lesson') then
      raise exception 'A revised question has an invalid key or lesson';
    end if;
  end loop;

  select jsonb_agg(coalesce(n.value->'question',q.value) order by q.n)
  into next_questions
  from jsonb_array_elements(quiz.payload->'questions') with ordinality q(value,n)
  left join jsonb_array_elements(release_data) n(value) on n.value->>'oldId'=q.value->>'id';
  select jsonb_object_agg(value->'question'->>'id',value->'answer') into next_keys
  from jsonb_array_elements(release_data) q(value);

  insert into academy_private.audit_log(action,target,details)
  values ('staff_rules_common_quiz_before',quiz.id,jsonb_build_object('payload',quiz.payload));
  update public.academy_content
  set payload=jsonb_set(payload,'{questions}',next_questions)||jsonb_build_object('staffRulesSharedQuizRevision',3),
      updated_at=now()
  where id=quiz.id;
  update academy_private.test_keys set keys=previous_keys||next_keys where test_id=quiz.id;
  insert into academy_private.test_review_notes(test_id,question_id,question_text_hash,explanation,lesson_id)
  select quiz.id,value->'question'->>'id',md5(value->'question'->>'text'),value->>'explanation',value->>'lesson'
  from jsonb_array_elements(release_data) q(value);
end $publish$;

do $verify$
declare
  employee record;
  previous_subject text := current_setting('request.jwt.claim.sub',true);
begin
  if not exists(
    select 1 from public.academy_content t join academy_private.test_keys k on k.test_id=t.id
    where t.id='94440' and t.course_id='guru-43403' and t.kind='test' and t.published
      and t.restaurant_id is null and t.department is null
      and t.payload->>'staffRulesSharedQuizRevision'='3'
      and case when t.payload->>'staffRulesServiceQuizVersion'='1' then
        jsonb_array_length(t.payload->'questions')=14 and t.payload->>'passCount'='14' and t.payload->>'timeLimitSeconds'='420'
      else jsonb_array_length(t.payload->'questions')=8 and t.payload->>'passCount'='8' and t.payload->>'timeLimitSeconds'='240' end
      and t.payload->'questions'->1->>'id'='94440-v3-2'
      and not exists(select 1 from jsonb_array_elements(t.payload->'questions') q(value)
        where not k.keys ? (q.value->>'id') or q.value->>'text' ilike '%стол в iiko указан для охраны%')
  ) or exists(select 1 from public.academy_content where id='rvb--94440' and published) then
    raise exception 'The revised shared quiz failed verification';
  end if;
  for employee in
    select distinct on (restaurant_id,department,position,role,venue_director,operations_director) id
    from public.academy_profiles where status='active'
    order by restaurant_id,department,position,role,venue_director,operations_director,id
  loop
    perform set_config('request.jwt.claim.sub',employee.id::text,true);
    if not academy_private.can_read_content('94440') then
      raise exception 'The shared quiz is inaccessible for an active profile';
    end if;
  end loop;
  perform set_config('request.jwt.claim.sub',coalesce(previous_subject,''),true);
end $verify$;
commit;
