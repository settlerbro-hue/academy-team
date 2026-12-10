const fs=require('fs'),vm=require('vm'),assert=require('node:assert/strict'),path=require('path'),src=fs.readFileSync(path.join(__dirname,'../secure-dist/portal.js'),'utf8');
const s={profile:{id:'actor',role:'manager',venue_director:true,department:'Руководитель',position:'Управляющий',restaurant_id:'minsk'},content:[]},ctx={s,menuSectionOf:d=>d.payload.menuSection,esc:x=>String(x||'').replaceAll('&','&amp;').replaceAll('<','&lt;').replaceAll('"','&quot;')};vm.createContext(ctx);
vm.runInContext(src.split('\n').find(l=>l.startsWith('const restaurants=')),ctx);
for(const n of ['globalManager','venueManager','venueRestaurants','venueDocument','canEdit','roleName','courseForRestaurant','venueAccessButton'])vm.runInContext(src.split('\n').find(l=>l.startsWith('function '+n+'(')),ctx);
for(const home of ['minsk','pushkino','khimki','mytishchi']){
  s.profile.restaurant_id=home;
  const own=home==='minsk'?['minsk']:['pushkino','khimki','mytishchi'];
  assert.deepEqual(Object.keys(ctx.venueRestaurants()),own);
  for(const restaurant_id of ['minsk','pushkino','khimki','mytishchi']){
    const payload={brand:restaurant_id==='minsk'?'rvb':'90',menuSection:'bar'};
    assert.equal(ctx.canEdit({kind:'menu',restaurant_id,department:'Бар',payload}),own.includes(restaurant_id));
    for(const kind of ['course','lesson','test','material'])assert(!ctx.canEdit({kind,restaurant_id,department:'Бар',payload}));
  }
  assert(ctx.canEdit({kind:'menu',payload:{brand:home==='minsk'?'rvb':'90',menuSection:'bar'}}));
  assert(!ctx.canEdit({kind:'menu',payload:{brand:home==='minsk'?'90':'rvb',menuSection:'bar'}}));
  assert(!ctx.globalManager());
  assert(ctx.venueManager());
}
s.profile.restaurant_id='khimki';assert(ctx.courseForRestaurant({restaurant_id:'mytishchi',payload:{}}));assert(!ctx.courseForRestaurant({restaurant_id:'minsk',payload:{}}));
const member={id:'target',status:'active',role:'employee',position:'Управляющий',department:'Руководитель',restaurant_id:'minsk'};assert.equal(ctx.venueAccessButton(member),'');s.profile.role='admin';assert(ctx.venueAccessButton(member).includes('Выдать допуск управляющего'));assert.equal(ctx.venueAccessButton({...member,position:'Бармен'}),'');assert.equal(ctx.venueAccessButton({...member,id:'actor'}),'');
s.profile={id:'actor',role:'employee',position:'Управляющий',department:'Руководитель',restaurant_id:'minsk',venue_director:false};assert(!ctx.venueManager());assert(!ctx.canEdit({kind:'material',restaurant_id:'minsk',department:'Бар',payload:{}}));
console.log('PASS: independent venue grant, RVB one-venue and 90-е three-venue UI scope, all departments, shared cross-brand content read-only, job alone grants nothing, grant control owner/operations only.');
