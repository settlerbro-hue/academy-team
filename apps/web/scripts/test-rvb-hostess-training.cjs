const fs=require('fs'),vm=require('vm'),assert=require('node:assert/strict'),path=require('path');
const source=fs.readFileSync(path.resolve(__dirname,'../secure-dist/portal.js'),'utf8').split(/\r?\n/);
const s={tab:'courses',content:[],courseAudience:'mine',progress:[],attempts:[],marks:[],oral:{members:[]}};
const ctx={s,payload:d=>d.payload,kind:k=>s.content.filter(d=>d.kind===k),esc:String};
vm.createContext(ctx);
vm.runInContext(source.find(l=>l.startsWith('const departments=')),ctx);
for(const n of ['trainingRouteId','courseForRestaurant','courseForPosition','audiencePositions','courseCoverLabel','trainingCourseStatus','courseLessonDone','courseTestPassed','ninetyPathContext','ninetyPathSteps','ninetyPathStatus','ninetyTrainingPath','foundationLessonBlocks','hostessStatus'])
 vm.runInContext(source.find(l=>l.startsWith('function '+n+'(')),ctx);
const positions=['Хостес','Старшая хостес'],ru=['pushkino','khimki','mytishchi'],shared=['welcome-90','guru-43403','adaptation'];
function course(id,sourceId,venues,jobs=positions){
 s.content.push({id,title:id,kind:'course',restaurant_id:venues[0]==='minsk'?'minsk':null,payload:{trainingSourceId:sourceId,audiencePositions:jobs,requiredRestaurantIds:venues,lessons:[]}});}
for(const id of shared)course(id,id,[...ru,'minsk']);
for(const pre of ['rvb--',''])for(const x of ['standards','booking','menu','safety','practice','lead']){
 const id='hostess-'+x;
 course((x==='practice'&&pre?'rvb-':pre)+id,id,pre?['minsk']:ru,x==='lead'?positions.slice(1):positions);
}
for(const venue of [...ru,'minsk'])for(const position of positions){
 s.profile={id:'me',role:'employee',position,restaurant_id:venue,department:'Зал'};
 const steps=ctx.ninetyPathSteps();
 assert.equal(steps.length,position===positions[1]?10:9);
 assert.equal(steps.at(-1).type,'hostess-final');
 assert.deepEqual(Array.from(steps.slice(0,3),x=>x.id),shared);
 assert(steps.slice(3,-1).every(x=>x.id.startsWith('rvb-')===(venue==='minsk')));
 assert(ctx.ninetyTrainingPath().includes('Итоговый допуск'));
 const blocks=ctx.foundationLessonBlocks({payload:{hostessRevision:1}},{blocks:[{},...[...ru,'minsk'].map(hostVenue=>({hostVenue}))]});
 assert.equal(blocks.length,2);assert.equal(blocks[1].hostVenue,venue);
 s.profile.training_level='certified';assert(ctx.ninetyPathStatus(steps.at(-1)).done);
 s.courseVenue=venue==='minsk'?'pushkino':'minsk';
 assert(ctx.ninetyPathContext().preview);assert(!ctx.ninetyPathStatus(steps.at(-1)).done);s.courseVenue='';
}
assert(!ctx.courseTestPassed({id:'new',payload:{completionCredits:[['A','B']]}},[{test_id:'A',passed:true}]));
assert(ctx.courseTestPassed({id:'new',payload:{completionCredits:[['A','B']]}},['A','B'].map(test_id=>({test_id,passed:true}))));
console.log('Hostess and senior hostess routes, seating and legacy credits OK');
