-- Publish a common onboarding course and make training content read-only on the site.
begin;
set local lock_timeout = '10s';
set local statement_timeout = '120s';
select pg_advisory_xact_lock(hashtext('academy-shared-welcome-v1'));

do $welcome$
declare
  common public.academy_content;
  regional public.academy_content;
  quiz public.academy_content;
  regional_quiz public.academy_content;
  lessons jsonb;
  gallery jsonb;
  lesson_credits jsonb;
  course_keys jsonb;
  regional_keys jsonb;
  source_lesson_ids text[];
  regional_lesson_ids text[];
  media_ids uuid[];
  answer_questions jsonb;
  canonical_title constant text := 'Знакомство с командой';
  audience_fields constant text[] := array[
    'brand','trainingBrand','trainingSourceId','restaurantIds','requiredRestaurantIds',
    'audiencePositions','audienceLevels','audiencePriorities','venueAudiencePriorities','dueAt'
  ];
begin
  perform id from public.academy_content
  where id in ('welcome-90','rvb--welcome-90','104460','rvb--104460') order by id for update;
  select * into strict common from public.academy_content where id='welcome-90' and kind='course';
  if common.payload->>'sharedWelcomeVersion'='1' then return; end if;
  select * into strict regional from public.academy_content where id='rvb--welcome-90' and kind='course';
  select * into strict quiz from public.academy_content where id='104460' and kind='test' and course_id=common.id;
  select * into strict regional_quiz from public.academy_content
    where id='rvb--104460' and kind='test' and course_id=regional.id;
  select keys into strict course_keys from academy_private.test_keys where test_id=quiz.id;
  select keys into strict regional_keys from academy_private.test_keys where test_id=regional_quiz.id;
  if not (common.published and regional.published and quiz.published and regional_quiz.published)
     or quiz.payload->'questions' is distinct from regional_quiz.payload->'questions'
     or quiz.payload->'passCount' is distinct from regional_quiz.payload->'passCount'
     or quiz.payload->'timeLimitSeconds' is distinct from regional_quiz.payload->'timeLimitSeconds'
     or course_keys is distinct from regional_keys then
    raise exception 'Welcome courses or their quizzes changed since review';
  end if;

  select array_agg(value->>'id' order by n) into source_lesson_ids
  from jsonb_array_elements(common.payload->'lessons') with ordinality as item(value,n);
  select array_agg(value->>'id' order by n) into regional_lesson_ids
  from jsonb_array_elements(regional.payload->'lessons') with ordinality as item(value,n);
  if source_lesson_ids is distinct from array['122072','122073','122074','121198','122076','122077','122078','123016']
     or regional_lesson_ids is distinct from source_lesson_ids
     or (common.payload->'lessons')-7 is distinct from (regional.payload->'lessons')-7 then
    raise exception 'Welcome lesson content changed since review';
  end if;

  select array_agg(substr(b.value->>'src',14)::uuid order by b.n) into media_ids
  from jsonb_array_elements(regional.payload->'lessons'->7->'blocks') with ordinality b(value,n)
  where b.value->>'type'='image' and b.value->>'src' like 'course-media:%';
  if cardinality(media_ids) is distinct from 14
     or (select count(*) from public.academy_course_media
         where id=any(media_ids) and course_id in (common.id,regional.id) and status='ready') <> 14 then
    raise exception 'The Minsk leadership gallery is incomplete';
  end if;

  insert into academy_private.audit_log(action,target,details)
  values ('shared_welcome_before',common.id,jsonb_build_object(
    'courses',jsonb_build_array(to_jsonb(common),to_jsonb(regional)),
    'quizzes',jsonb_build_array(to_jsonb(quiz),to_jsonb(regional_quiz)),
    'media',(select jsonb_agg(jsonb_build_object('id',id,'course_id',course_id))
             from public.academy_course_media where id=any(media_ids))
  ));

  -- Keep original lesson identifiers and credit completions under the former Minsk course.
  select jsonb_object_agg(id,jsonb_build_array(jsonb_build_array(id)))
  into lesson_credits from unnest(source_lesson_ids) as l(id);
  -- The slide assets are referenced by the common course and served by the existing media policy.
  update public.academy_course_media set course_id=common.id
  where id=any(media_ids) and course_id<>common.id;

  select jsonb_agg(b.value||jsonb_build_object('id','welcome-rvb-leadership-'||b.n) order by b.n)
  into gallery
  from jsonb_array_elements(regional.payload->'lessons'->7->'blocks') with ordinality b(value,n)
  where b.value->>'type'='image';

  -- Put both leadership galleries in the same eighth lesson and update local examples.
  with edited as (
    select l.n,l.value as lesson,
      (select jsonb_agg(case
        when b.value->>'type'='hero' then
          b.value||jsonb_build_object('label',canonical_title)
        when b.value->>'id'='course-122072-2' then
          jsonb_set(b.value,'{html}',to_jsonb(
            replace(replace(replace(b.value->>'html',
              'Привет, новобранец в мире 90-х!','Привет! Добро пожаловать в команду РВБ и МХП.'),
              'Здесь, в «Девяностые», мы делаем именно это.','МХП и РВБ объединяют музыка, гостеприимство и работа в команде.'),
              'Наша сеть баров создана','Наши заведения созданы')))
        when b.value->>'id'='course-122073-3' then
          jsonb_set(b.value,'{html}',to_jsonb(replace(b.value->>'html',
            'Мы — не просто бар. Мы — формат «4 в 1»:',
            'Один из форматов, с которым знакомит курс, — «4 в 1»:')))
        when b.value->>'id'='course-122073-5' then
          jsonb_set(b.value,'{items}',(
            select jsonb_agg(to_jsonb(replace(item,'Беспроигрышные хиты кухни по единой цене 390 ₽',
              'Хиты кухни из актуального меню своего заведения')) order by n)
            from jsonb_array_elements_text(b.value->'items') with ordinality x(item,n)))
        when b.value->>'id'='course-122076-5' then
          jsonb_set(b.value,'{html}',to_jsonb(
            '<p>Приходи на смену в чистой, аккуратной одежде и обуви. Комплект формы и требования к внешнему виду зависят от должности. Перед первой сменой уточни их у менеджера или наставника своего заведения.</p>'::text))
        when b.value->>'id'='course-122077-3' then
          jsonb_set(b.value,'{html}',to_jsonb(replace(b.value->>'html',
            'Удобная чистая одежда в стиле smart casual','Чистая рабочая форма по правилам своего заведения')))
        when b.value->>'id'='course-122077-5' then
          jsonb_set(b.value,'{html}',to_jsonb(replace(b.value->>'html',
            'Знакомство с командой и дегустация хитов меню (все позиции по 390₽ 🌭🍹)',
            'Знакомство с командой и актуальным меню своего заведения, дегустация по плану наставника 🌭🍹')))
        when b.value->>'id'='course-122078-2' then
          jsonb_set(b.value,'{html}',to_jsonb(replace(b.value->>'html',
            'Ты только что загрузил в себя всю прошивку «Девяностые»','Ты закончил вводный курс команды РВБ и МХП')))
        when b.value->>'id'='course-122078-4' then
          jsonb_set(b.value,'{html}',to_jsonb(
            replace(replace(b.value->>'html',
              'Ждём тебя на точке в Химках, Мытищах или Пушкино','Ждём тебя в твоём заведении'),
              'Команда «Девяностые».','Команда РВБ и МХП.')))
        else b.value end order by b.n)
       from jsonb_array_elements(l.value->'blocks') with ordinality b(value,n)) as blocks
    from jsonb_array_elements(common.payload->'lessons') with ordinality l(value,n)
  )
  select jsonb_agg(
    case when n=8 then (lesson-array['text','images'])||jsonb_build_object('blocks',
      jsonb_build_array(blocks->0,jsonb_build_object('id','welcome-mhp-leadership','type','heading','text','МХП','level',2))
      ||(blocks-0)||jsonb_build_array(jsonb_build_object('id','welcome-rvb-leadership','type','heading','text','РВБ, Минск','level',2))
      ||gallery)
    else (lesson-'text')||jsonb_build_object('blocks',blocks) end order by n)
  into lessons from edited;

  select jsonb_agg(case value->>'id'
    when '104460-1' then jsonb_set(value,'{text}',to_jsonb('Какие детали оформления приводятся в уроке как пример атмосферы «Девяностых»?'::text))
    when '104460-2' then jsonb_set(value,'{text}',to_jsonb('Что входит в формат «4 в 1», с которым знакомит урок о концепции?'::text))
    else value end order by n)
  into answer_questions from jsonb_array_elements(quiz.payload->'questions') with ordinality as q(value,n);

  -- One update lets the curriculum trigger see the published course and test together.
  update public.academy_content c
  set title=case c.id when common.id then canonical_title when quiz.id then canonical_title||' — проверка знаний' else c.title end,
      restaurant_id=case when c.id in (common.id,quiz.id) then null else c.restaurant_id end,
      department=case when c.id in (common.id,quiz.id) then null else c.department end,
      published=c.id in (common.id,quiz.id),
      payload=case c.id
        when common.id then (c.payload-audience_fields)||jsonb_build_object(
          'brand','common','title',canonical_title,'shortTitle',canonical_title,'coverLabel',canonical_title,
          'description','Общий вводный курс для всех заведений РВБ и МХП.',
          'priority','start','lessons',lessons,'sharedWelcomeVersion',1,'routeAliases',jsonb_build_array(regional.id),
          'legacyLessonCourseId',regional.id,'legacyLessonCredits',lesson_credits,
          'testIds',jsonb_build_array(quiz.id),'completionTestIds',jsonb_build_array(quiz.id),'questions',answer_questions)
        when quiz.id then (c.payload-audience_fields)||jsonb_build_object(
          'brand','common','title',canonical_title||' — проверка знаний','questions',answer_questions,
          'mergedFromIds',jsonb_build_array(regional_quiz.id),
          'completionCredits',jsonb_build_array(jsonb_build_array(regional_quiz.id)),
          'legacyTestTitles',jsonb_build_object(regional_quiz.id,regional_quiz.title))
        when regional.id then c.payload||jsonb_build_object('mergedIntoId',common.id)
        else c.payload||jsonb_build_object('mergedIntoId',quiz.id) end,
      updated_at=now()
  where c.id in (common.id,regional.id,quiz.id,regional_quiz.id);
end $welcome$;

-- Staff can still submit tests, review answers and edit menu cards. Publication from
-- approved source documents uses the database release path, outside browser roles.
revoke execute on function
  public.academy_save_content(jsonb,jsonb),
  public.academy_save_content_with_notice(jsonb,jsonb,boolean,text),
  public.academy_course_editor(text),
  public.academy_save_course_editor(jsonb,timestamptz,timestamptz,boolean,boolean,text),
  public.academy_reserve_course_media(text,text,text,bigint),
  public.academy_finish_course_media(uuid),
  public.academy_reserve_material_file(text,text,text,bigint),
  public.academy_finish_material_file(uuid),
  public.academy_archive_material_file(uuid,boolean)
from public, anon, authenticated;

drop policy if exists course_media_objects_insert on storage.objects;
drop policy if exists academy_materials_insert on storage.objects;

create or replace function academy_private.guard_website_learning_edits()
returns trigger language plpgsql set search_path='' as $guard$
begin
  if auth.role() in ('authenticated','anon') and (
    (tg_op <> 'INSERT' and old.kind <> 'menu') or (tg_op <> 'DELETE' and new.kind <> 'menu')
  ) then
    raise exception 'Учебные материалы обновляются через документы Академии.' using errcode='42501';
  end if;
  if tg_op='DELETE' then return old; end if;
  return new;
end $guard$;
revoke all on function academy_private.guard_website_learning_edits() from public, anon, authenticated;
create or replace trigger academy_website_learning_read_only
before insert or update or delete on public.academy_content
for each row execute function academy_private.guard_website_learning_edits();

do $check$
declare
  employee record;
  previous_subject text := current_setting('request.jwt.claim.sub',true);
begin
  if not exists(
    select 1 from public.academy_content c join public.academy_content q on q.course_id=c.id
    where c.id='welcome-90' and q.id='104460' and c.published and q.published
      and c.restaurant_id is null and c.department is null and q.restaurant_id is null and q.department is null
      and not (c.payload ?| array['trainingBrand','requiredRestaurantIds','audiencePositions','audienceLevels'])
      and not (q.payload ?| array['trainingBrand','requiredRestaurantIds','audiencePositions','audienceLevels'])
      and jsonb_array_length(c.payload->'lessons')=8 and c.payload->'routeAliases' ? 'rvb--welcome-90'
      and jsonb_array_length(c.payload->'lessons'->7->'blocks')=28
      and c.payload->>'legacyLessonCourseId'='rvb--welcome-90'
      and q.payload->'completionCredits' @> '[["rvb--104460"]]'::jsonb
  ) or exists(select 1 from public.academy_content where id in ('rvb--welcome-90','rvb--104460') and published) then
    raise exception 'Shared welcome verification failed';
  end if;
  if has_function_privilege('authenticated','public.academy_save_course_editor(jsonb,timestamptz,timestamptz,boolean,boolean,text)','EXECUTE')
    or has_function_privilege('authenticated','public.academy_save_content_with_notice(jsonb,jsonb,boolean,text)','EXECUTE')
    or not has_function_privilege('authenticated','public.academy_save_menu_with_notice(jsonb,boolean,text)','EXECUTE') then
    raise exception 'Learning editor or menu permissions are incorrect';
  end if;
  for employee in
    select distinct on (restaurant_id,department,position,role) id
    from public.academy_profiles where status='active'
    order by restaurant_id,department,position,role,id
  loop
    perform set_config('request.jwt.claim.sub',employee.id::text,true);
    if not academy_private.can_read_content('welcome-90') or not academy_private.can_read_content('104460') then
      raise exception 'The shared course or quiz is restricted for an active profile';
    end if;
    if not academy_private.can_read_course_media('6cfa3371-041c-4fd2-ab0f-030ec974dadb')
       or not academy_private.can_read_course_media('a35042a3-692a-41f1-baf7-ab8b80f052a7') then
      raise exception 'A leadership gallery is restricted for an active profile';
    end if;
  end loop;
  perform set_config('request.jwt.claim.sub',coalesce(previous_subject,''),true);
end $check$;

notify pgrst,'reload schema';
commit;
