const fs=require('node:fs'),vm=require('node:vm'),assert=require('node:assert/strict');
const src=fs.readFileSync('secure-dist/portal.js','utf8'),lines=src.split(/\r?\n/);
const s={tab:'courses',content:[],courseAudience:'mine',attempts:[],progress:[]},ctx={s,esc:String,restaurants:{minsk:'Минск'},globalManager:()=>false,canUseCourseFilters:()=>true};
vm.createContext(ctx);
for(const prefix of ['const departments=','const payload='])vm.runInContext(lines.find(l=>l.startsWith(prefix)),ctx);
for(const fn of ['coursePosition','courseLevel','courseAssignedPayload','trainingRouteId','courseForRestaurant','courseForPosition','audiencePositions','courseCoverLabel','trainingCourseStatus','courseLessonDone','courseTestPassed','ninetyPathContext','ninetyPathSteps','ninetyPathStatus','ninetyTrainingPath','rvbBarPathEnabled'])vm.runInContext(lines.find(l=>l.startsWith('function '+fn+'(')),ctx);
vm.runInContext(src.slice(src.indexOf('function bmEntry()'),src.indexOf('async function bmDialog()')),ctx);
const names=['welcome-90','guru-43403','adaptation','bm-duties','bm-adapt','bm-shift','guru-25811','guru-50011','bm-tech','bm-buy','bm-stock','bm-economy','bm-analytics','bm-menu','bm-equipment','bm-kpi','bm-practice','bm-exam'];
const venues=['pushkino','khimki','mytishchi','minsk'],job='Бар-менеджер';
for(const [i,name] of names.entries())for(const local of i<3?[false]:[false,true]){
 const id=!local?name:i===7?'rvb-bar-assortment':'rvb--'+name;
 s.content.push({id,title:name,kind:'course',restaurant_id:local?'minsk':null,payload:{id,trainingSourceId:local&&i===7?id:name,audiencePositions:[job],requiredRestaurantIds:i<3?venues:local?['minsk']:venues.slice(0,3),lessons:[{id:'one'}]}});
}
for(const venue of venues)for(const role of ['employee','manager','admin']){
 s.profile={id:'me',role,position:job,department:'Бар',restaurant_id:venue,training_level:'trainee'};
 assert(!ctx.rvbBarPathEnabled());
 const expected=names.map((n,i)=>venue!=='minsk'||i<3?n:i===7?'rvb-bar-assortment':'rvb--'+n);
 assert.deepEqual(Array.from(ctx.ninetyPathSteps(),r=>r.id),expected);
 assert(ctx.ninetyTrainingPath().includes('Дневник и аттестация'));
 assert(!ctx.ninetyTrainingPath().includes('Аттестация у бар-менеджера'));
 assert(ctx.bmTools(venue).includes(venue==='minsk'?'BYN':'₽'));
 assert(!ctx.bmTools(venue).includes(venue==='minsk'?'₽':'BYN'));
 assert(!ctx.courseAssignedPayload({id:'guru-50011',completionTestIds:['old']}).completionTestIds);
}
assert.deepEqual(Array.from(ctx.bmCalculate([1500,750,30,120,750,30000,150000,100,100,0,100,100,100,100])),[180,570,24,76,57000/180,20,85]);
assert.equal(ctx.bmCalculate([1,0,1,1,1,0,1]),null);
for(const scope of ['self','director','brand','ops']){
 const page=ctx.bmPanel({scope,body:{},general:{courses_completed:0,courses_total:18},venue:'minsk',name:'QA',now:'2026-12-01',work:[],history:[]});
 assert(page.includes('Смена 15'));assert(!page.includes('undefined'));assert.equal(page.includes('data-act="plan"'),scope==='director');assert.equal(page.includes('data-act="diary"'),scope==='self');
}
console.log('PASS: manager paths, diary roles, economics and seven KPI weights.');
