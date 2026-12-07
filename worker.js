export default {
  async fetch(request, env) {
    const allowedOrigin = (env && env.ALLOWED_ORIGIN) || "*";
    const customUserAgent = (env && env.STREAM_USER_AGENT) || "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X)";
    const customReferer = (env && env.STREAM_REFERER) || "";

    const corsHeaders = {
      "Access-Control-Allow-Origin": allowedOrigin,
      "Access-Control-Allow-Methods": "GET, HEAD, OPTIONS",
      "Access-Control-Allow-Headers": "Origin, Content-Type, Accept, Authorization, Range",
      "Access-Control-Max-Age": "86400",
      "Vary": "Origin"
    };

    if (request.method === "OPTIONS") {
      return new Response(null, { status: 204, headers: corsHeaders });
    }

    const url = new URL(request.url);
    const parts = url.pathname.split("/").filter(Boolean);
    const channelId = parts.length >= 2 && (parts[0] === "live" || parts[0] === "hls" || parts[0] === "play") ? parts[1] : null;

    if (!channelId) {
      return new Response("Missing channel ID", { status: 400, headers: corsHeaders });
    }

    const makeSignal = (timeoutMs) => {
      const signals = [AbortSignal.timeout(timeoutMs)];
      if (request && request.signal) {
        signals.push(request.signal);
      }
      return typeof AbortSignal.any === "function" ? AbortSignal.any(signals) : signals[0];
    };

    const pickHighestVariantUrl = (manifestText, baseHref) => {
      try {
        const lines = manifestText.split(/\r?\n/);
        let bestBw = -1;
        let bestUrl = null;
        for (let i = 0; i < lines.length; i++) {
          if (lines[i].startsWith("#EXT-X-STREAM-INF:")) {
            const bwMatch = lines[i].match(/BANDWIDTH=(\d+)/i);
            const bw = bwMatch ? Number(bwMatch[1]) : 0;
            for (let j = i + 1; j < lines.length; j++) {
              const candidate = lines[j].trim();
              if (!candidate || candidate.startsWith("#")) continue;
              if (bw >= bestBw) {
                bestBw = bw;
                bestUrl = new URL(candidate, baseHref).toString();
              }
              break;
            }
          }
        }
        return bestUrl;
      } catch (_) {
        return null;
      }
    };

    try {
      const upstreamHeaders = {
        "User-Agent": customUserAgent,
        "Accept": "*/*"
      };
      if (customReferer) {
        upstreamHeaders["Referer"] = customReferer;
      }

      const candidateUrls = [];

      if (env && env.TOKEN_API_BASE) {
        const cleanBase = String(env.TOKEN_API_BASE).replace(/\/+$/, "");
        try {
          const tokenResp = await fetch(`${cleanBase}/${encodeURIComponent(channelId)}`, {
            headers: upstreamHeaders,
            signal: makeSignal(2500)
          });
          if (tokenResp.ok) {
            const payload = await tokenResp.json();
            if (payload && payload.freshStreamUrl) candidateUrls.push(payload.freshStreamUrl);
            if (payload && payload.fallbackStreamUrl && !candidateUrls.includes(payload.fallbackStreamUrl)) {
              candidateUrls.push(payload.fallbackStreamUrl);
            }
            if (payload && payload.url && !candidateUrls.includes(payload.url)) {
              candidateUrls.push(payload.url);
            }
          }
        } catch (_) {}
      }

      if (candidateUrls.length === 0) {
        candidateUrls.push(`https://provider-cdn.com/live/${channelId}.m3u8`);
        candidateUrls.push(`https://stream-edge.net/live/${channelId}.m3u8`);
        candidateUrls.push(`https://live-origin.io/live/${channelId}.m3u8`);
      }

      let activeStreamResp = null;
      for (const targetUrl of candidateUrls) {
        try {
          const method = request.method === "HEAD" ? "HEAD" : "GET";
          const res = await fetch(targetUrl, {
            method,
            headers: upstreamHeaders,
            signal: makeSignal(2500)
          });
          if (!res.ok) continue;

          const cType = (res.headers.get("Content-Type") || "").toLowerCase();
          const looksLikeM3u8 = targetUrl.toLowerCase().includes(".m3u8") || cType.includes("mpegurl");

          if (method === "GET" && looksLikeM3u8) {
            const peekText = await res.clone().text();
            if (peekText.includes("#EXT-X-STREAM-INF")) {
              const topVariantUrl = pickHighestVariantUrl(peekText, targetUrl);
              if (topVariantUrl && topVariantUrl !== targetUrl) {
                try {
                  const hiRes = await fetch(topVariantUrl, {
                    method: "GET",
                    headers: upstreamHeaders,
                    signal: makeSignal(2500)
                  });
                  if (hiRes.ok) {
                    activeStreamResp = hiRes;
                    break;
                  }
                } catch (_) {}
              }
            }
          }

          activeStreamResp = res;
          break;
        } catch (_) {
          continue;
        }
      }

      if (!activeStreamResp) {
        return new Response("All upstream stream sources unavailable", { status: 502, headers: corsHeaders });
      }

      const responseHeaders = new Headers(corsHeaders);
      responseHeaders.set(
        "Content-Type",
        activeStreamResp.headers.get("Content-Type") || "application/vnd.apple.mpegurl"
      );
      responseHeaders.set("Cache-Control", "no-store, no-cache, must-revalidate");

      return new Response(activeStreamResp.body, {
        status: activeStreamResp.status,
        headers: responseHeaders
      });
    } catch (err) {
      const msg = err && err.message ? err.message : "Unknown error";
      return new Response(`Proxy error: ${msg}`, { status: 502, headers: corsHeaders });
    }
  }
};