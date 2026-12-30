// Offline contract and safety tests for experimental WeebCentral EN.
// No requests to the live WeebCentral website are performed.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const crypto = require('node:crypto');
const vm = require('node:vm');
const path = require('node:path');

const script = fs.readFileSync(path.join(__dirname, '../fixtures/keiyoushi-weebcentral-en.js'), 'utf8');
const catalog = JSON.parse(fs.readFileSync(path.join(__dirname,
  '../fixtures/weebcentral-pilot-repository.json'), 'utf8'));
assert.equal(catalog.sources.length, 1, 'isolated pilot must contain one source');
const candidate = catalog.sources[0];
assert.equal(candidate.id, 'kei.weebcentral.en');
assert.equal(candidate.version, '0.1.7');
assert.deepEqual(candidate.domains, ['weebcentral.com', 'temp.compsci88.com', 'hot.planeptune.us', 'official.lowee.us']);
assert.match(candidate.script,
  /^https:\/\/raw\.githubusercontent\.com\/AugustoArbulu\/MangaReader12\/(?:main|[a-f0-9]{40})\/fixtures\/keiyoushi-weebcentral-en\.js$/);
assert.equal(crypto.createHash('sha256').update(script, 'utf8').digest('hex'),
  candidate.sha256, 'script and pilot manifest integrity mismatch');
const BASE = 'https://weebcentral.com';
const SERIES = BASE + '/series/series-42/alpha';
const CH1 = BASE + '/chapters/chapter-01';
const CH2 = BASE + '/chapters/chapter-02';
const item = (text='', attrs={}, fields={}) => ({text, attrs, fields});

function runtime(handler) {
  const calls = [];
  const Native = {
    resolveUrl(base, p) { return new URL(p, base).href; },
    httpRequest(raw, cb) {
      const req = JSON.parse(raw);
      calls.push(req);
      let result;
      try { result = handler.http(req.url); }
      catch (e) { throw new Error('Unexpected HTTP request: ' + req.url + ' / ' + e.message); }
      if (typeof result === 'string') result = {body: result};
      cb(JSON.stringify({
        ok: result.ok !== false,
        status: result.status === undefined ? 200 : result.status,
        body: result.body === undefined ? '' : result.body,
        finalURL: result.finalURL || req.url,
        error: result.error
      }));
    },
    htmlSelect(html, raw, cb) {
      const spec = JSON.parse(raw);
      try { cb(JSON.stringify({results: handler.dom(html, spec)})); }
      catch (e) { cb(JSON.stringify({error: String(e.message || e)})); }
    }
  };
  const context = vm.createContext({Native, console});
  new vm.Script(script, {filename: 'keiyoushi-weebcentral-en.js'}).runInContext(context);
  const src = context.source;
  for (const name of ['metadata','popular','search','details','chapters','pages',
                      'browse','browseCategories']) {
    assert.equal(typeof src[name], 'function', name + ' missing');
  }
  function call(method, ...args) {
    return new Promise((resolve, reject) => {
      try {
        const result = src[method](...args, resolve);
        if (result !== undefined) resolve(result);
      } catch (error) { reject(error); }
    });
  }
  return {call, calls};
}
function mock() {
  return runtime({
    http(url) {
      if (url.includes('/search/data?')) return 'LIST';
      if (url.endsWith('/full-chapter-list')) return 'CHAPTERS';
      if (url.endsWith('/images?is_prev=False&reading_style=long_strip')) return 'PAGES';
      if (url === SERIES) return 'DETAILS';
      throw new Error('No fixture for '+url);
    },
    dom(html, spec) {
      if (html === 'LIST') {
        assert(spec.items && spec.next);
        assert.equal(spec.items.selector, 'article > section > a');
        return {
          items: [
            item('', {href: '/series/series-42/alpha'}, {
              title: item('Alpha'),
              source: item('', {srcset: '/covers/alpha-small.jpg 1x, /covers/alpha-big.jpg 2x'})
            }),
            item('', {href: '/series/series-42/alpha'}, {title: item('Duplicate')}),
            item('', {href: 'https://untrusted.example/series/evil/evil'}, {title: item('Reject')}),
            item('', {href: '/series/series-43/beta'}, {
              title: item('Beta'), image: item('', {'data-src': '/covers/beta.png'})
            })
          ], next: [item('Next')]
        };
      }
      if (html === 'DETAILS') {
        assert(spec.title && spec.rows && spec.poster && spec.meta);
        assert.equal(spec.rows.fields.label, 'strong');
        assert.equal(spec.tagLinks.selector,
          'section[x-data] > section:first-child ul > li a[href*="included_tag="]');
        assert.equal(spec.typeLinks.selector,
          'section[x-data] > section:first-child ul > li a[href*="included_type="]');
        assert.equal(spec.description.selector,
          'section[x-data] > section:nth-child(2) li p');
        // iOS12-friendly selectors: no CSS :has / :contains or site JS.
        assert(!JSON.stringify(spec).includes(':has'));
        return {
          title: [item('Alpha')],
          rows: [
            item('Author: Pat Example'), item('Artist: Artist A'),
            item('Status: Ongoing'), item('Tag: Fantasy'),
            item('Type: Manhwa'), item('Description: Offline fixture'),
            item('Associated Name: Alpha Alt')
          ],
          poster: [item('', {}, {source:item('',{srcset:'/covers/a.jpg 1x'})})],
          meta: []
        };
      }
      if (html === 'CHAPTERS') {
        assert.equal(spec.chapters.selector, 'div[x-data] > a');
        return {chapters: [
          item('', {href: '/chapters/chapter-02'}, {name: item('Chapter 2'),
            date:item('2026-10-29',{datetime:'2026-10-29T20:05:15.069Z'}),
            official:item('',{src:'/official-badge.png'})}),
          item('', {href: '/chapters/chapter-01'}, {name: item('Chapter 1'),
            date:item('',{datetime:'2024-09-07T17:04:15.717343Z'})}),
          item('', {href: 'https://evil.example/chapters/1'}, {name:item('Bad')})
        ]};
      }
      if (html === 'PAGES') {
        // Keiyoushi uses Jsoup's regex operator [attr~=regex]; WebKit
        // interprets [attr~=word] as a whitespace-token test, not regex.
        assert.equal(spec.images.selector,
          'section#chapter-images > img, section[x-data*="scroll"] > img');
        assert.equal(spec.scrollSections.selector,
          'section#chapter-images, section[x-data*="scroll"]');
        assert.equal(spec.nestedImages.selector,
          'section#chapter-images img, section[x-data*="scroll"] img');
        assert.equal(spec.allImages.selector, 'img[src], img[data-src], img[data-original]');
        return {images: [
          item('', {src: 'https://hot.planeptune.us/manga/One-Piece/0001-001.png'}),
          item('', {src: 'data:image/gif;base64,AA==',
            'data-src': 'https://weebcentral.com/images/page-lazy.jpg'}),
          item('', {src: 'https://cdn.weebcentral.com/images/page-2.jpg'})
        ]};
      }
      throw Error('Unsupported mock HTML: '+html);
    }
  });
}
async function main() {
  assert.equal(script.includes('evaluateJavaScript('), false);
  assert.equal(script.includes('document.cookie'), false);
  assert.equal(script.includes('Cloudflare'), false);
  assert.equal(script.includes('access_token'), false);
  const r = mock();
  const meta = await r.call('metadata');
  assert.equal(meta.id, 'kei.weebcentral.en');
  assert.equal(meta.version, '0.1.7');

  const popular = await r.call('popular', 1);
  assert.equal(popular.items.length, 2);
  assert.equal(popular.items[0].id, SERIES);
  assert.equal(popular.items[0].cover, BASE + '/covers/alpha-small.jpg');
  assert.equal(popular.hasNextPage, true);
  assert.match(r.calls[0].url,/sort=Popularity/);
  assert.match(r.calls[0].url,/offset=0/);

  const searched = await r.call('search', 'Alpha', 2, []);
  assert.equal(searched.items.length, 2);
  assert.match(r.calls[1].url,/text=Alpha/);
  assert.match(r.calls[1].url,/sort=Best%20Match/);
  assert.match(r.calls[1].url,/offset=32/);
  assert.equal(r.calls[1].method, 'GET');
  assert.equal(r.calls[1].headers.Accept, 'text/html');

  const fromForm = runtime({
    http(url) {
      assert.equal(url, BASE + '/search');
      return 'FILTERS';
    },
    dom(html, spec) {
      assert.equal(html, 'FILTERS');
      assert.match(spec.tags.selector, /included_tag/);
      const choice = value => item('', {value});
      return {
        tags: [choice('Adventure'), choice('Romance'), choice('Romance')],
        types: [choice('Manhwa')],
        statuses: [choice('Ongoing')],
        sorts: [choice('Latest Updates')]
      };
    }
  });
  const options = await fromForm.call('filterOptions');
  assert.equal(options.supportsTagIndex, true);
  assert.equal(options.supportsTagExclusions, true);
  assert.deepEqual(Array.from(options.tags), ['Adventure','Romance']);
  assert.deepEqual(Array.from(options.types), ['Manhwa']);
  assert.equal(options.tagAliases.Romance, 'tag:Romance');
  const indexed = await fromForm.call('tagIndex','tags','a','mance',0);
  assert.deepEqual(Array.from(indexed.items, entry => entry.term), ['tag:Romance']);
  await fromForm.call('filterOptions');
  assert.equal(fromForm.calls.length, 1);
  const unavailable = runtime({
    http() { return {ok:false,status:403}; }
  });
  const fallbackOptions = await unavailable.call('filterOptions');
  assert.equal(fallbackOptions.tags.length,38);
  // Server-side tri-state filters operate on the full remote catalog,
  // rather than dropping tagged rows after paginating the search result.
  const beforeFilters = r.calls.length;
  const selected = {
    browseCategory:'popular',
    includedTags:['tag:Romance','Fantasy'],
    excludedTags:['tag:Horror','Yaoi','Yuri','Hentai','Shoujo Ai'],
    types:['Manhwa','Manga'],
    statuses:['Ongoing','Hiatus'],
    sort:'Latest Updates',
    order:'Ascending'
  };
  const filtered = await r.call('search','',2,selected);
  assert.equal(filtered.items.length,2);
  assert.equal(r.calls.length,beforeFilters+1);
  const filteredURL = new URL(r.calls[beforeFilters].url);
  assert.equal(filteredURL.hostname,'weebcentral.com');
  assert.equal(filteredURL.searchParams.get('sort'),'Latest Updates');
  assert.equal(filteredURL.searchParams.get('order'),'Ascending');
  assert.equal(filteredURL.searchParams.get('offset'),'32');
  assert.deepEqual(filteredURL.searchParams.getAll('included_tag'),['Romance','Fantasy']);
  assert.deepEqual(filteredURL.searchParams.getAll('excluded_tag'),
    ['Horror','Yaoi','Yuri','Hentai','Shoujo Ai']);
  assert.deepEqual(filteredURL.searchParams.getAll('included_type'),['Manhwa','Manga']);
  assert.deepEqual(filteredURL.searchParams.getAll('included_status'),['Ongoing','Hiatus']);
  assert.equal(filteredURL.searchParams.has('included_tags'),false);
  assert.equal(filteredURL.searchParams.has('browseCategory'),false);
  const beforeInvalid = r.calls.length;
  const invalidCases = [
    {excludedTags:['InvalidTag']},
    {includedTags:['Romance'],excludedTags:['Romance']},
    {excludedTags:['Horror','Horror']},
    {sort:'custom-url'},
    {order:'Reverse'},
    {types:['Invalid']},
    {statuses:['Unknown']},
    {evil:'https://external.example'},
    {excludedTags:'Yaoi'},
    ['Horror']
  ];
  for (const bad of invalidCases) {
    const rejected = await r.call('search','',1,bad);
    assert(rejected.__sourceError,'invalid filter must fail: '+JSON.stringify(bad));
  }
  assert.equal(r.calls.length,beforeInvalid,'invalid filters must cause zero requests');

  const cats = await r.call('browseCategories');
  assert.deepEqual(Array.from(cats).map(x=>x.id), ['popular','latest']);
  const beforeBrowse = r.calls.length;
  await r.call('browse','latest',3);
  assert.match(r.calls[beforeBrowse].url,/sort=Latest%20Updates/);
  assert.match(r.calls[beforeBrowse].url,/offset=64/);
  const beforeUnknown = r.calls.length;
  const unknown = await r.call('browse','random',1);
  assert(unknown.__sourceError);
  assert.equal(r.calls.length,beforeUnknown);

  const details = await r.call('details',SERIES);
  assert.equal(details.title,'Alpha');
  assert.equal(details.author,'Pat Example');
  assert.equal(details.artist,'Artist A');
  assert.equal(details.status,'ongoing');
  assert.deepEqual(Array.from(details.genres),['Fantasy','Manhwa']);
  assert.equal(details.cover,BASE+'/covers/a.jpg');
  assert.deepEqual(Array.from(details.altTitles),['Alpha Alt']);

  // Public WeebCentral HTML fixtures use "Author(s):", "Tags(s):",
  // and <a href="?included_tag=..."> per genre. Verify that genres are
  // sourced from those individual links rather than inferred from titles.
  const realisticDetails = runtime({
    http(url) {
      assert.equal(url,SERIES);
      return 'WEEBCENTRAL_SERIES_FIXTURE';
    },
    dom(html,spec) {
      assert.equal(html,'WEEBCENTRAL_SERIES_FIXTURE');
      assert.equal(spec.tagLinks.selector,
        'section[x-data] > section:first-child ul > li a[href*="included_tag="]');
      assert.equal(spec.typeLinks.selector,
        'section[x-data] > section:first-child ul > li a[href*="included_type="]');
      return {
        title:[item('One Piece')],
        rows:[
          item('Author(s): ODA Eiichiro',{}, {label:item('Author(s):')}),
          item('Tags(s): Action,Shounen',{}, {label:item('Tags(s):')}),
          item('Type: Manga',{}, {label:item('Type:')}),
          item('Status: Ongoing',{}, {label:item('Status:')}),
          item('Description As a child, Monkey D. Luffy dreamed of becoming the King of the Pirates.',{},
            {label:item('Description')}),
          item('Associated Name(s): One Piece Alt',{}, {label:item('Associated Name(s):')}),
          item('Related Series: Example',{}, {label:item('Related Series:')})
        ],
        tagLinks:[
          item('Action',{href:'https://weebcentral.com/search?included_tag=Action'}),
          item('Shounen',{href:'https://weebcentral.com/search?included_tag=Shounen'}),
          item('Action',{href:'https://weebcentral.com/search?included_tag=Action'})
        ],
        typeLinks:[item('Manga',{href:'https://weebcentral.com/search?included_type=Manga'})],
        description:[item('As a child, Monkey D. Luffy dreamed of becoming the King of the Pirates.')],
        poster:[item('',{},{
          image:item('',{src:'https://temp.compsci88.com/cover/fallback/ONEPIECE.jpg'})
        })],
        meta:[]
      };
    }
  });
  const real = await realisticDetails.call('details',SERIES);
  assert.equal(real.title,'One Piece');
  assert.equal(real.author,'ODA Eiichiro');
  assert.equal(real.status,'ongoing');
  assert.deepEqual(Array.from(real.genres), ['Action','Shounen','Manga']);
  assert.equal(real.description,
    'As a child, Monkey D. Luffy dreamed of becoming the King of the Pirates.');
  assert.deepEqual(Array.from(real.altTitles), ['One Piece Alt']);
  assert.equal(real.cover,'https://temp.compsci88.com/cover/fallback/ONEPIECE.jpg');
  assert.equal(realisticDetails.calls.length,1,'series parsing must not issue extra requests');

  // On older templates without linked tags, read the site's explicit
  // label and comma-separated category names; never invent genre labels.
  const fallbackDetails = runtime({
    http() {return 'NO_LINKS';},
    dom(html,spec) {
      assert(spec.rows.fields.label==='strong');
      return {
        title:[item('Romance Series')],
        rows:[
          item('Tags(s): Romance, Fantasy, Romance',{}, {label:item('Tags(s):')}),
          item('Type: Manhwa',{}, {label:item('Type:')}),
          item('Author(s): Example Author',{}, {label:item('Author(s):')}),
          item('Status: Complete',{}, {label:item('Status:')})
        ],
        tagLinks:[],typeLinks:[],description:[],
        poster:[],meta:[]
      };
    }
  });
  const fallback = await fallbackDetails.call('details',SERIES);
  assert.deepEqual(Array.from(fallback.genres),['Romance','Fantasy','Manhwa']);
  assert.equal(fallback.author,'Example Author');
  assert.equal(fallback.status,'completed');
  assert.equal(fallbackDetails.calls.length,1);

  const chapterList = await r.call('chapters',SERIES);
  assert.equal(chapterList.length,2);
  assert.equal(chapterList[0].id,CH1);
  assert.equal(chapterList[0].number,1);
  assert.equal(chapterList[0].date,'2024-09-07T17:04:15.717343Z');
  assert.equal(chapterList[1].date,'2026-10-29T20:05:15.069Z');
  assert.equal(chapterList[1].scanlator,'Official');
  assert(r.calls.some(x=>x.url===BASE+'/series/series-42/full-chapter-list'));

  const pages = await r.call('pages',CH1);
  assert.equal(pages.length,3);
  assert.equal(pages[0].index,0);
  assert.equal(pages[0].imageUrl,'https://hot.planeptune.us/manga/One-Piece/0001-001.png');
  assert.equal(pages[1].index,1);
  assert.equal(pages[0].headers.Referer,BASE+'/');
  assert.equal(pages[1].imageUrl,'https://weebcentral.com/images/page-lazy.jpg');
  assert.equal(pages[2].imageUrl,'https://cdn.weebcentral.com/images/page-2.jpg');

  assert.equal(popular.items[0].coverDiagnostic.coverFound, true);
  // Public offline HTML fixtures show <source> WebP and <img> JPEG.
  // Prefer the JPG fallback for iOS 12 instead of unsupported WebP.
  const realCover = runtime({
    http() {return 'COVERS';},
    dom(html,spec) {
      assert(spec.items);
      return {items:[item('',{href:'/series/series-42/alpha'}, {
        title:item('Alpha'),
        source:item('',{srcset:'https://temp.compsci88.com/cover/small/ABC.webp'}),
        image:item('',{src:'https://temp.compsci88.com/cover/fallback/ABC.jpg'})
      })],next:[]};
    }
  });
  const coverResult = await realCover.call('popular',1);
  assert.equal(coverResult.items[0].cover,
    'https://temp.compsci88.com/cover/fallback/ABC.jpg');
  assert.equal(coverResult.items[0].coverDiagnostic.coverFound,true);
  assert.equal(coverResult.items[0].coverDiagnostic.outputClass,'permitted-https');
  assert.equal(popular.items[0].coverDiagnostic.outputClass, 'permitted-https');
  // Real iOS 12.5.8 diagnostic (2026-11-04): all 62 public chapter
  // images point to official.lowee.us. This is the same source.pages
  // contract used by online reading and offline download preparation.
  // No image bytes are requested by these fixture-based tests.
  const observedCDN = runtime({
    http(url) {
      assert.equal(url,CH1+'/images?is_prev=False&reading_style=long_strip');
      return 'LOWEE_HTML';
    },
    dom(html,spec) {
      assert.equal(html,'LOWEE_HTML');
      assert.equal(spec.images.selector,
        'section#chapter-images > img, section[x-data*="scroll"] > img');
      return {images:Array.from({length:62},(_,i)=>item('',{
        src:'https://official.lowee.us/manga/chapter/'+String(i+1).padStart(3,'0')+'.jpg'
      }))};
    }
  });
  const observedPages = await observedCDN.call('pages',CH1);
  assert.equal(observedPages.length,62);
  assert.equal(observedPages[0].index,0);
  assert.equal(observedPages[61].index,61);
  assert.equal(observedPages[0].imageUrl,
    'https://official.lowee.us/manga/chapter/001.jpg');
  assert.equal(observedPages[61].imageUrl,
    'https://official.lowee.us/manga/chapter/062.jpg');
  assert.equal(observedPages[0].headers.Referer,BASE+'/');
  assert.equal(observedCDN.calls.length,1,'only the chapter HTML GET is permitted in the parser');

  // Exact-host policy: do not allow subdomains, lookalikes or HTTP URLs.
  const impostor = runtime({
    http() {return 'SPOOFED_CDN';},
    dom(html,spec) {
      assert(spec.images);
      return {images:[
        item('',{src:'https://official.lowee.us/legit.jpg'}),
        item('',{src:'https://official.lowee.us.malicious.invalid/unsafe.jpg?token=SECRET'}),
        item('',{src:'https://cdn.official.lowee.us/unsafe.jpg'}),
        item('',{src:'http://official.lowee.us/unsafe.jpg'})
      ]};
    }
  });
  const impostorResult = await impostor.call('pages',CH1);
  assert(impostorResult.__sourceError);
  assert(impostorResult.__sourceError.includes('Images parsed: 4'));
  assert(impostorResult.__sourceError.includes('official.lowee.us.malicious.invalid'));
  assert(impostorResult.__sourceError.includes('cdn.official.lowee.us'));
  assert(!impostorResult.__sourceError.includes('SECRET'));
  assert(!impostorResult.__sourceError.includes('/unsafe.jpg'));
  assert.equal(impostor.calls.length,1);

  // Foreign CDN is recorded as HOSTNAME ONLY and never fetched; if any
  // image is blocked, do not return a partial chapter (offline integrity).
  const external = runtime({
    http() { return 'FOREIGN_PAGE'; },
    dom(html, spec) {
      assert(spec.images);
      return {images: [
        item('',{src:'https://weebcentral.com/images/ok.jpg'}),
        item('',{src:'https://images.example-cdn.invalid/secret.jpg?token=PRIVATE'}),
        item('',{src:'https://images.example-cdn.invalid/again.jpg?token=ALSO_PRIVATE'}),
        item('',{src:'http://unsafe.example/page.jpg'})
      ]};
    }
  });
  const blockedPage = await external.call('pages', CH1);
  assert(blockedPage.__sourceError.includes('images.example-cdn.invalid'));
  assert(blockedPage.__sourceError.includes('Images parsed: 4'));
  assert(!blockedPage.__sourceError.includes('PRIVATE'));
  assert(!blockedPage.__sourceError.includes('/secret.jpg'));
  assert(!blockedPage.__sourceError.includes('http://unsafe.example'));
  assert.equal(external.calls.length,1);
  const missing = runtime({
    http() {return 'PLACEHOLDER_ONLY';},
    dom() {return {images:[item('',{src:'data:image/gif;base64,AA=='})]};}
  });
  const missingURL = await missing.call('pages', CH1);
  assert(missingURL.__sourceError.includes('No usable HTTPS image URL'));
  const empty = runtime({
    http() {return 'EMPTY';},
    dom() {return {images:[]};}
  });
  const emptyResult = await empty.call('pages',CH1);
  assert(emptyResult.__sourceError.includes('no direct chapter images found'));
  assert(emptyResult.__sourceError.includes('scroll sections=0'));
  // A container can be found but its images may be nested rather than direct
  // children; this is a diagnostic, NOT permission to scrape unrelated imgs.
  const nestedOnly = runtime({
    http() {return 'NESTED';},
    dom(html,spec) {
      assert.equal(spec.images.selector,
        'section#chapter-images > img, section[x-data*="scroll"] > img');
      return {
        images:[], scrollSections:[item()], nestedImages:[item()],
        allImages:[item(),item()]
      };
    }
  });
  const nestedResult = await nestedOnly.call('pages',CH1);
  assert(nestedResult.__sourceError.includes('scroll sections=1'));
  assert(nestedResult.__sourceError.includes('nested images=1'));
  assert(nestedResult.__sourceError.includes('document images=2'));
  assert.equal(nestedOnly.calls.length,1,'diagnostics must use same HTML response only');
  // A selector regression must never restore Jsoup [attr~=regex].
  assert.equal(script.includes('section[x-data~=scroll] > img'),false);
  const foreignCovers = runtime({
    http() {return 'COVER_HTML';},
    dom(html, spec) {
      assert(spec.items);
      return {items:[item('',{href:'/series/series-42/alpha'}, {
        title:item('Alpha'), source:item('',{srcset:'https://images.example-cdn.invalid/a.jpg?token=PRIVATE 1x'})
      })],next:[]};
    }
  });
  const coverPage = await foreignCovers.call('popular',1);
  assert.equal(coverPage.items[0].cover,null);
  assert.equal(coverPage.items[0].coverDiagnostic.outputClass,'host-not-allowed');
  assert(coverPage.items[0].coverDiagnostic.kinds.includes(
    'image-hostname=images.example-cdn.invalid'));
  assert(!JSON.stringify(coverPage.items[0].coverDiagnostic).includes('PRIVATE'));
  const count = r.calls.length;
  assert((await r.call('details','https://weebcentral.com.evil.example/series/123/x')).__sourceError);
  assert((await r.call('chapters','../unsafe')).__sourceError);
  assert((await r.call('pages','http://weebcentral.com/chapters/1')).__sourceError);
  assert((await r.call('pages','https://weebcentral.com/logout')).__sourceError);
  assert.equal(r.calls.length,count,'invalid paths must not trigger requests');

  const denied = runtime({
    http() { return {status:403,ok:false,body:'DENIED'}; },
    dom() { throw Error('must not parse a blocked response'); }
  });
  assert((await denied.call('popular',1)).__sourceError.includes('403'));
  assert.equal(denied.calls.length,1,'no retries on 403');
  const redirected = runtime({
    http() { return {finalURL:'https://external.example/',body:'irrelevant'}; },
    dom() { throw Error('should not parse cross-site response'); }
  });
  assert((await redirected.call('popular',1)).__sourceError);
  assert.equal(redirected.calls.length,1);

  console.log('PASS WeebCentral offline: 6 API methods, 2 discovery methods, pagination, URLs, typed DTO, CDN fail-closed, HTTP errors');
}
main().catch(e => { console.error(e); process.exitCode = 1; });
