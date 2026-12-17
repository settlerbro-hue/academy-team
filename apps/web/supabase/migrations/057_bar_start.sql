begin;
set local lock_timeout = '10s';
set local statement_timeout = '120s';
select pg_advisory_xact_lock(hashtext('academy-bar-start-v1'));
\set release ''
\getenv release BAR_START_RELEASE
select set_config('academy.bar_start', :'release', true) is not null as loaded;
\unset release

do $publish$
declare
  data jsonb;
  c jsonb;
  t jsonb;
  q jsonb;
  k jsonb;
  employee record;
  certified_before uuid[] := array(select id from public.academy_profiles p where to_jsonb(p)->>'training_level'='certified');
  old_subject text := current_setting('request.jwt.claim.sub',true);
begin
  if not exists (select from public.academy_content where id='bar-start' and payload->>'barStartRevision'='1') then
    data := nullif(current_setting('academy.bar_start',true),'')::jsonb;
    c := data->'course';
    t := data->'quiz';
    if jsonb_array_length(c->'lessons') is distinct from 3
       or jsonb_array_length(t->'questions') is distinct from 10
       or t->>'passCount' is distinct from '10' or t->>'timeLimitSeconds' is distinct from '300'
       or c->'sequence' is distinct from (select jsonb_agg(jsonb_build_object('type','lesson','id',l->>'id') order by n)
           from jsonb_array_elements(c->'lessons') with ordinality as x(l,n)) || '[{"type":"test","id":"bar-start-final"}]'::jsonb
       or t ?| array['keys','answers'] then
      raise exception 'Missing or invalid bar-start release';
    end if;
    for q in select value from jsonb_array_elements(t->'questions') loop
      k := data->'keys'->(q->>'id');
      if q->>'type' is distinct from 'single' or q ?| array['answer','correct','keys']
         or jsonb_array_length(q->'options') is distinct from 3
         or jsonb_array_length(k) is distinct from 1 or (k->>0) not in ('0','1','2')
         or not exists(select from jsonb_array_elements(data->'notes') n
             join jsonb_array_elements(c->'lessons') l on l->>'id'=n->>'lesson'
             where n->>'id'=q->>'id' and n->>'explanation'<>'') then
        raise exception 'Invalid question or review note';
      end if;
    end loop;
    insert into public.academy_content(id,kind,title,course_id,department,payload,published,updated_at)
      values ('bar-start','course',c->>'title',null,'Бар',c||'{"barStartRevision":1}'::jsonb,true,now()),
             ('bar-start-final','test',t->>'title','bar-start','Бар',t,true,now());
    insert into academy_private.test_keys(test_id,keys) values ('bar-start-final',data->'keys');
    insert into academy_private.test_review_notes(test_id,question_id,question_text_hash,explanation,lesson_id)
      select 'bar-start-final',a->>'id',md5(a->>'text'),n->>'explanation',n->>'lesson'
      from jsonb_array_elements(t->'questions') a join jsonb_array_elements(data->'notes') n on a->>'id'=n->>'id';
    insert into academy_private.audit_log(action,target,details)
      values ('publish_bar_start','bar-start','{"lessons":3,"questions":10}'::jsonb);
  end if;
  if (select count(*) from academy_private.test_review_notes where test_id='bar-start-final')<>10
     or not exists(select from public.academy_content c1 join public.academy_content t1 on t1.course_id=c1.id
       join academy_private.test_keys a on a.test_id=t1.id
       where c1.id='bar-start' and t1.id='bar-start-final' and c1.published and t1.published
       and c1.department='Бар' and t1.department='Бар' and c1.restaurant_id is null and t1.restaurant_id is null
       and c1.payload->>'brand'='common' and t1.payload->>'brand'='common'
       and jsonb_array_length(c1.payload->'lessons')=3 and jsonb_array_length(t1.payload->'questions')=10)
  then raise exception 'Bar start verification failed'; end if;
  if exists(select from public.academy_profiles p where id=any(certified_before) and to_jsonb(p)->>'training_level' is distinct from 'certified') then raise exception 'Existing certification changed'; end if;
  for employee in
    select distinct on (restaurant_id,department,position,role,venue_director,operations_director) id
    from public.academy_profiles where status='active' and department='Бар' and position in ('Бармен','Барбэк','Старший бармен','Бар-менеджер')
    order by restaurant_id,department,position,role,venue_director,operations_director,id
  loop
    perform set_config('request.jwt.claim.sub',employee.id::text,true);
    if not exists(select from public.academy_content_catalog('course',null) where id='bar-start' and published)
      or not exists(select from public.academy_content_catalog('test',null) where id='bar-start-final' and published and payload->>'questionCount'='10')
      or exists(select from generate_series(1,3) i where coalesce(jsonb_array_length(public.academy_lesson_content('bar-start','bar-start-'||i)->'blocks'),0)=0)
    then raise exception 'Bar start access check failed'; end if;
  end loop;
  perform set_config('request.jwt.claim.sub',coalesce(old_subject,''),true);
end $publish$;
commit;
