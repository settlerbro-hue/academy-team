const fs=require('fs'),vm=require('vm'),assert=require('node:assert/strict'),path=require('path');
const source=fs.readFileSync(path.join(__dirname,'../secure-dist/portal.js'),'utf8');
const ctx={s:{profile:{role:'manager',operations_director:true,department:'Руководитель',position:'Операционный директор'},tab:'courses',courseAudience:'mine'},menuSectionOf:d=>d.payload.menuSection};vm.createContext(ctx);
for(const name of ['globalManager','roleName','coursePosition','canEdit'])vm.runInContext(source.split('\n').find(x=>x.startsWith('function '+name+'(')),ctx);
assert(ctx.globalManager());assert.equal(ctx.roleName(ctx.s.profile),'Операционный директор');assert.equal(ctx.coursePosition(),'');
for(const restaurant_id of ['minsk','pushkino','khimki','mytishchi']){
  assert(ctx.canEdit({kind:'menu',restaurant_id,department:'Бар',payload:{menuSection:'bar'}}));
  for(const kind of ['course','lesson','test','material'])assert(!ctx.canEdit({kind,restaurant_id,department:'Бар',payload:{}}));
}
ctx.s.profile={role:'admin',status:'active'};
assert(!ctx.canEdit({kind:'course',payload:{}}),'The owner also publishes courses outside the site');
assert(ctx.canEdit({kind:'menu',payload:{menuSection:'kitchen'}}));
ctx.s.profile={role:'employee',position:'Операционный директор',operations_director:false};assert(!ctx.globalManager());assert(!ctx.canEdit({kind:'material',restaurant_id:'minsk',department:'Бар'}));
ctx.s.profile={role:'manager',restaurant_id:'mytishchi',department:'Бар'};assert(!ctx.canEdit({kind:'material',restaurant_id:'minsk',department:'Кухня'}));
assert(!source.includes('data-operations-user'));
assert(!source.includes("rpc('academy_set_operations_director'"));
assert(source.includes('!p.operations_director&&p.id!==s.profile.id'));
console.log('PASS: Kucher operations access still covers all venues, job title alone grants no access, ordinary manager restrictions remain, no operations appointment controls.');

// An operations director has no home venue; default filters must show the full network.
Object.assign(ctx,{audiencePositions:d=>d.payload.audiencePositions,audienceLevels:d=>d.payload.audienceLevels});
for(const name of ['canUseCourseFilters','canPreviewOtherPrograms','courseLevel','courseForPosition','courseForLevel','courseForRestaurant'])vm.runInContext(source.split('\n').find(x=>x.startsWith('function '+name+'(')),ctx);
ctx.s.session={user:{id:'operations-fixture'}};ctx.s.profile={role:'manager',operations_director:true,restaurant_id:null,department:'Руководитель',position:'Операционный директор',training_level:'trainee'};
ctx.s.tab='courses';ctx.s.courseVenue='';ctx.s.courseAudience='mine';ctx.s.courseLevel='';
assert(ctx.canUseCourseFilters());assert.equal(ctx.coursePosition(),'');assert.equal(ctx.courseLevel(),'');
const training=[];for(const venue of ['minsk','pushkino','khimki','mytishchi'])for(const position of ['Бармен','Официант'])for(const level of ['trainee','certified'])training.push({id:venue+position+level,restaurant_id:venue,payload:{requiredRestaurantIds:[venue],audiencePositions:[position],audienceLevels:[level]}});
const visible=()=>training.filter(d=>ctx.courseForRestaurant(d)&&ctx.courseForPosition(d)&&ctx.courseForLevel(d));
assert.equal(visible().length,16,'All venues, jobs and levels are shown initially');
ctx.s.courseAudience='all';assert.equal(visible().length,16);
for(const venue of ['minsk','pushkino','khimki','mytishchi']){ctx.s.courseVenue=venue;assert.equal(visible().length,4);ctx.s.courseAudience='Официант';assert.equal(visible().length,2);ctx.s.courseLevel='certified';assert.equal(visible().length,1);ctx.s.courseAudience='all';ctx.s.courseLevel='';}
ctx.s.courseVenue='';ctx.s.courseLevel='trainee';assert.equal(visible().length,8);ctx.s.courseLevel='all';assert.equal(visible().length,16);
ctx.s.profile={role:'employee',operations_director:false,restaurant_id:'pushkino',position:'Бармен',training_level:'trainee'};ctx.s.courseAudience='mine';ctx.s.courseLevel='';assert(ctx.canUseCourseFilters());assert(!ctx.canPreviewOtherPrograms());assert(!ctx.courseForRestaurant(training.find(d=>d.restaurant_id==='minsk')));
ctx.s.profile={role:'manager',operations_director:false,restaurant_id:'pushkino',position:'Операционный директор'};assert(ctx.canUseCourseFilters());assert(!ctx.canPreviewOtherPrograms(),'The job title alone does not enable unrestricted previews');
ctx.s.session.user.id='68a8567e-625e-41bc-bb37-6744d729c3d4';assert(ctx.canUseCourseFilters()&&ctx.canPreviewOtherPrograms(),'The owner retains filters and previews');
console.log('PASS: operations filters cover four venues, two jobs and both training levels; owner access and ordinary employee restrictions remain intact.');
