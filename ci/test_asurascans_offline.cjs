// Asura Scans EN source-only pilot tests. No requests to the live site.
'use strict';
const assert=require('node:assert/strict');
const fs=require('node:fs');
const path=require('node:path');
const crypto=require('node:crypto');
const vm=require('node:vm');

const script=fs.readFileSync(path.join(__dirname,'../fixtures/keiyoushi-asurascans-en.js'),'utf8');
const catalog=JSON.parse(fs.readFileSync(path.join(__dirname,
  '../fixtures/asurascans-pilot-repository.json'),'utf8'));
const manifest=catalog.sources[0];
assert.equal(catalog.sources.length,1);
assert.equal(manifest.id,'kei.asurascans.en');
assert.equal(manifest.version,'0.1.4');
assert.deepEqual(manifest.domains,['asurascans.com','api.asurascans.com','cdn.asurascans.com']);
assert.equal(crypto.createHash('sha256').update(script).digest('hex'),manifest.sha256);
assert(!/access_token|X-Page-Token|Authorization:|cloudflare|bypass|webdriver/i.test(script));
const BASE='https://asurascans.com';
const API='https://api.asurascans.com/api';
const A=BASE+'/comics/sample-comic-zx91a2b3';
const STABLE=BASE+'/series/sample-comic';
const STABLE_CH1=STABLE+'/chapter/1';
const STABLE_CH2=STABLE+'/chapter/2';
const CH1=A+'/chapter/1';
const CH2=A+'/chapter/2';
const item=(attrs={})=>({text:'',attrs,fields:{}});

const DETAILS={
  title:'Sample Comic',description:'<p>Sample <b>description</b> text.</p>',
  coverUrl:'https://asurascans.com/covers/100.jpg',
  author:'Sample Author',artist:'Sample Artist',type:'manhwa',
  status:'ongoing',
  alternativeTitles:'Sample Alias • Test Alias',
  genres:[{name:'Action'},{name:'Romance'},{name:'Action'}]
};
const CHAPTERS={
  chapters:[
    {number:2,title:'The Return',created_at:'2026-09-02T00:00:00Z',
      is_premium:false},
    {number:1,created_at:'2026-08-01T00:00:00Z',
      is_locked:false},
    {number:3,is_premium:true},
    {number:4,early_access_until:'2099-10-01T00:00:00Z'},
    {number:5,early_access_until:'invalid date'},
    {number:2,title:'Duplicate'}
  ]
};
const PROPS={details:JSON.stringify([0,DETAILS]),chapters:JSON.stringify({
  chapters:[0,CHAPTERS.chapters]
})};
const pageInfo={pages:[
 {url:'https://asurascans.com/chapters/1/01.jpg'},
 {url:'https://api.asurascans.com/static/images/02.png'}
]};
function createRuntime(config={}) {
 const calls=[], selectors=[], state=config.storage || {};
 const native={
  resolveUrl(base,ref){return new URL(ref,base).href;},
  storageGet(key){return state[key]||null;},
  storageSet(key,val){state[key]=val;},
  httpRequest(raw,done){
   const req=JSON.parse(raw);calls.push(req);
   let data;
   if(config.request) data=config.request(req);
   else if(req.url.startsWith(API+'/series?')) data={
    body:JSON.stringify({data:[
      {title:'Sample Comic',slug:'sample-comic',
        public_url:'/comics/sample-comic-zx91a2b3',
        cover:'https://cdn.asurascans.com/covers/100.jpg'},
      {title:'Ignored',slug:'evil-series',public_url:'https://evil.invalid/comics/abc',
        cover:'https://evil.invalid/cover.jpg'}
    ],meta:{has_more:true}})
   };
   else if(req.url===A) data={body:'SERIES'};
   else if(req.url===BASE+'/browse') data={body:'BROWSE'};
   else if(req.url===CH1) data={body:'PAGES'};
   else throw Error('Unexpected HTTP: '+req.url);
   if(typeof data==='string')data={body:data};
   done(JSON.stringify({ok:data.ok!==false,status:data.status||200,
     body:data.body||'',finalURL:data.finalURL||req.url,error:data.error}));
  },
  htmlSelect(html,raw,done) {
   const spec=JSON.parse(raw);selectors.push(spec);
   let results;
   if(config.select)results=config.select(html,spec);
   else if(html==='SERIES'){
    assert(spec.details&&spec.chapters);
    results={details:[item({props:PROPS.details})],
      chapters:[item({props:PROPS.chapters})]};
   } else if(html==='BROWSE') {
    assert(spec.genres);
    results={genres:[item({props:JSON.stringify([0,{
      availableGenres:[
        {name:'Romance',slug:'romance'}, {name:'Action',slug:'action'},
        {name:'Boys Love',slug:'boys-love'}, {name:'Girls Love',slug:'girls-love'},
        {name:'Invalid_Genre',slug:'bad'}, {name:'X',slug:'../private'}
      ]
    }])})]};
   } else if(html==='PAGES') {
    assert(spec.pages);
    results={pages:[item({props:JSON.stringify([0,pageInfo])})]};
   } else throw Error('Unexpected HTML '+html);
   done(JSON.stringify({results}));
  }
 };
 const context=vm.createContext({Native:native,console,Date});
 new vm.Script(script,{filename:'keiyoushi-asurascans-en.js'}).runInContext(context);
 const source=context.source;
 for(const name of ['metadata','popular','search','details','chapters','pages',
    'filterOptions','browseCategories','browse']) assert.equal(typeof source[name],'function');
 function call(name,...params) {
  return new Promise((resolve,reject)=>{
   try {
    const value=source[name](...params,resolve);
    if(value!==undefined)resolve(value);
   }catch(e){reject(e);}
  });
 }
 return {call,calls,selectors,state};
}
async function main(){
 const r=createRuntime();
 const meta=await r.call('metadata');
 assert.equal(meta.name,'Asura Scans EN (experimental)');
 const popular=await r.call('popular',1);
 assert.equal(popular.items.length,1);
 assert.equal(popular.items[0].id,STABLE);
 assert.equal(popular.items[0].url,A);
 assert.equal(r.state['asura-public-v1:sample-comic'],A);
 assert.equal(popular.items[0].cover,'https://cdn.asurascans.com/covers/100.jpg');
 assert.equal(popular.items[0].coverDiagnostic.outputClass,'permitted-https');
 assert.deepEqual(Array.from(popular.items[0].coverDiagnostic.kinds),
    ['image-hostname=cdn.asurascans.com']);
 assert.equal(popular.hasNextPage,true);
 assert.match(r.calls[0].url,/sort=popular/);
 assert.equal(r.calls[0].headers.Accept,'application/json');
 const query=await r.call('search','Sample 1',2,[]);
 assert.equal(query.items[0].title,'Sample Comic');
 assert.match(r.calls[1].url,/offset=20/);
 assert.match(r.calls[1].url,/search=Sample%201/);
 assert.match(r.calls[1].url,/sort=latest/);
 const latest=await r.call('browse','latest',3);
 assert.equal(latest.items.length,1);
 assert.match(r.calls[2].url,/sort=latest/);
 assert.match(r.calls[2].url,/offset=40/);
 const cats=await r.call('browseCategories');
 assert.deepEqual(Array.from(cats).map(c=>c.id),['popular','latest']);
 // Genres are fetched from public /browse Astro props, not guessed from
 // the titles or silently filtered after the API's 20-item pagination.
 const options=await r.call('filterOptions');
 assert.deepEqual(Array.from(options.tags),
   ['Romance','Action','Boys Love','Girls Love']);
 assert.deepEqual(Array.from(options.types),['Manhwa','Manhua','Manga']);
 assert.deepEqual(Array.from(options.statuses),
   ['Ongoing','Completed','Hiatus','Dropped','Axed']);
 assert.equal(options.supportsTagExclusions,false);
 assert.equal(options.supportsTagIndex,true);
 assert.equal(options.tagAliases.Romance,'tag:Romance');
 assert.equal(options.singleTypeStatus,true);
 assert.equal(r.calls[3].url,BASE+'/browse');
 const optionsAgain=await r.call('filterOptions');
 assert.equal(optionsAgain.tags.length,4);
 assert.equal(r.calls.length,4,'public genre options are cached per runtime');
 const indexed=await r.call('tagIndex','tags','a','mance',0);
 assert.deepEqual(Array.from(indexed.items, entry=>entry.term),['tag:Romance']);

 const filtered=await r.call('search','Sample',2,{
   browseCategory:'latest',includedTags:['tag:Romance','Action'],excludedTags:[],
   types:['Manhwa'],statuses:['Completed'],
   sort:'Rating',order:'Ascending'
 });
 assert.equal(filtered.items.length,1);
 const filteredURL=new URL(r.calls[r.calls.length-1].url);
 assert.equal(filteredURL.searchParams.get('search'),'Sample');
 assert.equal(filteredURL.searchParams.get('offset'),'20');
 assert.equal(filteredURL.searchParams.get('genres'),'romance,action');
 assert.equal(filteredURL.searchParams.get('type'),'manhwa');
 assert.equal(filteredURL.searchParams.get('status'),'completed');
 assert.equal(filteredURL.searchParams.get('sort'),'rating');
 assert.equal(filteredURL.searchParams.get('order'),'asc');
 assert.equal(filteredURL.searchParams.has('browseCategory'),false);
 const orderOnly=await r.call('search','',1,{
   includedTags:[],excludedTags:[],types:[],statuses:[],
   sort:'A-Z',order:'Descending'
 });
 assert.equal(orderOnly.items.length,1);
 assert.match(r.calls[r.calls.length-1].url,/sort=title/);
 const afterAllowed=r.calls.length;
 for(const selections of [
   {includedTags:[],excludedTags:['Boys Love'],types:[],statuses:[]},
   {includedTags:[],excludedTags:[],types:['Manhwa','Manhua'],statuses:[]},
   {includedTags:[],excludedTags:[],types:[],statuses:['Ongoing','Hiatus']},
   {includedTags:['Made Up'],excludedTags:[],types:[],statuses:[]},
   {includedTags:[],excludedTags:[],types:[],statuses:[],foo:'bar'}
 ]) {
   const rejected=await r.call('search','',1,selections);
   assert(rejected.__sourceError);
 }
 assert.equal(r.calls.length,afterAllowed,'invalid filters never issue requests');
 const noGenres=createRuntime({request(req){
   if(req.url===BASE+'/browse') return {status:403,ok:false,body:'Denied'};
   if(req.url.startsWith(API+'/series?')) return {
     body:JSON.stringify({data:[],meta:{has_more:false}})
   };
   throw Error('Unexpected request');
 }});
 const fallback=await noGenres.call('filterOptions');
 assert.equal(fallback.tags.length,0,'no genres when public browse unavailable');
 assert.equal(fallback.types.length,3,'status/type/sort still usable');
 assert.equal(noGenres.calls.length,1);
 const onlyStatus=await noGenres.call('search','',1,{
   includedTags:[],excludedTags:[],types:['Manga'],statuses:['Ongoing'],
   sort:'Popularity',order:'Descending'
 });
 assert.equal(onlyStatus.items.length,0);
 assert.match(noGenres.calls[1].url,/type=manga/);
 assert.match(noGenres.calls[1].url,/status=ongoing/);

 const before=r.calls.length;
 const pair=await Promise.all([r.call('details',STABLE),r.call('chapters',STABLE)]);
 const details=pair[0],chapters=pair[1];
 assert.equal(r.calls.length,before+1,'details and chapters should coalesce a single series GET');
 assert.equal(details.id,STABLE);
 assert.equal(details.url,A);
 assert.equal(details.title,'Sample Comic');
 assert.equal(details.author,'Sample Author');
 assert.equal(details.artist,'Sample Artist');
 assert.equal(details.status,'ongoing');
 assert.equal(details.description,'Sample description text.');
 assert.deepEqual(Array.from(details.genres),['Manhwa','Action','Romance']);
 assert.deepEqual(Array.from(details.altTitles),['Sample Alias','Test Alias']);
 assert.equal(details.cover,BASE+'/covers/100.jpg');
 assert.equal(chapters.length,2,'hide premium, early-access and invalid windows');
 assert.equal(chapters[0].id,STABLE_CH1);
 assert.equal(chapters[0].url,CH1);
 assert.equal(chapters[0].date,'2026-08-01T00:00:00Z');
 assert.equal(chapters[1].id,STABLE_CH2);
 assert.equal(chapters[1].url,CH2);
 assert.equal(chapters[1].name,'Chapter 2 - The Return');
 assert.equal(chapters[1].number,2);
 assert.equal(chapters[1].date,'2026-09-02T00:00:00Z');
 // Returning to details should reuse cached props, no new GET.
 await r.call('details',STABLE);
 assert.equal(r.calls.length,before+1);
 const pages=await r.call('pages',STABLE_CH1);
 assert.equal(pages.length,2);
 assert.equal(pages[1].imageUrl,'https://api.asurascans.com/static/images/02.png');
 assert.equal(pages[0].headers.Referer,BASE+'/');
 assert.equal(pages[1].index,1);
 assert.equal(r.calls[r.calls.length-1].url,CH1,
   'stable chapter IDs must resolve via stored public alias');
 // Existing test records using the old /comics URL remain readable.
 const legacy=await r.call('chapters',A);
 assert.equal(legacy[0].id,CH1);
 assert.equal(legacy[0].url,CH1);
 assert.equal(r.calls[r.calls.length-1].url,A);
 // A fresh source runtime must recover the public alias from persisted
 // source-only storage and keep the same canonical series/chapters.
 const reopened=createRuntime({storage:r.state});
 const reopenedDetails=await reopened.call('details',STABLE);
 assert.equal(reopenedDetails.id,STABLE);
 assert.equal(reopened.calls[0].url,A);
 const reopenedChapters=await reopened.call('chapters',STABLE);
 assert.equal(reopenedChapters[0].id,STABLE_CH1);
 assert.equal(reopened.calls.length,1,'reused series props cache in the new runtime');
 // If a public random suffix changes, the stable id must not change.
 const newPublic=BASE+'/comics/sample-comic-new12345';
 const aliasUpdate=createRuntime({
  storage:r.state,
  request(req) {
   if(req.url.startsWith(API+'/series?'))return {
    body:JSON.stringify({data:[{title:'Sample Comic',slug:'sample-comic',
      public_url:'/comics/sample-comic-new12345',
      cover:'https://asurascans.com/covers/100.jpg'}],meta:{has_more:false}})
   };
   throw Error('Should only refresh public API alias');
  }
 });
 const rotated=await aliasUpdate.call('popular',1);
 assert.equal(rotated.items[0].id,STABLE);
 assert.equal(rotated.items[0].url,newPublic);
 assert.equal(r.state['asura-public-v1:sample-comic'],newPublic);
 // Oversized Astro metadata (e.g. hundreds of public chapters) must
 // survive the decoded props field, and malformed JSON fails explicitly.
 const giantChapters={chapters:Array.from({length:350},(_,i)=>({
   number:i+1,title:'Chapter '+(i+1)+' '+('x'.repeat(20)),
   created_at:'2026-10-01T12:00:00Z'
 }))};
 const longProps=JSON.stringify([0,giantChapters]);
 assert(longProps.length>4096);
 const large=createRuntime({select(html,spec){
   assert(spec.chapters);
   return {details:[item({props:PROPS.details})],
     chapters:[item({props:longProps})]};
 }});
 const longList=await large.call('chapters',A);
 assert.equal(longList.length,350);
 assert.equal(longList[0].number,350);
 assert.equal(longList[349].number,1);
 assert.equal(large.calls.length,1);
 const malformed=createRuntime({select(html,spec){
   return {details:[item({props:'[0,{"title":"Truncated'})],
     chapters:[item({props:PROPS.chapters})]};
 }});
 const malformedDetails=await malformed.call('details',A);
 assert(malformedDetails.__sourceError.includes('incomplete/invalid JSON'));
 assert(!malformedDetails.__sourceError.includes('Truncated'));
 assert.equal(malformed.calls.length,1);
 const missingProps=createRuntime({select(html,spec){
   return {details:[item({})],chapters:[item({props:PROPS.chapters})]};
 }});
 const missingResult=await missingProps.call('details',A);
 assert(missingResult.__sourceError.includes('Build 47 required'));
 assert.equal(missingProps.calls.length,1);
 const hosted=createRuntime({request(req){
   assert(req.url.startsWith(API+'/series?'));
   return {body:JSON.stringify({data:[
    {title:'CDN Cover',slug:'cdn-cover',public_url:'/comics/cdn-cover-abc12345',
     cover:'https://cdn.asurascans.com/covers/0123.webp'},
    {title:'Unreviewed Cover',slug:'other-cover',public_url:'/comics/other-cover-abc12345',
     cover:'https://images.unknown.invalid/cover.jpg?token=PRIVATE'}
   ],meta:{has_more:false}})};
 }});
 const coverList=await hosted.call('popular',1);
 assert.equal(coverList.items[0].cover,'https://cdn.asurascans.com/covers/0123.webp');
 assert.equal(coverList.items[1].cover,null);
 assert.deepEqual(Array.from(coverList.items[1].coverDiagnostic.kinds),
   ['image-hostname=images.unknown.invalid']);
 assert(!JSON.stringify(coverList).includes('PRIVATE'));
 const spoof=createRuntime({request(req){
   return {body:JSON.stringify({data:[
    {title:'Spoof',slug:'spoof',public_url:'/comics/spoof-abc12345',
     cover:'https://cdn.asurascans.com.fake.invalid/img.jpg'},
    {title:'Subdomain',slug:'subdomain',public_url:'/comics/subdomain-abc12345',
     cover:'https://images.cdn.asurascans.com/img.jpg'},
    {title:'HTTP',slug:'http',public_url:'/comics/http-abc12345',
     cover:'http://cdn.asurascans.com/img.jpg'}
   ],meta:{has_more:false}})};
 }});
 const rejected=await spoof.call('popular',1);
 assert(rejected.items.every(x=>x.cover===null));
 assert.equal(spoof.calls.length,1);
 const prior=r.calls.length;
 for(const [method,arg] of [['details','https://evil.invalid/comics/xyz'],
   ['chapters','http://asurascans.com/comics/xyz'],
   ['pages','https://asurascans.com/comics/a/chapters/1']]){
  assert((await r.call(method,arg)).__sourceError);
 }
 assert((await r.call('search','x',1,{status:'ongoing'})).__sourceError);
 assert((await r.call('browse','unknown',1)).__sourceError);
 assert.equal(r.calls.length,prior,'invalid params never fetch the network');
 // Scrambled tiles must fail: never pretend raw page is readable or downloadable.
 const tiled=createRuntime({select(html,spec){
  assert(spec.pages);return {pages:[item({props:JSON.stringify({
   pages:[{url:'https://asurascans.com/scrambled.jpg',tiles:[1,0],
    tile_cols:2,tile_rows:1}]})})]};
 }});
 const scrambled=await tiled.call('pages',CH1);
 assert(scrambled.__sourceError.includes('tiled images'));
 assert.equal(tiled.calls.length,1);
 const ambiguousTiles=createRuntime({select(){return {pages:[item({
  props:JSON.stringify({pages:[{
   url:'https://asurascans.com/garbled.jpg',tiles:0
  }]})
 })]};}});
 assert((await ambiguousTiles.call('pages',CH1)).__sourceError.includes('tiled images'));
 assert.equal(ambiguousTiles.calls.length,1);
 // Free public page list absent; no auth/cookie fallback or endpoint guesses.
 const premium=createRuntime({select(){return {pages:[item({
  props:JSON.stringify({pages:[]})
 })]};}});
 assert((await premium.call('pages',CH1)).__sourceError.includes('no publicly accessible pages'));
 assert.equal(premium.calls.length,1);
 const external=createRuntime({select(){return {pages:[item({
  props:JSON.stringify({pages:[
   {url:'https://external.cdn.invalid/image1.jpg?token=PRIVATE'},
   {url:'https://asurascans.com/chapters/1/02.jpg'}]})
 })]};}});
 const denied=await external.call('pages',CH1);
 assert(denied.__sourceError.includes('external.cdn.invalid'));
 assert(!denied.__sourceError.includes('PRIVATE'));
 assert(!denied.__sourceError.includes('/image1'));
 // HTTP 403 and redirects: return error without retries or cross-host GET.
 const blocked=createRuntime({request(){return {status:403,ok:false,body:'Denied'};}});
 assert((await blocked.call('popular',1)).__sourceError.includes('403'));
 assert.equal(blocked.calls.length,1);
 const redirected=createRuntime({request(){return {body:'ignored',
  finalURL:'https://evil.invalid/x'};}});
 assert((await redirected.call('popular',1)).__sourceError.includes('Redirect'));
 assert.equal(redirected.calls.length,1);
 // Native HTTP allowlist and stable source ID remain explicit.
 assert(script.includes("var api = 'https://api.asurascans.com/api'"));
 assert(!script.includes('document.cookie'));
 assert(!script.includes('Authorization'));
 console.log('PASS Asura offline: public API, pagination, Astro details, 2 public chapters, dates, source cache, public images, premium and tiled fail-closed');
}
main().catch(e=>{console.error(e);process.exitCode=1;});
