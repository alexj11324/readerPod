// Standard Apple Safari Share Extension JavaScript Preprocessing File.
// Passes the currently visible Safari page URL, title, and cleaned rendered DOM HTML to ReaderPod
// when the user shares a webpage from Safari.
var ExtensionPreprocessingJS = {
    run: function(arguments) {
        var title = "";
        var url = "";
        var html = "";
        try {
            title = document.title || "";
            url = document.URL || window.location.href || "";
            if (document.documentElement) {
                var clone = document.documentElement.cloneNode(true);
                // Resolve live <img> currentSrc onto src attributes IMMEDIATELY AFTER cloneNode(true)
                // (BEFORE removing any nodes) so indices match 1:1 and lazy-loaded <picture> images survive.
                try {
                    var liveImgs = document.querySelectorAll("article img, main img");
                    var cloneImgs = clone.querySelectorAll("article img, main img");
                    var count = Math.min(liveImgs.length, cloneImgs.length);
                    for (var j = 0; j < count; j++) {
                        var liveSrc = liveImgs[j].currentSrc || liveImgs[j].getAttribute("src") || "";
                        if (liveSrc && liveSrc.indexOf("http") === 0) {
                            cloneImgs[j].setAttribute("src", liveSrc);
                        }
                    }
                } catch (eImg) {}

                // Strip only heavy non-content tags and exact leaf ad/recirculation blocks.
                // Never use broad attribute substring matches that could accidentally match article wrappers.
                var removableSelectors = [
                    "style",
                    "noscript",
                    "svg",
                    "iframe",
                    "template",
                    "canvas",
                    "script:not([type='application/ld+json'])",
                    "[data-testid='recirculation']",
                    "[data-testid='bottom-of-article']",
                    "[data-testid='StandardAd']",
                    "[data-testid='in-story-ad']",
                    "[data-testid='companionColumn']"
                ].join(", ");
                var removable = clone.querySelectorAll(removableSelectors);
                for (var i = 0; i < removable.length; i++) {
                    if (removable[i].parentNode) {
                        removable[i].parentNode.removeChild(removable[i]);
                    }
                }

                // Preserve any active <audio>, og:audio, or JSON-LD audio.contentUrl in a <meta> tag
                try {
                    var audioSrc = "";
                    var audioEl = document.querySelector("audio[src], audio source[src]");
                    if (audioEl) {
                        audioSrc = audioEl.getAttribute("src") || audioEl.currentSrc || "";
                    }
                    if (!audioSrc) {
                        var ogAudio = document.querySelector("meta[property='og:audio'], meta[property='og:audio:secure_url'], meta[name='og:audio']");
                        if (ogAudio) {
                            audioSrc = ogAudio.getAttribute("content") || "";
                        }
                    }
                    if (!audioSrc) {
                        var ldScripts = document.querySelectorAll("script[type='application/ld+json']");
                        for (var k = 0; k < ldScripts.length && !audioSrc; k++) {
                            try {
                                var parsed = JSON.parse(ldScripts[k].textContent || "");
                                var nodes = Array.isArray(parsed) ? parsed : (parsed && parsed["@graph"] ? parsed["@graph"] : [parsed]);
                                for (var n = 0; n < nodes.length && !audioSrc; n++) {
                                    var node = nodes[n];
                                    if (node && node.audio) {
                                        var audioObj = Array.isArray(node.audio) ? node.audio[0] : node.audio;
                                        if (typeof audioObj === "string") {
                                            audioSrc = audioObj;
                                        } else if (audioObj && (audioObj.contentUrl || audioObj.url)) {
                                            audioSrc = audioObj.contentUrl || audioObj.url;
                                        }
                                    }
                                }
                            } catch (eLD) {}
                        }
                    }
                    if (audioSrc && clone.querySelector("head")) {
                        var meta = document.createElement("meta");
                        meta.setAttribute("name", "readerpod:audio-url");
                        meta.setAttribute("content", audioSrc);
                        clone.querySelector("head").appendChild(meta);
                    }
                } catch (eAudio) {}

                var cleaned = clone.outerHTML || "";
                html = cleaned.length > 900000 ? cleaned.slice(0, 900000) : cleaned;
            }
        } catch (e) {
            try {
                var fallback = document.documentElement ? document.documentElement.outerHTML : "";
                html = fallback.length > 900000 ? fallback.slice(0, 900000) : fallback;
            } catch (e2) {}
        }
        arguments.completionFunction({
            "url": url,
            "title": title,
            "html": html
        });
    },
    finalize: function(arguments) {}
};
