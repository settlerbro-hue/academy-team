\set VERBOSITY terse
begin;
set local lock_timeout='10s';
set local statement_timeout='180s';
select pg_advisory_xact_lock(hashtext('academy-hookah-061'));
create temp table hookah_file(raw text) on commit drop;
\copy hookah_file from 'hookah-release.txt'
do $publish$
declare
 data jsonb:=(select convert_from(decode(raw,'base64'),'UTF8')::jsonb from hookah_file);
 item jsonb; c jsonb; t jsonb; q jsonb; k jsonb; n jsonb; cid text; tid text; v text; region text;
 prior uuid[]:=array(select id from public.academy_profiles where training_level='certified');
begin
 if jsonb_array_length(data) is distinct from 4 or
 (select count(distinct x#>>'{course,id}') from jsonb_array_elements(data) x where x#>>'{course,id}' in
 ('hookah-station','hookah-service','rvb--hookah-station','rvb--hookah-service'))<>4
 then raise exception 'Missing hookah release';end if;
 for item in select value from jsonb_array_elements(data) loop
  c:=item->'course';t:=item->'test';cid:=c->>'id';tid:=cid||'-final';
  v:=case when cid like 'rvb--%' then 'minsk' end;
  region:=case when v='minsk' then 'rvb' else '90' end;
  if t->>'id' is distinct from tid or c->'testIds' is distinct from jsonb_build_array(tid)
   or c->>'trainingSourceId' is distinct from replace(cid,'rvb--','')
   or c->>'trainingBrand' is distinct from region or t->>'trainingBrand' is distinct from region
   or c->'requiredRestaurantIds' is distinct from (case when v='minsk' then '["minsk"]' else '["mytishchi","khimki","pushkino"]' end)::jsonb
   or c->'requiredRestaurantIds' is distinct from t->'requiredRestaurantIds'
   or c->'audiencePositions' is distinct from '["Кальянный мастер","Старший кальянный мастер"]'::jsonb
   or c->'audiencePositions' is distinct from t->'audiencePositions'
   or jsonb_array_length(c->'lessons') is distinct from 5 or jsonb_array_length(t->'questions') is distinct from 10
   or t->>'passCount' is distinct from '8' or t ?| array['answers','keys','notes']
   or (v='minsk' and (item::text like '%₽%' or c::text not like '%Минск%'))
   or (v is null and item::text like '%BYN%')
   or c->'sequence' is distinct from (select jsonb_agg(jsonb_build_object('type','lesson','id',x->>'id') order by i)
     from jsonb_array_elements(c->'lessons') with ordinality as z(x,i))||jsonb_build_array(jsonb_build_object('type','test','id',tid))
  then raise exception 'Course validation failed %',cid;end if;
  for q in select value from jsonb_array_elements(t->'questions') loop
   k:=item->'keys'->(q->>'id');n:=item->'notes'->(q->>'id');
   if q->>'type' is distinct from 'single' or q-array['id','type','text','options']<>'{}'::jsonb
    or k is null or k not in ('[0]'::jsonb,'[1]'::jsonb,'[2]'::jsonb)
    or (select count(distinct opt) from jsonb_array_elements_text(q->'options') opt where btrim(opt)<>'')<>3
    or nullif(n->>'explanation','') is null or not exists(select from jsonb_array_elements(c->'lessons') l where l->>'id'=n->>'lesson')
   then raise exception 'Question validation failed %',tid;end if;
  end loop;
  if not exists(select from public.academy_content where id in (cid,tid)) then
   insert into public.academy_content(id,kind,title,course_id,department,restaurant_id,payload,published)
   values(cid,'course',c->>'title',null,'Кальян',v,c,true),(tid,'test',t->>'title',cid,'Кальян',v,t,true);
   insert into academy_private.test_keys(test_id,keys) values(tid,item->'keys');
   insert into academy_private.test_review_notes(test_id,question_id,question_text_hash,explanation,lesson_id)
    select tid,x->>'id',md5(x->>'text'),item->'notes'->(x->>'id')->>'explanation',item->'notes'->(x->>'id')->>'lesson'
    from jsonb_array_elements(t->'questions') x;
   insert into academy_private.audit_log(action,target,details) values('hookah_path_061',cid,jsonb_build_object('test',tid,'brand',region));
  end if;
  if not exists(select from public.academy_content a join public.academy_content b on b.course_id=a.id
    join academy_private.test_keys tk on tk.test_id=b.id where a.id=cid and b.id=tid and a.published and b.published
    and a.department='Кальян' and b.department='Кальян' and a.restaurant_id is not distinct from v and b.restaurant_id is not distinct from v
    and a.payload=c and b.payload=t and tk.keys=item->'keys')
   or (select count(*) from academy_private.test_review_notes where test_id=tid)<>10
  then raise exception 'Unexpected existing content %',cid;end if;
 end loop;
 if exists(select from public.academy_profiles where id=any(prior) and training_level is distinct from 'certified')
 then raise exception 'Training levels changed';end if;
 perform set_config('academy.hookah_keys',(select jsonb_object_agg(x#>>'{test,id}',x->'keys') from jsonb_array_elements(data) x)::text,true);
end $publish$;

-- No smoke-test account, progress, answer, mark or score survives this savepoint.
savepoint hookah_check;
do $setup$
declare v text; i int; emp uuid;
begin
 foreach v in array array['minsk','mytishchi','khimki','pushkino'] loop
  for i in 1..3 loop
   emp:=gen_random_uuid();
   insert into auth.users(id,email) values(emp,emp::text||'@example.invalid');
   insert into public.academy_profiles(id,full_name,restaurant_id,department,position,training_level,role,status)
   values(emp,'Course check',v,case when i=3 then 'Зал' else 'Кальян' end,
    (array['Кальянный мастер','Старший кальянный мастер','Официант'])[i],'trainee','employee','active');
   perform set_config('academy.hookah_'||v||i,emp::text,true);
  end loop;
 end loop;
end $setup$;
set local role authenticated;
do $smoke$
declare v text; i int; pre text; course jsonb; cid text; tid text; lesson jsonb; job text; ids text[];
 answer_key jsonb; attempt jsonb; supplied jsonb; score jsonb; mistakes jsonb; target int; total int;
begin
 foreach v in array array['minsk','mytishchi','khimki','pushkino'] loop
  pre:=case when v='minsk' then 'rvb--' else '' end;
  for i in 1..3 loop
   perform set_config('request.jwt.claim.sub',current_setting('academy.hookah_'||v||i),true);
   select array_agg(id) into ids from public.academy_content_catalog(null,null)
    where id in ('hookah-station','hookah-service','rvb--hookah-station','rvb--hookah-service',
     'hookah-station-final','hookah-service-final','rvb--hookah-station-final','rvb--hookah-service-final');
   if i=3 then
    if coalesce(cardinality(ids),0)<>0 then raise exception 'Wrong department in %',v;end if;
    continue;
   end if;
   job:=(array['Кальянный мастер','Старший кальянный мастер'])[i];
   if cardinality(ids) is distinct from 4 or not ids @> array[pre||'hookah-station',pre||'hookah-service',pre||'hookah-station-final',pre||'hookah-service-final']
    then raise exception 'Course visibility % role %',v,i;end if;
   total:=0;
   foreach cid in array array['welcome-90','guru-43403','adaptation',pre||'hookah-station',pre||'hookah-service'] loop
    select payload into strict course from public.academy_content_catalog('course',null) where id=cid;
    if (course ? 'audiencePositions' and not course->'audiencePositions' ? job)
     or coalesce(jsonb_array_length(course->'lessons'),0)=0 then raise exception 'Audience mismatch % role %',cid,i;end if;
    for lesson in select value from jsonb_array_elements(course->'lessons') loop
     lesson:=public.academy_lesson_content(cid,lesson->>'id');
     if lesson is null or coalesce(jsonb_array_length(lesson->'blocks'),0)=0 then raise exception 'Lesson unavailable %',cid;end if;
     if cid like '%hookah-%' then total:=total+1;end if;
    end loop;
    if cid not like '%hookah-%' then continue;end if;
    tid:=cid||'-final';
    answer_key:=current_setting('academy.hookah_keys')::jsonb->tid;
    foreach target in array array[7,8,10] loop
     attempt:=public.academy_start_test(tid);
     select jsonb_object_agg(x->>'id',case when j<=target then answer_key->(x->>'id')
      else jsonb_build_array(((answer_key->(x->>'id')->>0)::int+1)%3) end)
      into supplied from jsonb_array_elements(attempt->'questions') with ordinality as z(x,j);
     score:=public.academy_submit_test((attempt->>'attempt_id')::uuid,supplied);
     mistakes:=public.academy_test_mistakes((attempt->>'attempt_id')::uuid);
     if (score->>'score')::int is distinct from target or (score->>'passed')::boolean is distinct from (target>=8)
      or jsonb_array_length(mistakes) is distinct from 10-target
      or exists(select from jsonb_array_elements(mistakes) m where m->>'explanation' is null or m->>'lesson_id' is null
       or m->'correct' is distinct from answer_key->(attempt->'questions'->((m->>'index')::int)->>'id'))
      then raise exception 'Grading check failed % role % at %',tid,i,target;end if;
    end loop;
   end loop;
   if total<>10 then raise exception 'Unexpected number of lessons % role %',v,i;end if;
  end loop;
 end loop;
end $smoke$;
rollback to savepoint hookah_check;
commit;
