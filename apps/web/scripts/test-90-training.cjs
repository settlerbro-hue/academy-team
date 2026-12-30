const fs=require('node:fs'),vm=require('node:vm'),assert=require('node:assert/strict');
const source=fs.readFileSync('secure-dist/portal.js','utf8'),jobs={'Зал':['Официант','Администратор зала','Хостес'],'Бар':['Старший бармен','Барбэк','Бармен','Бар-менеджер'],'Кухня':['Повар','Шеф-повар'],'Арт':['Сотрудник арт'],'Кальян':['Кальянный мастер','Старший кальянный мастер'],'Руководитель':['Управляющий']};
const base=JSON.parse(fs.readFileSync('supabase/content-records.json','utf8')).filter(d=>d.kind==='course');
const team=Object.values(jobs).flat(),service=jobs.Бар.concat(jobs.Зал.slice(0,2)),leaders=['Администратор зала','Старший бармен','Бар-менеджер','Шеф-повар','Управляющий'];
const audiences={'welcome-90':team,'guru-43403':team,'guru-52664':team,'guru-53164':team,'guru-50011':service,'guru-44607':service,'guru-36651':service,'waiter-internship':['Официант'],'waiter-standards':['Официант','Администратор зала'],'hostess-standards':['Хостес','Администратор зала'],'guru-42932':['Администратор зала'],'guru-50012':jobs.Кухня.concat(jobs.Зал),'guru-44033':jobs.Кухня.concat(jobs.Зал),'guru-25811':leaders,'guru-43399':leaders,'guru-44663':service.concat('Хостес')};
const docs=base.map(d=>({...d,published:true,payload:{...d.payload,audiencePositions:audiences[d.id]||[]}}));
docs.push({id:'bar-duties',kind:'course',title:'Должностная инструкция бармена',published:true,department:'Бар',payload:{brand:'common',audiencePositions:jobs.Бар}},{id:'bar-start',kind:'course',title:'Bar',published:true,department:'Бар',payload:{brand:'common',audiencePositions:jobs.Бар}},{id:'adaptation',kind:'course',title:'Adaptation',published:true,payload:{brand:'common',audiencePositions:team}},{id:'90-bar-techcards-course',kind:'course',published:true,department:'Бар',payload:{audiencePositions:jobs.Бар,requiredRestaurantIds:['pushkino','khimki','mytishchi'],lessons:[{id:'recipe-1',title:'Рецепт'}]}},{id:'90-example-test',kind:'test',published:true,course_id:'90-bar-techcards-course',payload:{requiredRestaurantIds:['pushkino','khimki','mytishchi']}});
const s={tab:'courses',courseAudience:'mine',profile:{id:'self',restaurant_id:'pushkino',department:'Бар',position:'Бармен'},content:docs,progress:[],attempts:[],marks:[],oral:[]};
const ctx={s,departments:jobs,payload:d=>d.payload,kind:k=>docs.filter(d=>d.kind===k),courseForPosition:(d,p)=>(d.payload.audiencePositions||[]).includes(p),ownMenu:()=>[{id:'own-drink',payload:{brand:'90',menuSection:'bar'}},{id:'foreign',payload:{brand:'rvb',menuSection:'bar'}}],menuSectionOf:d=>d.payload.menuSection,oralLatest:()=>null,esc:v=>String(v).replaceAll('<','&lt;').replaceAll('>','&gt;'),all:()=>[]};vm.createContext(ctx);for(const helper of ["courseAssignedPayload","courseLessonDone","courseTestPassed","trainingRouteId"])vm.runInContext(source.split("\n").find(line=>line.startsWith("function "+helper+"(")),ctx);
vm.runInContext(source.slice(source.indexOf('function practiceStep('),source.indexOf('function practiceCases(')),ctx);
for(const name of ['courseForRestaurant','courseCoverLabel','trainingCourseStatus','ninetyPathContext','ninetyPathSteps','hostessStatus','ninetyPathStatus','ninetyTrainingPath','bindNinetyPath'])vm.runInContext(source.split('\n').find(l=>l.startsWith('function '+name+'(')),ctx);
for(const venue of ['pushkino','khimki','mytishchi'])for(const [department,positions] of Object.entries(jobs))for(const position of positions){Object.assign(s.profile,{restaurant_id:venue,department,position});assert(ctx.ninetyPathContext());const steps=ctx.ninetyPathSteps();if(position==='Официант')assert.equal(steps.at(-1).id,'practical');assert(steps.length>=3,position);assert.equal(steps[2].id,'adaptation');assert.equal(steps.findIndex(x=>x.id==='bar-start'),department==='Бар'&&position!=='Бар-менеджер'?3:-1);assert.equal(steps.findIndex(x=>x.id==='bar-duties'),department==='Бар'&&position!=='Бар-менеджер'?4:-1);assert.equal(steps.some(x=>x.id.startsWith('rvb-')),false);assert(!steps.some(x=>['guru-44607','guru-36651'].includes(x.id)),'Legacy wine and spirits courses are not repeated in the route');if(department==='Бар')assert(steps.some(x=>x.id==='guru-50011'),'The venue assortment course stays in the route');assert(steps.every(x=>x.type!=='course'||ctx.courseForPosition(docs.find(d=>d.id===x.id),position)));assert(ctx.ninetyTrainingPath().includes('Твой путь обучения'));assert.equal(steps.some(x=>x.id==='90-bar-techcards-course'),department==='Бар'&&position!=='Бар-менеджер');if(position==='Официант')assert(steps.some(x=>x.id==='waiter-internship'));if(position==='Хостес')assert(steps.some(x=>x.id==='hostess-standards'));if(position==='Администратор зала')assert(steps.some(x=>x.id==='guru-42932'));if(department==='Кухня')assert(steps.some(x=>x.id==='guru-50012'));}
Object.assign(s.profile,{restaurant_id:'minsk',department:'Бар',position:'Бармен'});assert.equal(ctx.ninetyTrainingPath(),'','90-е route never appears at RVB');s.profile.restaurant_id='pushkino';s.courseAudience='all';assert.equal(ctx.ninetyTrainingPath(),'');
s.courseAudience='Хостес';s.progress=[{course_id:'90-bar-techcards-course',lesson_id:'recipe-1'}];s.attempts=[{test_id:'90-example-test',passed:true}];assert(ctx.ninetyPathContext().preview);assert(ctx.ninetyPathSteps().every(step=>!ctx.ninetyPathStatus(step).done));assert(ctx.ninetyTrainingPath().includes('Предпросмотр'));assert(!ctx.ninetyPathSteps().some(x=>x.id==='90-bar-techcards-course'));
s.courseAudience='mine';s.attempts=[];assert(!ctx.trainingCourseStatus('90-bar-techcards-course').done,'Reading lessons does not pass the test');s.attempts=[{test_id:'90-example-test',passed:true,needs_review:true}];assert(!ctx.trainingCourseStatus('90-bar-techcards-course').done);s.attempts[0].needs_review=false;assert(ctx.trainingCourseStatus('90-bar-techcards-course').done);
const menuStep=ctx.ninetyPathSteps().find(x=>x.type==='menu');s.marks=[{item_id:'own-drink',status:'learned',user_id:'other'}];assert(!ctx.ninetyPathStatus(menuStep).done);s.marks[0].user_id='self';assert(ctx.ninetyPathStatus(menuStep).done);assert.equal(ctx.ninetyPathStatus(menuStep).detail,'Выучено 1/1');
s.profile.restaurant_id='minsk';s.courseVenue='mytishchi';s.courseAudience='mine';
assert(ctx.ninetyPathContext().preview,'Another venue does not inherit personal training progress');
assert(ctx.courseForRestaurant({restaurant_id:'mytishchi',payload:{}}));
assert(!ctx.courseForRestaurant({restaurant_id:'khimki',payload:{}}));
assert(!ctx.courseForRestaurant({payload:{requiredRestaurantIds:['minsk']}}));
assert(ctx.courseForRestaurant({payload:{requiredRestaurantIds:['pushkino','khimki','mytishchi']}}));
assert(ctx.ninetyPathSteps().every(step=>!ctx.ninetyPathStatus(step).done));
s.courseVenue='minsk';assert.equal(ctx.ninetyPathContext(),null);
assert(source.includes('${ninetyTrainingPath()}'));assert(source.includes('function bind(){bindNinetyPath();'));assert(source.includes("recipe:['rvb-bar-techcards-course','90-bar-techcards-course'].includes(d.id)"));
console.log('PASS: 90-е routes for all three venues and thirteen jobs, role-specific courses, no RVB programs, isolated previews, reviewed test completion, own menu marks and lazy responsive recipe rendering.');

// Both hookah roles share onboarding. Department courses and credits are brand-specific.
for(const id of ['hookah-station','hookah-service'])for(const minsk of [false,true]){
 const cid=(minsk?'rvb--':'')+id,venues=minsk?['minsk']:['pushkino','khimki','mytishchi'];
 docs.push({id:cid,kind:'course',restaurant_id:minsk?'minsk':null,published:true,title:id,department:'Кальян',payload:{trainingSourceId:id,requiredRestaurantIds:venues,audiencePositions:jobs.Кальян,lessons:[{id:'one'}]}});
 docs.push({id:cid+'-final',kind:'test',course_id:cid,published:true,payload:{requiredRestaurantIds:venues}});
}
s.courseAudience='mine';s.courseVenue='';s.progress=[];s.attempts=[];
for(const venue of ['minsk','mytishchi','pushkino','khimki'])for(const position of jobs.Кальян){
 Object.assign(s.profile,{role:'employee',venue_director:false,restaurant_id:venue,department:'Кальян',position});
 const prefix=venue==='minsk'?'rvb--':'';
 const steps=ctx.ninetyPathSteps();
 assert.deepEqual(Array.from(steps,x=>x.id),['welcome-90','guru-43403','adaptation',prefix+'hookah-station',prefix+'hookah-service']);
 assert.equal(ctx.ninetyTrainingPath().includes('Руки ВВерх! Бар'),venue==='minsk');
 s.progress=[{course_id:steps[3].id,lesson_id:'one'}];s.attempts=[{test_id:steps[3].id+'-final',passed:true}];
 assert(ctx.ninetyPathStatus(steps[3]).done);assert(!ctx.ninetyPathStatus(steps[4]).done);
 s.courseVenue=venue==='minsk'?'khimki':'minsk';assert(ctx.ninetyPathContext().preview);
 assert(ctx.ninetyPathSteps().every(x=>!ctx.ninetyPathStatus(x).done));s.courseVenue='';
}
console.log('PASS: hookah training in four venues, both roles, isolated brand previews and results.');
