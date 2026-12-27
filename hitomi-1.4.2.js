var source = (function () {
  var site = "https://hitomi.la";
  var cdnDomain = "gold-usergeneratedcontent.net";
  var metadataHost = "https://ltn." + cdnDomain;

  function galleryId(query) {
    var value = String(query).trim();
    if (/^[1-9]\d{0,9}$/.test(value)) return value;

    var match = /^https?:\/\/(?:www\.)?hitomi\.la\/(?:galleries|reader|manga|doujinshi|cg|gamecg|anime|imageset)\/(?:[^/?#\s]+-)?([1-9]\d{0,9})\.html(?:[?#].*)?$/i.exec(value);
    return match ? match[1] : null;
  }

  function readerURL(id) {
    return site + "/reader/" + id + ".html";
  }

  function requestText(url, referer, done) {
    Native.httpRequest(JSON.stringify({
      method: "GET",
      url: url,
      headers: { Referer: referer }
    }), function (raw) {
      var response;
      try {
        response = JSON.parse(raw);
      } catch (_) {
        done("Resposta HTTP inválida.", null);
        return;
      }
      if (!response || !response.ok || response.status < 200 ||
          response.status >= 300 || typeof response.body !== "string") {
        done(response && response.status ? "HTTP " + response.status + " no Hitomi." :
          "Falha ao conectar ao Hitomi.", null);
        return;
      }
      done(null, response.body);
    });
  }

  function gallery(id, done) {
    requestText(metadataHost + "/galleries/" + id + ".js", site + "/", function (error, body) {
      if (error) {
        done(error, null);
        return;
      }

      var data;
      try {
        data = JSON.parse(body.replace(/^\uFEFF?\s*var\s+galleryinfo\s*=\s*/, "")
          .replace(/;\s*$/, ""));
      } catch (_) {
        done("O formato dos dados da galeria mudou.", null);
        return;
      }

      if (!data || ((!Array.isArray(data.files) || !data.files.length) && data.type !== "anime")) {
        done("A galeria não retornou páginas.", null);
        return;
      }
      done(null, data);
    });
  }

  function title(data, id) {
    return data.title || data.japanese_title || ("Galeria " + id);
  }

  function coverURL(data) {
    var first = Array.isArray(data.files) ? data.files[0] : null;
    var hash = first && first.hash;
    if (typeof hash !== "string" || !/^[a-f0-9]{64}$/i.test(hash)) return null;

    hash = hash.toLowerCase();
    return "https://tn." + cdnDomain + "/webpbigtn/" +
      hash.slice(-1) + "/" + hash.slice(-3, -1) + "/" + hash + ".webp";
  }

  function summary(data, id) {
    return {
      id: id,
      title: title(data, id),
      cover: coverURL(data),
      tags: galleryTags(data),
      url: readerURL(id)
    };
  }

  function imageRouting(body) {
    var path = /\bb\s*:\s*['"]([0-9]+\/)['"]/.exec(body);
    var defaultServer = /\bvar\s+o\s*=\s*([01])\s*;/.exec(body);
    var overrideServer = /\bo\s*=\s*([01])\s*;/.exec(
      body.slice(body.lastIndexOf("case"))
    );
    if (!path || !defaultServer) return null;

    var buckets = Object.create(null);
    var entry = /\bcase\s+(\d+)\s*:/g;
    var match;
    while ((match = entry.exec(body)) !== null) {
      if (!overrideServer || Number(match[1]) > 4095) return null;
      buckets[Number(match[1])] = Number(overrideServer[1]);
    }
    return { path: path[1], defaultServer: Number(defaultServer[1]), buckets: buckets };
  }

  function fail(done, message) {
    done({ __sourceError: message });
  }


  var pageSize = 8;
  var maxIndexBytes = 8 * 1024 * 1024;
  var typeNames = {
    "Doujinshi": "doujinshi", "Manga": "manga", "Game CG": "gamecg",
    "Artist CG": "artistcg", "Image Set": "imageset", "Anime": "anime"
  };
  var quickTags = {
    "Tomgirl": "male:tomgirl", "Full Color": "tag:full color",
    "Crossdressing": "male:crossdressing", "Gender Bender": "tag:gender bender",
    "Romance": "tag:romance", "Comedy": "tag:comedy",
    "Fantasy": "tag:fantasy", "Parody": "tag:parody"
  };
  var rankings = {
    "Popular Hoje": "today", "Popular Semana": "week",
    "Popular Mes": "month", "Popular Ano": "year"
  };
  var languages = {
    portuguese: "Português", english: "Inglês", japanese: "Japonês",
    spanish: "Espanhol", chinese: "Chinês", korean: "Coreano",
    french: "Francês", german: "Alemão", russian: "Russo",
    italian: "Italiano", thai: "Tailandês", vietnamese: "Vietnamita"
  };
  var namespaces = ["type", "language", "tag", "male", "female", "artist", "group", "series", "character"];
  var aliases = { parody: "series", circle: "group", lang: "language", genre: "tag" };
  var searchCache = null;
  var indexVersion = null;

  function own(map, key) {
    return Object.prototype.hasOwnProperty.call(map, key);
  }

  function galleryTags(data) {
    return Array.isArray(data.tags) ? data.tags.filter(function (item) {
      return item && typeof item.tag === "string";
    }).map(function (item) { return item.tag; }) : [];
  }

  function indexResponse(path, range, missingIsEmpty, done) {
    var headers = { Referer: site + "/" };
    if (range) headers.Range = "bytes=" + range[0] + "-" + range[1];
    Native.httpRequest(JSON.stringify({
      method: "GET", url: metadataHost + "/" + path, headers: headers
    }), function (raw) {
      var response;
      try {
        response = JSON.parse(raw);
      } catch (_) {
        done("Resposta inválida do índice do Hitomi.");
        return;
      }
      if (response && ((response.status === 404 && missingIsEmpty) ||
          (response.status === 416 && range && range[0] > 0))) {
        done(null, new Uint8Array(0), null);
        return;
      }
      var expectedStatus = range ? 206 : 200;
      if (!response || !response.ok || response.status !== expectedStatus ||
          typeof response.body !== "string") {
        done(response && response.status ? "HTTP " + response.status + " no índice do Hitomi." :
          "Falha de rede no índice do Hitomi.");
        return;
      }
      var bytes;
      try {
        var maximum = range ? range[1] - range[0] + 1 : maxIndexBytes;
        if (response.body.length > 4 * Math.ceil(maximum / 3)) throw new Error();
        bytes = indexBytes(response.body);
        if (bytes.length > maximum) throw new Error();
      } catch (_) {
        done("O índice do Hitomi excedeu o tamanho esperado ou retornou dados inválidos.");
        return;
      }
      var received = response.headers || {};
      var key = Object.keys(received).filter(function (name) {
        return name.toLowerCase() === "content-range";
      })[0];
      var contentRange = /^bytes (\d+)-(\d+)\/(\d+|\*)$/i.exec(received[key] || "");
      if (range && contentRange && (Number(contentRange[1]) !== range[0] ||
          Number(contentRange[2]) !== range[0] + bytes.length - 1)) {
        done("O Hitomi retornou um intervalo inesperado.");
        return;
      }
      done(null, bytes, contentRange);
    });
  }

  function galleryIds(bytes, offset) {
    if ((bytes.length - offset) % 4 !== 0) throw new Error("Índice com tamanho inválido.");
    var ids = new Uint32Array((bytes.length - offset) / 4);
    for (var i = 0; i < ids.length; i += 1) {
      var p = offset + i * 4;
      ids[i] = uint32(bytes, p);
      if (!ids[i]) throw new Error("ID inválido no índice.");
    }
    return ids;
  }

  function uint32(bytes, position) {
    if (position + 4 > bytes.length) throw new Error("Índice incompleto.");
    return bytes[position] * 16777216 + bytes[position + 1] * 65536 +
      bytes[position + 2] * 256 + bytes[position + 3];
  }

  function readIds(path, range, missingIsEmpty, done) {
    indexResponse(path, range, missingIsEmpty, function (error, bytes, received) {
      if (error) { done(error); return; }
      var ids;
      try { ids = galleryIds(bytes, 0); }
      catch (_) { done("O Hitomi retornou um índice de galerias inválido."); return; }
      done(null, ids, received);
    });
  }

  function showIds(ids, hasNext, done) {
    var values = Array.prototype.map.call(ids, function (id) { return String(id); });
    loadIndexGalleries(values, hasNext, done);
  }

  function browseIndex(path, page, missingIsEmpty, done) {
    var start = (page - 1) * pageSize * 4;
    readIds(path, [start, start + pageSize * 4 - 1], missingIsEmpty, function (error, ids, range) {
      if (error) { fail(done, error); return; }
      var hasNext = range && range[3] !== "*"
        ? start + ids.length * 4 < Number(range[3])
        : ids.length === pageSize;
      showIds(ids, hasNext, done);
    });
  }

  function baseIndex(language, ranking) {
    return ranking ? "popular/" + ranking + "-" + language + ".nozomi" :
      "index-" + language + ".nozomi";
  }

  function termIndex(term, language) {
    var p = term.indexOf(":");
    if (p < 0) return null;
    var ns = term.slice(0, p);
    var value = term.slice(p + 1);
    if (ns === "language") return baseIndex(encodeURIComponent(value), null);
    if (ns === "male" || ns === "female") {
      return "tag/" + ns + ":" + encodeURIComponent(value) + "-" + language + ".nozomi";
    }
    return ns + "/" + encodeURIComponent(value) + "-" + language + ".nozomi";
  }

  function normalizeTerm(input) {
    var value = input.trim().toLowerCase().replace(/_/g, " ").replace(/\s+/g, " ");
    var p = value.indexOf(":");
    if (p < 0) return value === "tomgirl" ? quickTags.Tomgirl : value;
    var ns = value.slice(0, p);
    ns = own(aliases, ns) ? aliases[ns] : ns;
    var term = value.slice(p + 1).trim();
    if (namespaces.indexOf(ns) < 0 || !term || term.length > 160 || /[\u0000-\u001f\u007f]/.test(term)) {
      throw new Error("Filtro inválido: " + value);
    }
    if (ns === "language") {
      var locales = { "pt": "portuguese", "pt-br": "portuguese", "en": "english",
        "ja": "japanese", "jp": "japanese", "es": "spanish" };
      term = own(locales, term) ? locales[term] : term;
    }
    if (ns === "type") term = term.replace(/ /g, "");
    return ns + ":" + term;
  }

  function parseSearch(query, filters) {
    if (query.length > 400) throw new Error("A consulta aceita até 400 caracteres.");
    var positive = [];
    var negative = [];
    var pendingOr = false;
    var tokens = query.match(/(?:[^"\s]+|"[^"]*")+/g) || [];
    if (query.split('"').length % 2 === 0) throw new Error("Feche as aspas da consulta.");
    tokens.forEach(function (token) {
      if (token.toLowerCase() === "or") {
        if (!positive.length || pendingOr) throw new Error("Use OR entre dois filtros de inclusão.");
        pendingOr = true;
        return;
      }
      var excluded = token.charAt(0) === "-";
      var term = normalizeTerm((excluded ? token.slice(1) : token).replace(/"/g, ""));
      if (!term) throw new Error("Filtro vazio.");
      if (excluded) {
        if (pendingOr) throw new Error("Use OR apenas entre filtros de inclusão.");
        negative.push(term);
      } else if (pendingOr) {
        positive[positive.length - 1].push(term);
        pendingOr = false;
      } else {
        positive.push([term]);
      }
    });
    if (pendingOr) throw new Error("O operador OR precisa de um filtro depois dele.");

    var selections = filters && !Array.isArray(filters) ? filters : {};
    function chosen(values, mapping) {
      return Array.isArray(values) ? values.filter(function (v) { return own(mapping, v); })
        .map(function (v) { return mapping[v]; }) : [];
    }
    function selectedTags(values) {
      if (!Array.isArray(values)) return [];
      return values.filter(function (value) {
        return typeof value === "string" && (own(quickTags, value) || value.indexOf(":") > 0);
      }).map(function (value) {
        return own(quickTags, value) ? quickTags[value] : normalizeTerm(value);
      });
    }
    var selectedTypes = chosen(selections.types, typeNames).map(function (type) { return "type:" + type; });
    var selectedLanguages = [];
    selectedTags(selections.includedTags).forEach(function (tag) {
      if (tag.indexOf("type:") === 0) selectedTypes.push(tag);
      else if (tag.indexOf("language:") === 0) selectedLanguages.push(tag);
      else positive.push([tag]);
    });
    if (selectedTypes.length) positive.push(selectedTypes);
    if (selectedLanguages.length) positive.push(selectedLanguages);
    negative = negative.concat(selectedTags(selections.excludedTags));
    function unique(items) { return items.filter(function (item, i) { return items.indexOf(item) === i; }); }
    positive = positive.map(function (group) { return unique(group).sort(); });
    var knownGroups = Object.create(null);
    positive = positive.filter(function (group) {
      var key = JSON.stringify(group);
      if (knownGroups[key]) return false;
      knownGroups[key] = true;
      return true;
    });
    negative = unique(negative);
    var terms = unique([].concat.apply([], positive).concat(negative));
    if (terms.length > 24) throw new Error("Combine até 24 filtros por consulta.");
    var browseCategory = typeof selections.browseCategory === "string" ? selections.browseCategory : "";
    var categoryLanguage = browseCategory.indexOf("lang-") === 0 ? browseCategory.slice(5) : "";
    var language = own(languages, categoryLanguage) ? encodeURIComponent(categoryLanguage) : "all";
    var languageGroups = positive.filter(function (group) {
      return group.length === 1 && group[0].indexOf("language:") === 0;
    });
    if (positive.some(function (group) {
      return group.some(function (term) { return term.indexOf("language:") === 0; });
    })) language = "all";
    if (languageGroups.length === 1) {
      language = encodeURIComponent(languageGroups[0][0].slice(9));
      positive = positive.filter(function (group) { return group !== languageGroups[0]; });
    }
    var categoryPeriod = browseCategory.indexOf("rank-") === 0 ? browseCategory.slice(5) : "";
    var implicitRanking = ["today", "week", "month", "year"].indexOf(categoryPeriod) >= 0
      && selections.sort !== "Recentes" ? categoryPeriod : null;
    return { positive: positive, negative: negative, language: language,
      ranking: own(rankings, selections.sort) ? rankings[selections.sort] : implicitRanking,
      ascending: selections.order === "Ascending" };
  }

  function collectSets(groups, fetch, done) {
    var terms = [].concat.apply([], groups).filter(function (term, i, items) {
      return items.indexOf(term) === i;
    });
    var next = 0;
    var remaining = terms.length;
    var sets = Object.create(null);
    var stopped = false;
    if (!remaining) { done(null, sets); return; }

    function advance() {
      if (stopped || next === terms.length) return;
      var term = terms[next];
      next += 1;
      fetch(term, function (error, ids) {
        if (stopped) return;
        if (error) { stopped = true; done(error); return; }
        // A packed bitmap gives constant-time membership with low RSS on iOS 12.
        var max = 0;
        for (var i = 0; i < ids.length; i += 1) if (ids[i] > max) max = ids[i];
        if (max > 32000000) { stopped = true; done("ID fora do intervalo esperado no Hitomi."); return; }
        var bits = new Uint8Array((max >>> 3) + 1);
        for (var j = 0; j < ids.length; j += 1) bits[ids[j] >>> 3] |= 1 << (ids[j] & 7);
        sets[term] = bits;
        remaining -= 1;
        if (!remaining) done(null, sets);
        else advance();
      });
    }

    var parallel = Math.min(3, terms.length);
    for (var i = 0; i < parallel; i += 1) advance();
  }

  function matchesBitset(bitmap, id) {
    return !!(bitmap[id >>> 3] & (1 << (id & 7)));
  }

  function serveSearch(query, page, filters, done) {
    var settings;
    try { settings = parseSearch(query, filters); }
    catch (error) { fail(done, error.message); return; }

    var base = baseIndex(settings.language, settings.ranking);
    var positive = settings.positive;
    var negative = settings.negative;
    var first = positive.length === 1 && positive[0].length === 1 ? positive[0][0] : null;
    var simple = first && first.indexOf("language:") !== 0 ? termIndex(first, settings.language) : null;
    if (!settings.ascending && !negative.length && !settings.ranking && simple) {
      browseIndex(simple, page, true, done);
      return;
    }
    if (!settings.ascending && !positive.length && !negative.length) {
      browseIndex(base, page, settings.language !== "all", done);
      return;
    }
    var cacheKey = JSON.stringify(settings);
    function output(ids) {
      var offset = (page - 1) * pageSize;
      showIds(ids.subarray(offset, offset + pageSize), ids.length > offset + pageSize, done);
    }
    if (searchCache && searchCache.key === cacheKey && searchCache.expires > Date.now()) {
      output(searchCache.ids);
      return;
    }
    var anchor = null;
    if (!settings.ranking) {
      // A single positive posting can drive pagination in catalog order.
      for (var i = 0; i < positive.length; i += 1) {
        if (positive[i].length === 1 && positive[i][0].indexOf("language:") !== 0) {
          anchor = positive[i][0];
          if (anchor.indexOf("type:") !== 0) break;
        }
      }
    }
    var groups = anchor ? positive.filter(function (group) {
      return group.length !== 1 || group[0] !== anchor;
    }) : positive;
    function fetchTerm(term, finish) {
      var path = termIndex(term, settings.language);
      if (path) readIds(path, null, true, finish);
      else readTitleTerm(term, finish);
    }
    var baseIds;
    var setData;
    var abandoned = false;
    function finish(error) {
      if (abandoned) return;
      if (error) { abandoned = true; fail(done, error); return; }
      if (!baseIds || !setData) return;
      var result = new Uint32Array(baseIds.length);
      var used = 0;
      for (var i = 0; i < baseIds.length; i += 1) {
        var id = baseIds[settings.ascending ? baseIds.length - 1 - i : i];
        if (groups.every(function (group) {
          return group.some(function (term) { return matchesBitset(setData[term], id); });
        }) && !negative.some(function (term) { return matchesBitset(setData[term], id); })) {
          result[used] = id;
          used += 1;
        }
      }
      result = result.slice(0, used);
      searchCache = { key: cacheKey, expires: Date.now() + 90000, ids: result };
      output(result);
    }
    if (anchor && termIndex(anchor, settings.language)) {
      fetchTerm(anchor, function (error, ids) { baseIds = ids; finish(error); });
    } else {
      // A title posting has no guaranteed catalogue order. Keep the base index.
      groups = positive;
      readIds(base, null, settings.language !== "all", function (error, ids) {
        baseIds = ids;
        finish(error);
      });
    }
    collectSets(groups.concat([negative]), fetchTerm, function (error, sets) {
      setData = sets;
      finish(error);
    });
  }


  // Hitomi locates title terms by the first word of a SHA-256 digest.
  // Use the standard UTF-8 digest because iOS 12 JavaScriptCore has no SubtleCrypto.
  function sha256Prefix(term) {
    var bytes = utf8Bytes(term);
    var length = (Math.floor((bytes.length + 8) / 64) + 1) * 64;
    var padded = new Uint8Array(length);
    padded.set(bytes);
    padded[bytes.length] = 128;
    var block = new DataView(padded.buffer);
    block.setUint32(length - 4, bytes.length * 8);
    var state = new Uint32Array([
      0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
      0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
    ]);
    var constants = [
      0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
      0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
      0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
      0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
      0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
      0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
      0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
      0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2
    ];
    function rotate(word, amount) { return (word >>> amount) | (word << (32 - amount)); }
    var words = new Uint32Array(64);
    for (var offset = 0; offset < length; offset += 64) {
      var i;
      for (i = 0; i < 16; i += 1) words[i] = block.getUint32(offset + i * 4);
      for (i = 16; i < 64; i += 1) {
        var x = words[i - 15], y = words[i - 2];
        var s0 = rotate(x, 7) ^ rotate(x, 18) ^ (x >>> 3);
        var s1 = rotate(y, 17) ^ rotate(y, 19) ^ (y >>> 10);
        words[i] = words[i - 16] + s0 + words[i - 7] + s1;
      }
      var a = state[0], b = state[1], c = state[2], d = state[3];
      var e = state[4], f = state[5], g = state[6], h = state[7];
      for (i = 0; i < 64; i += 1) {
        var eMix = rotate(e, 6) ^ rotate(e, 11) ^ rotate(e, 25);
        var aMix = rotate(a, 2) ^ rotate(a, 13) ^ rotate(a, 22);
        var t1 = (h + eMix + ((e & f) ^ (~e & g)) + constants[i] + words[i]) >>> 0;
        var t2 = (aMix + ((a & b) ^ (a & c) ^ (b & c))) >>> 0;
        h = g; g = f; f = e; e = (d + t1) >>> 0;
        d = c; c = b; b = a; a = (t1 + t2) >>> 0;
      }
      state[0] += a; state[1] += b; state[2] += c; state[3] += d;
      state[4] += e; state[5] += f; state[6] += g; state[7] += h;
    }
    return state[0];
  }

  function utf8Bytes(body) {
    var encoded = encodeURIComponent(body);
    var bytes = new Uint8Array(encoded.length);
    var count = 0;
    for (var i = 0; i < encoded.length; i += 1) {
      if (encoded.charAt(i) === "%") {
        bytes[count++] = parseInt(encoded.substr(i + 1, 2), 16);
        i += 2;
      } else {
        bytes[count++] = encoded.charCodeAt(i);
      }
    }
    return bytes.subarray(0, count);
  }

  function indexBytes(body) {
    if (!/^[A-Za-z0-9+/]*={0,2}$/.test(body) || body.length % 4 !== 0) return utf8Bytes(body);

    var alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    var bytes = new Uint8Array(body.length * 3 / 4);
    for (var i = 0, j = 0; i < body.length; i += 4) {
      var a = alphabet.indexOf(body.charAt(i)), b = alphabet.indexOf(body.charAt(i + 1));
      var c = alphabet.indexOf(body.charAt(i + 2)), d = alphabet.indexOf(body.charAt(i + 3));
      bytes[j++] = (a << 2) | (b >> 4);
      if (c >= 0) bytes[j++] = ((b & 15) << 4) | (c >> 2);
      if (d >= 0) bytes[j++] = ((c & 3) << 6) | d;
    }
    return bytes.subarray(0, j);
  }

  var pendingVersion = [];
  function readIndexVersion(done) {
    if (indexVersion && indexVersion.expires > Date.now()) {
      done(null, indexVersion.value);
      return;
    }
    pendingVersion.push(done);
    if (pendingVersion.length !== 1) return;
    requestText(metadataHost + "/galleriesindex/version", site + "/", function (error, body) {
      var version = body ? body.trim() : "";
      if (!error && !/^[0-9]{1,24}$/.test(version)) error = "Versão inválida do índice de títulos.";
      if (!error) indexVersion = { value: version, expires: Date.now() + 180000 };
      var callbacks = pendingVersion;
      pendingVersion = [];
      callbacks.forEach(function (callback) { callback(error, version); });
    });
  }

  function titleNode(bytes, key) {
    var position = 0;
    function read32() {
      var value = uint32(bytes, position);
      position += 4;
      return value;
    }
    function read64() {
      var high = read32(), low = read32();
      if (high > 2097151) throw new Error("Offset inválido.");
      return high * 4294967296 + low;
    }
    var count = read32();
    if (count > 16) throw new Error("Nó do índice inválido.");
    var slot = 0, match = false;
    for (var i = 0; i < count; i += 1) {
      if (read32() !== 4) throw new Error("Chave do índice inválida.");
      var value = read32();
      if (value < key) slot += 1;
      if (value === key) match = true;
    }
    var postings = read32();
    if (postings > 16 || (match && slot >= postings)) throw new Error("Índice de títulos inválido.");
    var data;
    for (var j = 0; j < postings; j += 1) {
      var start = read64(), size = read32();
      if (match && j === slot) data = [start, size];
    }
    if (data) return { data: data };
    for (var k = 0; k < slot; k += 1) read64();
    return { child: read64() };
  }

  function readTitleTerm(term, done) {
    var key;
    try { key = sha256Prefix(term); }
    catch (_) { done("Texto inválido na busca do Hitomi."); return; }
    readIndexVersion(function (error, version) {
      if (error) { done(error); return; }
      var prefix = "galleriesindex/galleries." + version;
      function visit(address, depth) {
        if (depth > 12) { done("O índice de títulos do Hitomi excedeu a profundidade esperada."); return; }
        indexResponse(prefix + ".index", [address, address + 463], false, function (nodeError, bytes) {
          if (nodeError) { done(nodeError); return; }
          var node;
          try { node = titleNode(bytes, key); }
          catch (_) { done("O índice de títulos do Hitomi mudou de formato."); return; }
          if (!node.data) {
            if (!node.child) { done(null, new Uint32Array(0)); return; }
            visit(node.child, depth + 1);
            return;
          }
          var start = node.data[0], size = node.data[1];
          if (size < 4 || size > maxIndexBytes) { done("Lista de títulos fora do limite esperado."); return; }
          indexResponse(prefix + ".data", [start, start + size - 1], false, function (dataError, data) {
            if (dataError) { done(dataError); return; }
            var ids;
            try {
              if (data.length !== size || uint32(data, 0) * 4 + 4 !== size) throw new Error();
              ids = galleryIds(data, 4);
            } catch (_) { done("O Hitomi retornou uma lista de títulos inválida."); return; }
            done(null, ids);
          });
        });
      }
      visit(0, 0);
    });
  }

  function thumbnailStatus(url, referer, done) {
    var request = { method: "GET", url: url };
    if (referer) request.headers = { Referer: referer };
    Native.httpRequest(JSON.stringify(request), function (raw) {
      var response;
      try {
        response = JSON.parse(raw);
      } catch (_) {
        done("resposta inválida");
        return;
      }
      if (!response || !response.ok || !response.status) {
        done("erro de rede");
        return;
      }
      var body = typeof response.body === "string" ? response.body : "";
      var result = "HTTP " + response.status;
      if (response.status >= 200 && response.status < 300) {
        var bytes;
        try { bytes = indexBytes(body.slice(0, 16)); }
        catch (_) { bytes = new Uint8Array(0); }
        var webp = bytes[0] === 82 && bytes[1] === 73 && bytes[2] === 70 &&
          bytes[3] === 70 && bytes[8] === 87 && bytes[9] === 69 &&
          bytes[10] === 66 && bytes[11] === 80;
        result += webp ? " WebP" : " sem WebP";
      }
      done(result);
    });
  }

  function diagnoseCover(id, done) {
    gallery(id, function (error, data) {
      if (error) {
        fail(done, error);
        return;
      }
      var big = coverURL(data);
      if (!big) {
        fail(done, "A galeria não informou uma capa válida.");
        return;
      }

      var small = big.replace("/webpbigtn/", "/webpsmalltn/");
      var checks = [
        { url: big, label: "Capa grande sem Referer" },
        { url: big, label: "Capa grande com Referer", referer: site + "/" },
        { url: small, label: "Capa pequena sem Referer" },
        { url: small, label: "Capa pequena com Referer", referer: site + "/" }
      ];
      var remaining = checks.length;
      var lines = new Array(remaining);
      checks.forEach(function (check, index) {
        thumbnailStatus(check.url, check.referer, function (status) {
          lines[index] = check.label + " — " + status;
          remaining -= 1;
          if (remaining === 0) fail(done, lines.join("\n"));
        });
      });
    });
  }

  var tagPageSize = 60;
  var tagPageCache = [];
  var allLanguages = ["indonesian","javanese","catalan","cebuano","czech","danish","german","estonian","english","spanish","esperanto","french","hindi","icelandic","italian","latin","hungarian","dutch","norwegian","polish","portuguese","romanian","albanian","slovak","serbian","finnish","swedish","tagalog","vietnamese","turkish","greek","bulgarian","mongolian","russian","ukrainian","hebrew","arabic","persian","thai","burmese","korean","chinese","japanese"];
  var tagAreas = { tags: "tags", male: "tags", female: "tags", tag: "tags",
    artist: "artists", group: "groups", series: "series", character: "characters" };

  function tagEntry(namespace, name, count) {
    if (namespaces.indexOf(namespace) < 0 || typeof name !== "string") return null;
    var term;
    try { term = normalizeTerm(namespace + ":" + name); }
    catch (_) { return null; }
    return { term: term, name: term.slice(term.indexOf(":") + 1),
      namespace: namespace, count: typeof count === "number" && count >= 0 ? count : null };
  }

  function belongsToScope(entry, scope) {
    return scope === "tags"
      ? ["tag", "male", "female"].indexOf(entry.namespace) >= 0
      : entry.namespace === scope;
  }

  function pageTagEntries(entries, scope, query, offset, done) {
    var seen = Object.create(null);
    var items = entries.filter(function (entry) {
      if (!entry || seen[entry.term] || !belongsToScope(entry, scope) ||
          (query && entry.name.indexOf(query) < 0)) return false;
      seen[entry.term] = true;
      return true;
    });
    var end = offset + tagPageSize;
    done({ items: items.slice(offset, end), nextOffset: end < items.length ? end : null });
  }

  function collectTagLinks(html, area) {
    var links = /\bhref\s*=\s*(["'])(.*?)\1/gi;
    var target = /^(?:https:\/\/(?:www\.)?hitomi\.la)?\/(tag|artist|group|series|character)\/([^?#]+?)-all(?:-\d+)?\.html(?:[?#].*)?$/i;
    var entries = [];
    var link;
    while ((link = links.exec(html)) !== null) {
      var match = target.exec(link[2].replace(/&amp;/g, "&").replace(/&#(?:39|x27);/gi, "'"));
      if (!match) continue;
      var name;
      try { name = decodeURIComponent(match[2]); }
      catch (_) { continue; }
      var namespace = match[1].toLowerCase();
      var scoped = /^(male|female):(.*)$/i.exec(name);
      if (namespace === "tag" && scoped) {
        namespace = scoped[1].toLowerCase();
        name = scoped[2];
      }
      if (tagAreas[namespace] === area) entries.push(tagEntry(namespace, name, null));
    }
    return entries;
  }

  function browseTags(scope, initial, query, offset, done) {
    var area = tagAreas[scope];
    var path = "/all" + area + "-" + initial + ".html";
    var cached = tagPageCache.filter(function (entry) {
      return entry.path === path && entry.expires > Date.now();
    })[0];
    if (cached) {
      pageTagEntries(cached.items, scope, query, offset, done);
      return;
    }
    requestText(site + path, site + "/", function (error, html) {
      if (error) { fail(done, error); return; }
      var entries = collectTagLinks(html, area);
      if (!entries.length && !/<(?:html|body)\b/i.test(html)) {
        fail(done, "O Hitomi retornou um índice de tags inesperado.");
        return;
      }
      tagPageCache = [{path: path, expires: Date.now() + 180000, items: entries }]
        .concat(tagPageCache.filter(function (entry) { return entry.path !== path; }).slice(0, 4));
      pageTagEntries(entries, scope, query, offset, done);
    });
  }

  function fetchTagIndex(scope, initial, query, offset, done) {
    if (!own(tagAreas, scope) && scope !== "type" && scope !== "language") {
      fail(done, "Categoria de tags inválida.");
      return;
    }
    if (!/^(?:[a-z]|123)$/.test(initial) || !Number.isInteger(offset) || offset < 0 || offset > 100000) {
      fail(done, "Página de tags inválida.");
      return;
    }
    var needle = String(query || "").toLowerCase().trim().replace(/_/g, " ").replace(/\s+/g, " ");
    if (needle.length > 60 || /[\u0000-\u001f\u007f]/.test(needle)) {
      fail(done, "Use até 60 caracteres para pesquisar tags.");
      return;
    }
    if (scope === "type" || scope === "language") {
      var values = scope === "type"
        ? Object.keys(typeNames).map(function (name) { return typeNames[name]; })
        : allLanguages;
      pageTagEntries(values.map(function (name) { return tagEntry(scope, name, null); }),
        scope, needle, offset, done);
      return;
    }
    if (!needle) {
      browseTags(scope, initial, "", offset, done);
      return;
    }

    var letters = Array.from(needle).map(function (letter) {
      if (letter === ".") return "dot";
      if (letter === "/") return "slash";
      return encodeURIComponent(letter);
    });
    var target = scope === "tags" ? "global" : scope;
    var url = "https://tagindex.hitomi.la/" + target + "/" + letters.join("/") + ".json";
    var first = /^[a-z]/.test(needle) ? needle.charAt(0) : "123";
    requestText(url, site + "/", function (error, body) {
      if (error) {
        browseTags(scope, first, needle, offset, done);
        return;
      }
      var result;
      try { result = JSON.parse(body); }
      catch (_) { fail(done, "Resposta inválida na pesquisa de tags."); return; }
      if (!Array.isArray(result)) { fail(done, "A pesquisa de tags retornou um formato inesperado."); return; }
      var entries = result.filter(Array.isArray).map(function (row) {
        return tagEntry(row[2], row[0], row[1]);
      });
      // Suggestions may cap matches. The alphabetical browser remains available.
      if (!entries.some(function (entry) { return entry && belongsToScope(entry, scope); })) {
        browseTags(scope, first, needle, offset, done);
        return;
      }
      pageTagEntries(entries, scope, needle, offset, done);
    });
  }

  function loadIndexGalleries(ids, hasNextPage, done) {
    if (!ids.length) {
      done({ items: [], hasNextPage: false });
      return;
    }

    var rows = new Array(ids.length);
    var pending = ids.length;
    var firstError;
    ids.forEach(function (id, index) {
      gallery(id, function (error, data) {
        if (error) {
          firstError = firstError || error;
        } else {
          rows[index] = summary(data, id);
        }

        pending -= 1;
        if (pending === 0) {
          var items = rows.filter(function (row) { return !!row; });
          if (!items.length && firstError) {
            fail(done, firstError);
          } else {
            done({ items: items, hasNextPage: hasNextPage });
          }
        }
      });
    });
  }

  return {
    metadata: function () {
      return { id: "local.hitomi", name: "Hitomi", lang: "all", version: "1.4.2" };
    },

    popular: function (page, done) {
      browseIndex(baseIndex("all", null), page, false, done);
    },

    browseCategories: function () {
      var sections = [{ id: "recent", title: "Recentes", kind: "latest" }];
      Object.keys(rankings).forEach(function (label) {
        sections.push({ id: "rank-" + rankings[label], title: label, kind: "ranking" });
      });
      Object.keys(languages).forEach(function (language) {
        sections.push({ id: "lang-" + language, title: languages[language], kind: "genre" });
      });
      return sections;
    },

    browse: function (category, page, done) {
      if (category === "recent") {
        browseIndex(baseIndex("all", null), page, false, done);
        return;
      }
      var period = category.slice(5);
      if (category.indexOf("rank-") === 0 && ["today", "week", "month", "year"].indexOf(period) >= 0) {
        browseIndex(baseIndex("all", period), page, false, done);
        return;
      }
      var language = category.slice(5);
      if (category.indexOf("lang-") === 0 && own(languages, language)) {
        browseIndex(baseIndex(language, null), page, false, done);
        return;
      }
      return { items: [], hasNextPage: false };
    },

    filterOptions: function () {
      return {
        tags: Object.keys(quickTags),
        types: Object.keys(typeNames),
        statuses: ["Todos"],
        sorts: ["Recentes"].concat(Object.keys(rankings)),
        supportsTagExclusions: true,
        supportsTagIndex: true,
        tagAliases: quickTags,
        singleTypeStatus: false
      };
    },

    tagIndex: function (scope, initial, query, offset, done) {
      fetchTagIndex(scope, initial, query, offset, done);
    },

    search: function (query, page, filters, done) {
      var diagnostic = /^diagn[oó]stico\s+([1-9]\d{0,9})$/i.exec(String(query).trim());
      if (diagnostic && page <= 1) {
        diagnoseCover(diagnostic[1], done);
        return;
      }
      var id = galleryId(query);
      if (!id) {
        serveSearch(String(query || "").trim(), page, filters, done);
        return;
      }
      if (page > 1) return { items: [], hasNextPage: false };
      gallery(id, function (error, data) {
        if (error) {
          fail(done, error);
          return;
        }
        done({
          items: [summary(data, id)],
          hasNextPage: false
        });
      });
    },

    details: function (mangaId, done) {
      var id = galleryId(mangaId);
      if (!id) return { __sourceError: "ID de galeria inválido." };
      gallery(id, function (error, data) {
        if (error) {
          fail(done, error);
          return;
        }
        var artists = Array.isArray(data.artists) ? data.artists.filter(function (item) {
          return item && typeof item.artist === "string";
        }).map(function (item) {
          return item.artist;
        }).join(", ") : "";
        done({
          id: id,
          title: title(data, id),
          altTitles: typeof data.japanese_title === "string" && data.japanese_title &&
            data.japanese_title !== data.title && data.title ? [data.japanese_title] : [],
          cover: coverURL(data),
          artist: artists || null,
          status: "unknown",
          genres: galleryTags(data),
          url: readerURL(id)
        });
      });
    },

    chapters: function (mangaId) {
      var id = galleryId(mangaId);
      return id ? [{ id: id, name: "Galeria completa", number: 1, url: readerURL(id) }] : [];
    },

    pages: function (chapterId, done) {
      var id = galleryId(chapterId);
      if (!id) return { __sourceError: "ID de galeria inválido." };

      gallery(id, function (galleryError, data) {
        if (galleryError) {
          fail(done, galleryError);
          return;
        }
        if (!Array.isArray(data.files) || !data.files.length) {
          fail(done, "Esta galeria não tem páginas de imagem para o leitor.");
          return;
        }
        requestText(metadataHost + "/gg.js", readerURL(id), function (routingError, body) {
          if (routingError) {
            fail(done, routingError);
            return;
          }
          var routing = imageRouting(body);
          if (!routing) {
            fail(done, "O formato da configuração de imagens do Hitomi mudou.");
            return;
          }

          var pages = [];
          for (var index = 0; index < data.files.length; index += 1) {
            var entry = data.files[index];
            if (!entry || typeof entry.hash !== "string" || !/^[a-f0-9]{64}$/i.test(entry.hash)) {
              fail(done, "O Hitomi retornou um identificador de imagem inválido.");
              return;
            }
            var hash = entry.hash.toLowerCase();
            var suffix = hash.slice(-3);
            var bucket = parseInt(suffix.charAt(2) + suffix.slice(0, 2), 16);
            var server = routing.buckets[bucket];
            if (typeof server !== "number") server = routing.defaultServer;

            pages.push({
              index: index,
              imageUrl: "https://w" + (server + 1) + "." + cdnDomain + "/" +
                routing.path + bucket + "/" + hash + ".webp",
              headers: { Referer: readerURL(id) }
            });
          }
          done(pages);
        });
      });
    }
  };
}());
