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

  function coverURL(data) {
    var first = data.files[0];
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

  function indexBytes(body) {
    var alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    var bytes = [];
    // Native passes UTF-8 bodies as text and encodes other bytes as Base64.
    if (/^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/.test(body)) {
      for (var i = 0; i < body.length; i += 4) {
        var a = alphabet.indexOf(body.charAt(i));
        var b = alphabet.indexOf(body.charAt(i + 1));
        var c = alphabet.indexOf(body.charAt(i + 2));
        var d = alphabet.indexOf(body.charAt(i + 3));
        bytes.push((a << 2) | (b >> 4));
        if (c >= 0) bytes.push(((b & 15) << 4) | (c >> 2));
        if (d >= 0) bytes.push(((c & 3) << 6) | d);
      }
      return bytes;
    }

    var encoded = encodeURIComponent(body);
    for (var offset = 0; offset < encoded.length; offset += 1) {
      if (encoded.charAt(offset) === "%") {
        bytes.push(parseInt(encoded.substr(offset + 1, 2), 16));
        offset += 2;
      } else {
        bytes.push(encoded.charCodeAt(offset));
      }
    }
    return bytes;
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
        var bytes = indexBytes(body.slice(0, 16));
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

  function loadIndexPage(page, done) {
    var pageSize = 8;
    var start = (page - 1) * pageSize * 4;
    var end = start + pageSize * 4 - 1;
    Native.httpRequest(JSON.stringify({
      method: "GET",
      url: metadataHost + "/index-all.nozomi",
      headers: { Referer: site + "/", Range: "bytes=" + start + "-" + end }
    }), function (raw) {
      var response;
      try {
        response = JSON.parse(raw);
      } catch (_) {
        fail(done, "Resposta inválida do catálogo do Hitomi.");
        return;
      }

      if (response && response.status === 416 && page > 1) {
        done({ items: [], hasNextPage: false });
        return;
      }
      if (!response || !response.ok || response.status !== 206 ||
          typeof response.body !== "string" || response.body.length > 128) {
        fail(done, response && response.status && response.status !== 206
          ? "HTTP " + response.status + " no catálogo do Hitomi."
          : "O catálogo do Hitomi não retornou o intervalo solicitado.");
        return;
      }

      var headers = response.headers || {};
      var rangeKey = Object.keys(headers).filter(function (key) {
        return key.toLowerCase() === "content-range";
      })[0];
      var range = /^bytes (\d+)-(\d+)\/(\d+|\*)$/i.exec(headers[rangeKey] || "");
      var bytes = indexBytes(response.body);
      if (!bytes.length || bytes.length % 4 || bytes.length > pageSize * 4 ||
          (range && (Number(range[1]) !== start || Number(range[2]) !== start + bytes.length - 1))) {
        fail(done, "O formato do catálogo do Hitomi mudou.");
        return;
      }

      var ids = [];
      for (var i = 0; i < bytes.length; i += 4) {
        var id = bytes[i] * 16777216 + bytes[i + 1] * 65536 + bytes[i + 2] * 256 + bytes[i + 3];
        if (id) ids.push(String(id));
      }

      var hasNextPage = range && range[3] !== "*"
        ? start + bytes.length < Number(range[3])
        : bytes.length === pageSize * 4;
      loadIndexGalleries(ids, hasNextPage, done);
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
      return { id: "local.hitomi", name: "Hitomi", lang: "all", version: "1.2.1" };
    },

    popular: function (page, done) {
      loadIndexPage(page, done);
    },

    search: function (query, page, filters, done) {
      var diagnostic = /^diagn[oó]stico\s+([1-9]\d{0,9})$/i.exec(String(query).trim());
      if (diagnostic && page <= 1) {
        diagnoseCover(diagnostic[1], done);
        return;
      }
      var id = galleryId(query);
      if (!id || page > 1) return { items: [], hasNextPage: false };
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
