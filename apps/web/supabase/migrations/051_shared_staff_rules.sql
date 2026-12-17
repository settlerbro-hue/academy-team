-- Publish the approved shared staff rules and revise their existing quiz.
begin;
set local lock_timeout = '10s';
set local statement_timeout = '120s';
select pg_advisory_xact_lock(hashtext('academy-shared-staff-rules-v1'));
\set staff_rules_release ''
\getenv staff_rules_release STAFF_RULES_RELEASE
select set_config('academy.staff_rules_release', :'staff_rules_release', true) is not null as release_loaded;
\unset staff_rules_release

do $publish$
declare
  common public.academy_content;
  regional public.academy_content;
  quiz public.academy_content;
  regional_quiz public.academy_content;
  legacy_keys jsonb;
  release_data jsonb;
  lesson_ids constant text[] := array['101496','101495','101616'];
  audience_fields constant text[] := array[
    'brand','trainingBrand','trainingSourceId','restaurantIds','requiredRestaurantIds',
    'positions','departments','audiencePositions','audienceLevels','audiencePriorities',
    'venueAudiencePriorities','venueNotes','dueAt','referenceCompletion'
  ];
  lesson_credits jsonb;
  course_sequence jsonb;
begin
  perform id from public.academy_content
  where id in ('guru-43403','rvb--guru-43403','94440','rvb--94440') order by id for update;
  select * into strict common from public.academy_content where id='guru-43403' and kind='course';
  select * into strict regional from public.academy_content where id='rvb--guru-43403' and kind='course';
  select * into strict quiz from public.academy_content where id='94440' and kind='test' and course_id=common.id;
  select * into strict regional_quiz from public.academy_content
  where id='rvb--94440' and kind='test' and course_id=regional.id;

  if common.payload->>'sharedStaffRulesVersion'='1' then return; end if;
  release_data := nullif(current_setting('academy.staff_rules_release',true),'')::jsonb;
  if release_data is null then raise exception 'Approved staff rules release data is missing'; end if;
  if not (common.published and regional.published and quiz.published and regional_quiz.published)
     or (select array_agg(value->>'id' order by n)
         from jsonb_array_elements(common.payload->'lessons') with ordinality as l(value,n)) is distinct from lesson_ids
     or (select array_agg(value->>'id' order by n)
         from jsonb_array_elements(regional.payload->'lessons') with ordinality as l(value,n)) is distinct from lesson_ids
     or exists(select 1 from public.academy_content c
       where c.kind='test' and c.published and c.course_id in (common.id,regional.id)
       and c.id not in (quiz.id,regional_quiz.id)) then
    raise exception 'Staff rules lessons, quizzes or their publication status changed since review';
  end if;
  select keys into strict legacy_keys from academy_private.test_keys where test_id=quiz.id for update;
  if exists(select 1 from jsonb_object_keys(release_data->'keys') as k(id) where legacy_keys ? k.id) then
    raise exception 'New quiz question IDs must be different from all legacy question IDs';
  end if;

  insert into academy_private.audit_log(action,target,details)
  values ('shared_staff_rules_before',common.id,jsonb_build_object(
    'courses',jsonb_build_array(to_jsonb(common),to_jsonb(regional)),
    'quizzes',jsonb_build_array(to_jsonb(quiz),to_jsonb(regional_quiz)),
    'quizKeys',legacy_keys
  ));

  select jsonb_object_agg(id,jsonb_build_array(jsonb_build_array(id)))
  into lesson_credits from unnest(lesson_ids) as l(id);
  select jsonb_agg(jsonb_build_object('id',id,'type','lesson') order by n)
    || jsonb_build_array(jsonb_build_object('id',quiz.id,'type','test'))
  into course_sequence from unnest(lesson_ids) with ordinality as l(id,n);

  -- Use one content update so curriculum status sees both records together.
  update public.academy_content c
  set title=case c.id when common.id then release_data->>'title'
                         when quiz.id then release_data->>'quizTitle' else c.title end,
      restaurant_id=case when c.id in (common.id,quiz.id) then null else c.restaurant_id end,
      department=case when c.id in (common.id,quiz.id) then null else c.department end,
      published=c.id in (common.id,quiz.id),
      payload=case c.id
        when common.id then (c.payload-audience_fields-array['outline','questions','completionLessonIds'])||jsonb_build_object(
          'brand','common','title',release_data->>'title','shortTitle',release_data->>'title','coverLabel',release_data->>'title',
          'description','Основные принципы работы, общение в чатах и правила поведения на смене.',
          'priority','start','lessons',release_data->'lessons','sequence',course_sequence,'sharedStaffRulesVersion',1,
          'routeAliases',jsonb_build_array(regional.id),'legacyLessonCourseId',regional.id,'legacyLessonCredits',lesson_credits,
          'testIds',jsonb_build_array(quiz.id),'completionTestIds',jsonb_build_array(quiz.id))
        when quiz.id then (c.payload-audience_fields)||jsonb_build_object(
          'brand','common','title',release_data->>'quizTitle','questions',release_data->'testPayload',
          'passCount',release_data->'passCount','timeLimitSeconds',release_data->'timeLimitSeconds',
          'mergedFromIds',jsonb_build_array(regional_quiz.id),
          'completionCredits',jsonb_build_array(jsonb_build_array(regional_quiz.id)),
          'legacyTestTitles',jsonb_build_object(regional_quiz.id,regional_quiz.title))
        when regional.id then c.payload||jsonb_build_object('mergedIntoId',common.id)
        else c.payload||jsonb_build_object('mergedIntoId',quiz.id) end,
      updated_at=now()
  where c.id in (common.id,regional.id,quiz.id,regional_quiz.id);

  -- Retain the old keys for a start that reads the old questions during deployment.
  -- Existing attempts also have their own immutable question and answer snapshots.
  update academy_private.test_keys set keys=legacy_keys||(release_data->'keys') where test_id=quiz.id;
  insert into academy_private.test_review_notes(test_id,question_id,question_text_hash,explanation,lesson_id)
  select quiz.id,q.value->>'id',md5(q.value->>'text'),n.value->>'explanation',n.value->>'lesson'
  from jsonb_array_elements(release_data->'testPayload') q(value)
  join jsonb_array_elements(release_data->'notes') n(value) on n.value->>'id'=q.value->>'id';
end $publish$;

do $verify$
declare
  employee record;
  q record;
  previous_subject text := current_setting('request.jwt.claim.sub',true);
begin
  if not exists(
    select 1 from public.academy_content c join public.academy_content t on t.course_id=c.id
    where c.id='guru-43403' and t.id='94440' and c.published and t.published
      and c.restaurant_id is null and c.department is null and t.restaurant_id is null and t.department is null
      and not (c.payload ?| array['trainingBrand','requiredRestaurantIds','audiencePositions','audienceLevels'])
      and not (t.payload ?| array['trainingBrand','requiredRestaurantIds','audiencePositions','audienceLevels'])
      and jsonb_array_length(c.payload->'lessons')>=3 and c.payload->'routeAliases' ? 'rvb--guru-43403'
      and c.payload->>'legacyLessonCourseId'='rvb--guru-43403'
      and t.payload->'completionCredits' @> '[["rvb--94440"]]'::jsonb
      and case when t.payload->>'staffRulesServiceQuizVersion'='1' then
        jsonb_array_length(t.payload->'questions')=14 and t.payload->>'passCount'='14' and t.payload->>'timeLimitSeconds'='420'
      else jsonb_array_length(t.payload->'questions')=8 and t.payload->>'passCount'='8' and t.payload->>'timeLimitSeconds'='240' end
      and (c.payload->'lessons')::text not ilike '%без выплаты%'
      and (c.payload->'lessons')::text not like '%https://%'
  ) or exists(select 1 from public.academy_content where id in ('rvb--guru-43403','rvb--94440') and published) then
    raise exception 'Shared staff rules publication did not pass validation';
  end if;
  for q in
    select item.value as question,k.keys->(item.value->>'id') as answers
    from public.academy_content t
    join academy_private.test_keys k on k.test_id=t.id
    cross join jsonb_array_elements(t.payload->'questions') item(value)
    where t.id='94440'
  loop
    if jsonb_typeof(q.answers) is distinct from 'array' or jsonb_array_length(q.answers)=0
       or (q.question->>'type'='single' and jsonb_array_length(q.answers)<>1)
       or exists(select 1 from jsonb_array_elements_text(q.answers) a(idx)
          where a.idx::int<0 or a.idx::int>=jsonb_array_length(q.question->'options'))
       or not exists(select 1 from academy_private.test_review_notes n
          where n.test_id='94440' and n.question_id=q.question->>'id'
          and n.question_text_hash=md5(q.question->>'text')
          and exists(select 1 from public.academy_content c
            cross join jsonb_array_elements(c.payload->'lessons') l(value)
            where c.id='guru-43403' and l.value->>'id'=n.lesson_id)) then
      raise exception 'Invalid answer key or missing lesson reference for staff rules quiz';
    end if;
  end loop;
  for employee in
    select distinct on (restaurant_id,department,position,role,venue_director,operations_director) id
    from public.academy_profiles where status='active'
    order by restaurant_id,department,position,role,venue_director,operations_director,id
  loop
    perform set_config('request.jwt.claim.sub',employee.id::text,true);
    if not academy_private.can_read_content('guru-43403') or not academy_private.can_read_content('94440')
       or not exists(select 1 from public.academy_content_catalog('course',null) where id='guru-43403' and published)
       or jsonb_array_length(public.academy_lesson_content('guru-43403','101616')->'blocks') is distinct from 44 then
      raise exception 'Shared staff rules or quiz are inaccessible for an active profile';
    end if;
  end loop;
  perform set_config('request.jwt.claim.sub',coalesce(previous_subject,''),true);
end $verify$;

commit;
