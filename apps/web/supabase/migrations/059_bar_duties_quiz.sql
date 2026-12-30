begin;
set local lock_timeout = '10s';
set local statement_timeout = '90s';
select pg_advisory_xact_lock(hashtext('academy-bar-duties-v1'));
\set release ''
\getenv release BAR_DUTIES_QUIZ
select set_config('academy.bar_duties_quiz', :'release', true) is not null as loaded;
\unset release

do $publish$
declare
  course public.academy_content;
  data jsonb := nullif(current_setting('academy.bar_duties_quiz', true), '')::jsonb;
  quiz_id constant text := 'bar-duties-final';
  lesson_id constant text := 'bar-duties-instruction';
  lesson_step constant jsonb := '[{"type":"lesson","id":"bar-duties-instruction"}]';
  steps constant jsonb := lesson_step || '[{"type":"test","id":"bar-duties-final"}]'::jsonb;
  quiz jsonb;
  question jsonb;
  number int := 0;
begin
  select * into strict course from public.academy_content where id='bar-duties' for update;
  if course.kind <> 'course' or not course.published or course.restaurant_id is not null
     or course.department is distinct from 'Бар' or course.payload->>'brand' is distinct from 'common'
     or course.payload->>'barDutiesRevision' is distinct from '1'
     or course.payload#>>'{lessons,0,id}' is distinct from lesson_id
     or jsonb_array_length(course.payload->'lessons') is distinct from 1 then
    raise exception 'Unexpected shared bartender duties course';
  end if;

  if jsonb_array_length(data->'questions') is distinct from 10
     or (select count(*) from jsonb_object_keys(data->'keys')) <> 10
     or (select count(*) from jsonb_object_keys(data->'notes')) <> 10 then
    raise exception 'Missing bartender duties quiz data';
  end if;
  for question in select value from jsonb_array_elements(data->'questions') loop
    number := number + 1;
    if question->>'id' is distinct from 'bar-duties-' || number
       or question->>'type' is distinct from 'single'
       or question - array['type','id','text','options'] <> '{}'::jsonb
       or nullif(btrim(question->>'text'),'') is null
       or jsonb_array_length(question->'options') is distinct from 4
       or (select count(distinct value) from jsonb_array_elements_text(question->'options') where btrim(value)<>'') <> 4
       or not coalesce(data->'keys'->(question->>'id') in ('[0]'::jsonb,'[1]'::jsonb,'[2]'::jsonb,'[3]'::jsonb),false)
       or nullif(btrim(data->'notes'->>(question->>'id')),'') is null then
      raise exception 'Invalid bartender duties question %', number;
    end if;
  end loop;

  quiz := jsonb_build_object(
    'id',quiz_id,'title',course.title,'brand','common','priority',course.payload->'priority',
    'audiencePositions',course.payload->'audiencePositions','audienceLevels',course.payload->'audienceLevels',
    'departments',course.payload->'departments','passCount',8,'timeLimitSeconds',0,'questions',data->'questions'
  );
  if not exists (select from public.academy_content where id=quiz_id) then
    if course.payload->'sequence' is distinct from lesson_step or course.payload->'testIds' is distinct from '[]'::jsonb
       or exists (select from public.academy_content where course_id=course.id and kind='test') then
      raise exception 'Course assessments changed since review';
    end if;
    insert into public.academy_content(id,kind,title,course_id,department,payload,published)
      values (quiz_id,'test',course.title,course.id,course.department,quiz,true);
    insert into academy_private.test_keys(test_id,keys) values (quiz_id,data->'keys');
    insert into academy_private.test_review_notes(test_id,question_id,question_text_hash,explanation,lesson_id)
      select quiz_id,q->>'id',md5(q->>'text'),data->'notes'->>(q->>'id'),lesson_id
      from jsonb_array_elements(data->'questions') q;
    update public.academy_content set
      payload=payload||jsonb_build_object('sequence',steps,'testIds',jsonb_build_array(quiz_id)), updated_at=now()
      where id=course.id;
    insert into academy_private.audit_log(action,target,details)
      values ('publish_bar_duties_quiz',quiz_id,jsonb_build_object('previousSequence',course.payload->'sequence','previousTestIds',course.payload->'testIds'));
  end if;

  if not exists (
    select from public.academy_content c
    join public.academy_content t on t.course_id=c.id
    join academy_private.test_keys k on k.test_id=t.id
    where c.id=course.id and c.payload->'sequence'=steps and c.payload->'testIds'=jsonb_build_array(quiz_id)
      and t.id=quiz_id and t.kind='test' and t.published and t.restaurant_id is null and t.department=c.department
      and t.payload=quiz and k.keys=data->'keys'
  ) then raise exception 'Published assessment or course sequence differs from the release'; end if;
end $publish$;

-- Exercise the employee APIs with temporary profiles and discard the entire check.
savepoint quiz_check;
do $profiles$
declare
  venue text;
  employee uuid;
begin
  foreach venue in array array['minsk','pushkino','khimki','mytishchi'] loop
    employee := gen_random_uuid();
    insert into auth.users(id,email) values(employee,employee::text||'@example.invalid');
    insert into public.academy_profiles(id,full_name,restaurant_id,department,position,training_level,role,status)
      values(employee,'Quiz check',venue,'Бар','Бармен','trainee','employee','active');
    perform set_config('academy.check_'||venue,employee::text,true);
  end loop;
end $profiles$;
set local role authenticated;
do $check$
declare
  venue text;
  data jsonb := current_setting('academy.bar_duties_quiz')::jsonb;
  attempt jsonb;
  target int;
  answers jsonb;
  result jsonb;
  mistakes jsonb;
begin
  foreach venue in array array['minsk','pushkino','khimki','mytishchi'] loop
    perform set_config('request.jwt.claim.sub',current_setting('academy.check_'||venue),true);
    if not exists(select from public.academy_content_catalog('course',null)
        where id='bar-duties' and payload#>>'{sequence,1,id}'='bar-duties-final')
       or not exists(select from public.academy_content_catalog('test',null)
        where id='bar-duties-final' and published and payload->>'questionCount'='10') then
      raise exception 'Missing lesson or test in %', venue;
    end if;
    foreach target in array array[0,7,8,10] loop
      attempt := public.academy_start_test('bar-duties-final');
      if attempt->'questions' is distinct from data->'questions' then
        raise exception 'Question mismatch in %',venue;
      end if;
      select jsonb_object_agg(q->>'id',case when n<=target then data->'keys'->(q->>'id')
        else jsonb_build_array(((data->'keys'->(q->>'id')->>0)::int+1)%4) end)
      into answers from jsonb_array_elements(data->'questions') with ordinality as x(q,n);
      result := public.academy_submit_test((attempt->>'attempt_id')::uuid,answers);
      mistakes := public.academy_test_mistakes((attempt->>'attempt_id')::uuid);
      if (result->>'score')::int is distinct from target or result->>'total' is distinct from '10'
         or (result->>'passed')::boolean is distinct from (target>=8)
         or jsonb_array_length(mistakes) is distinct from 10-target
         or exists (
           select from jsonb_array_elements(mistakes) m
           cross join lateral (select data->'questions'->((m->>'index')::int)->>'id' as qid) x
           where m->>'lesson_id' is distinct from 'bar-duties-instruction'
              or m->>'explanation' is distinct from data->'notes'->>qid
              or m->'correct' is distinct from data->'keys'->qid
              or m->'wrong' is distinct from answers->qid
         ) then raise exception 'Grading or review failed for % at % points',venue,target; end if;
    end loop;
  end loop;
end $check$;
rollback to savepoint quiz_check;
commit;
