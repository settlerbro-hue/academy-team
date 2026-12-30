-- Allow a network bar lead to be appointed without moving the profile to a venue.
-- Actual access still requires explicit per-venue assignment by an administrator.
\set VERBOSITY terse
begin;
set local lock_timeout='6s';
set local statement_timeout='30s';
create or replace function academy_private.bm_candidate(a public.academy_profiles)
returns boolean language sql stable set search_path='' as $f$
 select coalesce(a.status='active' and not a.operations_director and not a.venue_director and
   ((a.department='Бар' and a.position='Бар-менеджер' and a.role in ('manager','admin'))
    or (a.department='Руководитель' and a.role='manager' and a.restaurant_id='network' and a.position='Управляющая компания')),false)
$f$;
revoke all on function academy_private.bm_candidate(public.academy_profiles) from public,anon,authenticated;
create or replace function academy_private.bm_scope(a public.academy_profiles,v text)
returns text language sql stable security definer set search_path='' as $scope$
 select case when a.status='active' then case
 when a.operations_director and a.role='manager' then 'ops'
 when academy_private.venue_scope(a,v) then 'director'
 when academy_private.bm_candidate(a) and exists(select from academy_private.bm_jury j where j.venue=v and j.reviewer=a.id) then 'brand'
 end end
$scope$;
-- Use the same rule for displaying and saving a reviewer. Keep all other RPC checks.
do $patch$
declare
 src text:=pg_get_functiondef('public.academy_bm(text,uuid,jsonb)'::regprocedure);
 prev text:=$old$status='active' and department='Бар' and position='Бар-менеджер' and role in ('manager','admin') and not operations_director and not venue_director$old$;
 replacement text:='academy_private.bm_candidate(academy_profiles)';
begin
 if array_length(string_to_array(src,prev),1)=3 then
  execute replace(src,prev,replacement);
 elsif array_length(string_to_array(src,replacement),1) is distinct from 3 then
  raise exception 'Unexpected reviewer criteria, migration stopped';
 end if;
end $patch$;
-- Test assignment and revocation without retaining changes or logging names.
savepoint review_checks;
do $test$
declare lead public.academy_profiles; owner_id uuid; v text; catalog jsonb;
begin
 select * into strict lead from public.academy_profiles p where p.department='Руководитель' and academy_private.bm_candidate(p) order by p.id limit 1;
 select id into strict owner_id from public.academy_profiles where role='admin' and status='active' limit 1;
 perform set_config('request.jwt.claim.sub',owner_id::text,true);
 catalog:=public.academy_bm('list');
 if not exists(select from jsonb_array_elements(catalog->'choices') c where c->>'id'=lead.id::text) then raise exception 'Missing reviewer';end if;
 foreach v in array array['minsk','pushkino','khimki','mytishchi'] loop
  perform public.academy_bm('assign',null,jsonb_build_object('venue',v,'reviewer',lead.id));
  if academy_private.bm_scope(lead,v) is distinct from 'brand' then raise exception 'Wrong scope';end if;
  perform public.academy_bm('assign',null,jsonb_build_object('venue',v,'reviewer',''));
  if academy_private.bm_scope(lead,v) is not null then raise exception 'Scope after unassignment';end if;
  raise notice 'QA % reviewer choice and scope OK',v;
 end loop;
end $test$;
rollback to savepoint review_checks;
commit;
