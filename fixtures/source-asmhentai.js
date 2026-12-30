// WebReader source adapter. Site routes and markup informed by Keiyoushi's
// AsmHentai and GalleryAdults adapters (Apache-2.0).
var source = (function () {
  "use strict";

  var origin = "https://asmhentai.com";
  var allowedURL = /^https:\/\/([a-z0-9-]+\.)*asmhentai\.com\//i;
  var galleryLink = /^https:\/\/(?:www\.)?asmhentai\.com\/(?:g|gallery)\/([1-9][0-9]*)\/?(?:[?#].*)?$/i;
  var nextPage = ".pagination li.active + li:not(.disabled) a, a[rel='next']";
  var challengeSelector = "#challenge-form, #cf-challenge-running, #cf-wrapper";
  var imageFields = { image: "img" };
  var tagLink = /^https:\/\/(?:www\.)?asmhentai\.com\/tag\/([^/?#]+)\/?(?:[?#].*)?$/i;
  var tagSlugPattern = /^[a-z0-9][a-z0-9_-]{0,119}$/i;
  var tagBrowsePages = 5; // Matches the AsmHentai tag catalog range used by Keiyoushi.
  var tagIndexPageSize = 40;
  var tagCatalog = null;
  var tagCatalogWaiters = [];

  function fail(done, message) {
    done({ __sourceError: message });
  }

  function decode(raw, done, use) {
    try {
      use(JSON.parse(raw));
    } catch (error) {
      fail(done, "Resposta inválida da fonte.");
    }
  }

  function request(path, done, use, form, referer) {
    var req = { url: origin + path, method: form ? "POST" : "GET" };
    if (form) {
      req.headers = {
        "Content-Type": "application/x-www-form-urlencoded; charset=utf-8",
        "X-Requested-With": "XMLHttpRequest",
        "Referer": referer,
        "Origin": origin
      };
      req.body = form;
    }

    Native.httpRequest(JSON.stringify(req), function (raw) {
      decode(raw, done, function (res) {
        if (!res.ok || res.status < 200 || res.status >= 300 ||
            typeof res.body !== "string" || !res.body) {
          return fail(done, "Falha ao acessar AsmHentai" +
            (res.status ? " (HTTP " + res.status + ")" : "") + ".");
        }
        var base = res.finalURL || req.url;
        if (!allowedURL.test(base)) return fail(done, "Redirecionamento inesperado.");
        use(res.body, base);
      });
    });
  }

  function select(html, specs, done, use) {
    Native.htmlSelect(html, JSON.stringify(specs), function (raw) {
      decode(raw, done, function (parsed) {
        if (!parsed.results) return fail(done, "Não foi possível ler o HTML de AsmHentai.");
        use(parsed.results);
      });
    });
  }

  function attr(node, name) {
    return node && node.attrs && node.attrs[name] || "";
  }

  function text(node) {
    return node && node.text || "";
  }

  function resolve(base, value) {
    if (!value) return null;
    var url = Native.resolveUrl(base, value);
    return allowedURL.test(url) ? url : null;
  }

  function image(node, base) {
    var names = ["data-src", "data-original", "data-lazy-src", "src"];
    for (var i = 0; i < names.length; i += 1) {
      var url = resolve(base, attr(node, names[i]));
      if (url) return url;
    }
    return null;
  }

  function galleryID(value) {
    var input = String(value || "");
    return /^[1-9][0-9]{0,14}$/.test(input) ? input : null;
  }

  function galleryPath(id) {
    return "/g/" + id + "/";
  }

  function list(path, page, allowEmpty, done) {
    var pageNumber = Math.max(1, Number(page) || 1);
    var url = path + (path.indexOf("?") === -1 ? "?" : "&") + "page=" + pageNumber;
    request(url, done, function (html, base) {
      select(html, {
        cards: { selector: ".preview_item", fields: {
          link: ".image a", title: ".caption", cover: ".image img"
        } },
        next: { selector: nextPage },
        challenge: { selector: challengeSelector }
      }, done, function (dom) {
        if (dom.challenge.length) return fail(done, "O site pediu uma verificação no navegador.");
        var seen = Object.create(null);
        var items = [];
        dom.cards.forEach(function (card) {
          var fields = card.fields;
          var href = resolve(base, attr(fields.link, "href"));
          var match = href && href.match(galleryLink);
          var id = match && galleryID(match[1]);
          var title = text(fields.title) || attr(fields.cover, "alt") || attr(fields.link, "title");
          if (!id || !title || seen[id]) return;
          seen[id] = true;
          items.push({ id: id, title: title, cover: image(fields.cover, base), url: origin + galleryPath(id) });
        });
        if (!items.length && (dom.cards.length || !allowEmpty && pageNumber === 1)) {
          return fail(done, "O catálogo de AsmHentai não apareceu no formato esperado.");
        }
        done({ items: items, hasNextPage: items.length > 0 && dom.next.length > 0 });
      });
    });
  }

  function defaultTagSlug(name) {
    return name.toLowerCase().replace(/ /g, "-");
  }

  function makeIndexedTag(node, base) {
    var href = resolve(base, attr(node, "href"));
    var match = href && href.match(tagLink);
    var slug = match && match[1];
    if (!slug || !tagSlugPattern.test(slug)) return null;

    var name = text(node).trim();
    var counter = text(node.fields.count).trim();
    var count = null;
    var digits = counter.replace(/[(),.\s]/g, "");
    if (/^[0-9]{1,9}$/.test(digits) && name.slice(-counter.length) === counter) {
      name = name.slice(0, -counter.length).trim();
      count = Number(digits);
    }
    name = name.replace(/\s+/g, " ");
    if (!name || /[|,\x00-\x1f\x7f]/.test(name)) return null;

    // Retain the display name for multi-tag search and the site slug when
    // its spelling differs. Both survive WebReader's saved filters.
    var term = "tag:" + name + (slug === defaultTagSlug(name) ? "" : "|" + slug);
    if (term.length > 178) return null;
    return { term: term, name: name, namespace: "Tag", count: count };
  }

  function fetchTagPage(page, done) {
    request("/tags/popular/?page=" + page, done, function (html, base) {
      select(html, {
        tags: { selector: ".tags_page .tags a.tag", fields: {
          count: ".count, .tag_count, .tag-count, .badge, sup, small, span"
        } },
        next: { selector: nextPage },
        challenge: { selector: challengeSelector }
      }, done, function (dom) {
        if (dom.challenge.length) return fail(done, "O site pediu uma verificação no navegador.");
        var tags = dom.tags.map(function (node) { return makeIndexedTag(node, base); }).filter(Boolean);
        if (!tags.length) return fail(done, "A lista de tags do AsmHentai não apareceu no formato esperado.");
        done({ items: tags, hasNextPage: dom.next.length > 0 });
      });
    });
  }

  function loadTagCatalog(done) {
    if (tagCatalog && tagCatalog.expires > Date.now()) return done(tagCatalog.items);
    tagCatalogWaiters.push(done);
    if (tagCatalogWaiters.length > 1) return;

    function finish(items) {
      if (Array.isArray(items)) {
        tagCatalog = { items: items, expires: Date.now() + 10 * 60 * 1000 };
      }
      var waiters = tagCatalogWaiters;
      tagCatalogWaiters = [];
      waiters.forEach(function (callback) { callback(items); });
    }

    var items = [];
    var seen = Object.create(null);
    function fetchPage(page) {
      fetchTagPage(page, function (result) {
        if (result.__sourceError) return finish(result);
        var added = false;
        result.items.forEach(function (entry) {
          if (seen[entry.term]) return;
          seen[entry.term] = true;
          items.push(entry);
          added = true;
        });
        if (added && result.hasNextPage && page < tagBrowsePages) return fetchPage(page + 1);
        items.sort(function (a, b) { return a.name.localeCompare(b.name); });
        finish(items);
      });
    }
    fetchPage(1);
  }

  function foldTag(value) {
    return value.toLowerCase().normalize("NFD").replace(/[\u0300-\u036f]/g, "");
  }

  function tagIndex(scope, initial, query, offset, done) {
    if (scope !== "tags" && scope !== "tag") return done({ items: [], nextOffset: null });
    var prefix = String(initial || "").toLowerCase();
    var term = foldTag(String(query || "").trim());
    var start = Math.max(0, Math.floor(Number(offset)) || 0);
    loadTagCatalog(function (catalog) {
      if (catalog.__sourceError) return done(catalog);
      var matching = catalog.filter(function (tag) {
        var name = foldTag(tag.name);
        if (term) return name.indexOf(term) !== -1;
        if (prefix === "123") return !/^[a-z]/.test(name);
        return !prefix || name.indexOf(prefix) === 0;
      });
      var end = start + tagIndexPageSize;
      done({ items: matching.slice(start, end), nextOffset: end < matching.length ? end : null });
    });
  }

  function selectedTags(filters) {
    if (!filters || !Array.isArray(filters.includedTags)) return [];
    return filters.includedTags.slice(0, 12).map(function (term) {
      if (typeof term !== "string" || term.length > 178 || term.indexOf("tag:") !== 0) return null;
      var parts = term.slice(4).split("|");
      var name = parts[0].trim();
      if (!name || /[,\x00-\x1f\x7f]/.test(name) || parts.length > 2) return null;
      var slug = parts[1] || defaultTagSlug(name);
      return { name: name, slug: tagSlugPattern.test(slug) ? slug : null };
    }).filter(Boolean);
  }

  function withGallery(value, specs, done, use) {
    var id = galleryID(value);
    if (!id) return fail(done, "Identificador de galeria inválido.");
    request(galleryPath(id), done, function (html, base) {
      select(html, specs, done, function (dom) { use(id, dom, base, html); });
    });
  }

  function galleryDetails(value, done) {
    withGallery(value, {
      title: { selector: ".book_page h1" },
      alt: { selector: ".book_page h1 + h2, .book_page .subtitle" },
      cover: { selector: ".book_page .cover img, .cover img" },
      tags: { selector: ".book_page .tags .tag_list a", fields: { name: ".tag" } }
    }, done, function (id, dom, base) {
      var title = text(dom.title[0]);
      if (!title) return fail(done, "Os detalhes da galeria não estão disponíveis.");
      var alternate = text(dom.alt[0]);
      var tags = [];
      dom.tags.forEach(function (tag) {
        var name = text(tag.fields.name);
        if (name && tags.indexOf(name) === -1) tags.push(name);
      });
      done({
        id: id, title: title, altTitles: alternate && alternate !== title ? [alternate] : [],
        cover: image(dom.cover[0], base), status: "completed", genres: tags,
        url: origin + galleryPath(id)
      });
    });
  }

  function pageImages(nodes, base) {
    return nodes.map(function (node) {
      var thumb = image(node.fields.image, base);
      // The numbered thumbnails and originals are served from the same directory.
      var name = thumb && thumb.match(/\/([1-9][0-9]*)t\.(jpe?g|png|gif|webp|bmp)(?=\?|#|$)/i);
      if (!name) return null;
      return {
        number: Number(name[1]),
        url: thumb.replace(name[0], "/" + name[1] + "." + name[2])
      };
    }).filter(Boolean);
  }

  function completePages(images, expected, referer, done) {
    var byNumber = Object.create(null);
    images.forEach(function (item) { byNumber[item.number] = item.url; });
    var count = expected || Object.keys(byNumber).length;
    if (!count) return fail(done, "Nenhuma página foi encontrada nesta galeria.");
    var pages = [];
    for (var i = 1; i <= count; i += 1) {
      if (!byNumber[i]) return fail(done, "A fonte retornou uma lista de páginas incompleta.");
      pages.push({ index: i - 1, imageUrl: byNumber[i], headers: { Referer: referer } });
    }
    done(pages);
  }

  function embeddedImages(html, dom, base, loadID, dir) {
    var match = html.match(/\$\.parseJSON\(\s*'([^']+)'\s*\)/);
    var cover = image(dom.cover[0], base);
    var server = attr(dom.server[0], "value");
    if (!match || (!cover && !/^[0-9]+$/.test(server)) ||
        !/^[A-Za-z0-9_-]+$/.test(loadID) || !/^[A-Za-z0-9_-]+$/.test(dir)) return [];
    var entries;
    try {
      entries = JSON.parse(match[1]);
    } catch (error) {
      return [];
    }
    if (!entries || Array.isArray(entries) || typeof entries !== "object") return [];
    var host = /^[0-9]+$/.test(server) ?
      "https://m" + server + ".asmhentai.com" : cover.match(/^https:\/\/[^/]+/i)[0];
    var formats = { j: "jpg", p: "png", b: "bmp", g: "gif", w: "webp" };
    return Object.keys(entries).filter(function (key) {
      return /^[1-9][0-9]{0,3}$/.test(key) && typeof entries[key] === "string" &&
        Object.prototype.hasOwnProperty.call(formats, entries[key].split(",")[0]);
    }).map(function (key) {
      var ext = formats[entries[key].split(",")[0]];
      return { number: Number(key), url: host + "/" + dir + "/" + loadID + "/" + key + "." + ext };
    });
  }

  function contiguous(images, expected) {
    var numbers = Object.create(null);
    images.forEach(function (item) { numbers[item.number] = true; });
    var max = expected || Object.keys(numbers).length;
    for (var i = 1; i <= max; i += 1) if (!numbers[i]) return false;
    return max > 0 && max <= 1500;
  }

  function galleryPages(value, done) {
    withGallery(value, {
      images: { selector: ".preview_thumb a", fields: imageFields },
      chapters: { selector: ".book_page .pages h3" },
      total: { selector: "input#t_pages" },
      load: { selector: "input#load_id" },
      dir: { selector: "input#load_dir" },
      server: { selector: "input#load_server" },
      cover: { selector: ".book_page .cover img, .cover img" },
      token: { selector: "meta[name='csrf-token']" }
    }, done, function (id, dom, base, html) {
      var label = text(dom.chapters[0]).match(/:\s*([0-9]+)\b/);
      var rawTotal = attr(dom.total[0], "value") || (label ? label[1] : "");
      var expected = /^[1-9][0-9]*$/.test(rawTotal) ? Number(rawTotal) : null;
      if (expected > 1500) return fail(done, "A galeria excede o limite de páginas.");
      var images = pageImages(dom.images, base);
      var referer = origin + galleryPath(id);
      var loadID = attr(dom.load[0], "value");
      var dir = attr(dom.dir[0], "value");
      var token = attr(dom.token[0], "content");
      var embedded = embeddedImages(html, dom, base, loadID, dir);
      if (contiguous(embedded, expected)) return completePages(embedded, expected, referer, done);
      if (!expected || contiguous(images, expected)) return completePages(images, expected, referer, done);
      if (!loadID || !dir || !dom.images.length) {
        return fail(done, "A fonte não forneceu os dados das páginas restantes.");
      }

      var form = "id=" + encodeURIComponent(loadID) + "&dir=" + encodeURIComponent(dir) +
        "&visible_pages=" + dom.images.length + "&t_pages=" + expected + "&type=2";
      if (token) form += "&_token=" + encodeURIComponent(token);
      request("/inc/thumbs_loader.php", done, function (html, responseURL) {
        select(html, { images: { selector: "a", fields: imageFields } }, done, function (more) {
          completePages(images.concat(pageImages(more.images, responseURL)), expected, referer, done);
        });
      }, form, referer);
    });
  }

  return {
    metadata: function () {
      return { id: "kei.asmhentai.all", name: "AsmHentai", lang: "all", version: "1.1.0" };
    },
    filterOptions: function () {
      return {
        tags: [], types: ["Todos"], statuses: ["Todos"], sorts: ["Popularity", "Latest Updates"],
        supportsTagIndex: true, supportsTagExclusions: false
      };
    },
    tagIndex: tagIndex,
    popular: function (page, done) {
      list("/", page, false, done);
    },
    search: function (query, page, filters, done) {
      var term = String(query || "").trim();
      var tags = selectedTags(filters);
      if (!term && !tags.length) return list("/", page, false, done);
      if (galleryID(term)) {
        if (page > 1) return done({ items: [], hasNextPage: false });
        return galleryDetails(term, function (result) {
          done(result.__sourceError ? result : { items: [result], hasNextPage: false });
        });
      }
      if (!term && tags.length === 1 && tags[0].slug) {
        var sort = filters.sort === "Popularity" ? "/popular/" : "/";
        return list("/tag/" + tags[0].slug + sort, page, true, done);
      }
      var terms = tags.map(function (tag) { return tag.name; });
      if (term) terms = terms.concat(term.split(","));
      var encoded = terms.map(function (part) {
        return part.trim().split(/\s+/).map(encodeURIComponent).join("+");
      }).join(",");
      list("/search/?q=" + encoded, page, true, done);
    },
    details: galleryDetails,
    chapters: function (mangaID) {
      var id = galleryID(mangaID);
      if (!id) return { __sourceError: "Identificador de galeria inválido." };
      return [{ id: id, name: "Galeria", number: 1, url: origin + galleryPath(id) }];
    },
    pages: galleryPages
  };
}());
