const fs=require('node:fs'),vm=require('node:vm'),assert=require('node:assert/strict');
const src=fs.readFileSync('secure-dist/portal.js','utf8');
const profile={id:'a',restaurant_id:'khimki',role:'manager',venue_director:true,position:'Управляющий',status:'active',training_level:'trainee'};
const s={profile,session:{user:{id:'a'}},tab:'courses',courseAudience:'mine',courseVenue:'',coursePriority:'',courseLevel:''};
let tries=0,oral=0,work=0,waits=0,route=0;
const ctx={s,routeReady:false,menuMarkRevision:0,setTimeout(cb){waits++;cb()},restoreRoute:async()=>{route++},mergeContentCatalog:r=>r,mergeMenuMarks:r=>r,
 client:{from(){const query={select:()=>query,eq:()=>query,maybeSingle:async()=>({data:profile}),then:res=>res({data:[]})};return query},
 rpc:async name=>{assert.equal(name,'academy_content_catalog');tries++;return tries===1?{error:{message:'TypeError: Load failed'}}:{data:[{id:'one'}]}}},
 loadOral:async()=>{oral++;if(oral<4)throw new TypeError('Load failed')},loadWorkChanges:async()=>{work++},notifications:{clear(){},load:async()=>{}},
 kind:()=>[],orderedCourses:x=>x,restaurants:{khimki:'Химки'},allPositions:()=>[],trainingLevels:{},priorities:{},options:()=>'',countLabel:()=>'',barFoundationsSection:()=>'',ninetyTrainingPath:()=>'MY_PATH',rvbWaiterPath:()=>'',rvbBarPath:()=>''};
vm.createContext(ctx);
vm.runInContext(src.slice(src.indexOf('let portalLoadPending='),src.indexOf('\n',src.indexOf('async function loadData(){'))),ctx);
for(const name of ['canUseCourseFilters','canPreviewOtherPrograms','courses'])vm.runInContext(src.split('\n').find(l=>l.startsWith('function '+name+'(')),ctx);
(async()=>{
 await ctx.load();
 assert.equal(tries,2);assert.equal(work,1);assert.equal(oral,3);assert.equal(waits,3);assert.equal(route,1);assert.equal(s.readFailure,'extras');assert.equal(s.content[0].id,'one');
 await ctx.portalExtras('a');assert(!s.readFailure);assert.equal(tries,2);
 let n=0;await assert.rejects(ctx.portalRead('a',()=>{n++;throw Error('Permission denied')}));assert.equal(n,1);
 ctx.client.rpc=async()=>({error:{message:'Failed to fetch'}});await ctx.load();assert.equal(s.readFailure,'required');assert.equal(s.content[0].id,'one');
 for(const role of ['employee','manager','admin']){
  profile.role=role;profile.venue_director=false;
  s.courseFiltersOpen=false;s.courseAudience='mine';
  const page=ctx.courses();assert(page.includes('id="training-filters"><summary>Фильтры'));assert(page.includes('MY_PATH'));
  for(const name of ['venue','audience','level','priority'])assert(page.includes('id="course-'+name+'"'));
  s.courseAudience='Бармен';s.courseFiltersOpen=true;const expanded=ctx.courses();
  assert(expanded.includes('id="training-filters" open'));assert(expanded.includes('Сбросить фильтры'));assert(!expanded.includes('MY_PATH'));
 }
 console.log('PASS: Khimki director read recovery, independent sections, no permission retries, collapsed training filters for all roles.');
})().catch(err=>{console.error(err);process.exit(1)});
