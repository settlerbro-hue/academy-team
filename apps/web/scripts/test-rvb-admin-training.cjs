const fs=require('node:fs'),vm=require('node:vm'),assert=require('node:assert/strict');
const src=fs.readFileSync('secure-dist/portal.js','utf8').split(/\r?\n/);
const steps=["welcome-90","guru-43403","adaptation","floor-duties","guru-42932","guru-25811","floor-control","floor-booking","floor-cash","floor-conflict","floor-kitchen","floor-bar","floor-safety","floor-kpi","floor-practice","floor-exam"];
const job='Администратор зала',ru=['pushkino','khimki','mytishchi'],s={tab:'courses',content:[],courseAudience:'mine',attempts:[],progress:[]};
const ctx={s,esc:String,priorityValue:d=>d.payload.priority,globalManager:()=>false};vm.createContext(ctx);
for(const prefix of ['const departments=','const payload=','const floorItems=','const floorSkills='])vm.runInContext(src.find(l=>l.startsWith(prefix)),ctx);
for(const fn of ['coursePosition','courseLevel','courseAssignedPayload','trainingRouteId','courseForRestaurant','courseForPosition','audiencePositions','courseCoverLabel','trainingCourseStatus','courseLessonDone','courseTestPassed','ninetyPathContext','ninetyPathSteps','ninetyPathStatus','ninetyTrainingPath','courseSteps','floorMember','displayPosition','options','coursePriorityValue'])vm.runInContext(src.find(l=>l.startsWith('function '+fn+'(')),ctx);
vm.runInContext(src.join('\n').match(/function floorEditor\(m\)\{[\s\S]*?\n\}/)[0],ctx);
for(const [i,name] of steps.entries()){
 for(const pre of i<3?['']:['','rvb--']){
  const id=pre+name;
  s.content.push({id,title:name,kind:'course',restaurant_id:pre?'minsk':null,payload:{trainingSourceId:name,audiencePositions:[job],requiredRestaurantIds:i<3?[...ru,'minsk']:pre?['minsk']:ru,lessons:[{id:'one'}]}});
 }
}
for(const venue of [...ru,'minsk'])for(const role of ['employee','manager']){
 s.profile={id:'me',role,position:job,department:'Зал',restaurant_id:venue,training_level:'trainee'};
 assert.equal(ctx.displayPosition(s.profile),'Менеджер зала');
 assert.equal(ctx.options({[job]:job},job),'<option value="Администратор зала" selected>Менеджер зала</option>');
 const path=ctx.ninetyPathSteps();
 assert.deepEqual(Array.from(path,x=>x.id),steps.map((x,i)=>i>=3&&venue==='minsk'?'rvb--'+x:x));
 assert(!ctx.ninetyPathContext().preview);
 assert(ctx.ninetyTrainingPath().includes('Менеджер зала'));
 assert(!ctx.ninetyTrainingPath().includes('Администратор зала'));
 s.courseVenue=venue==='minsk'?'khimki':'minsk';assert(ctx.ninetyPathContext().preview);s.courseVenue='';
}
const member={can_check:true,general:{passed:true}};
assert.equal(ctx.floorEditor({...member,can_check:false}),'');
const html=ctx.floorEditor(member);
assert.equal(html.match(/name="scores"/g).length,30);
assert.equal(html.match(/name="comments"/g).length,30);
assert.equal(html.match(/name="cases"/g).length,8);
member.practice={stage:'pending'};assert.equal(ctx.floorEditor(member),'');
assert(ctx.floorEditor({...member,can_confirm:true}).includes('Подтвердить допуск'));
const priority={payload:{priority:'additional',venueAudiencePriorities:{minsk:{[job]:'start'}}}};
assert.equal(ctx.coursePriorityValue(priority,job,'minsk'),'start');assert.equal(ctx.coursePriorityValue(priority,job,'khimki'),'additional');
console.log('PASS: manager routes for both permission levels in four venues, stable role key, assessment stages and venue priorities.');
