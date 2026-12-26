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

      if (!data || !Array.isArray(data.files) || !data.files.length) {
        done("A galeria não retornou páginas.", null);
        return;
      }
      done(null, data);
    });
  }

  function title(data, id) {
    return data.title || data.japanese_title || ("Galeria " + id);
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

  return {
    metadata: function () {
      return { id: "local.hitomi", name: "Hitomi (por link)", lang: "all", version: "1.0.0" };
    },

    popular: function () {
      return { items: [], hasNextPage: false };
    },

    search: function (query, page, filters, done) {
      var id = galleryId(query);
      if (!id || page > 1) return { items: [], hasNextPage: false };
      gallery(id, function (error, data) {
        if (error) {
          fail(done, error);
          return;
        }
        done({
          items: [{ id: id, title: title(data, id), url: readerURL(id) }],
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
          artist: artists || null,
          status: "unknown",
          genres: [],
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
