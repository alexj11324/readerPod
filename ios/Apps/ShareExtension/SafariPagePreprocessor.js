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
                // Strip heavy non-content elements and page chrome (share toolbars, related links, ads)
                // so large news pages (e.g. NYT, Bloomberg) never truncate or leak UI buttons into body.
                var removableSelectors = [
                    "style",
                    "noscript",
                    "svg",
                    "iframe",
                    "template",
                    "canvas",
                    "script:not([type='application/ld+json'])",
                    "[role='complementary']",
                    "[role='navigation']",
                    "[role='banner']",
                    "[role='contentinfo']",
                    "[data-testid*='related' i]",
                    "[data-testid*='recirculation' i]",
                    "[data-testid*='share' i]",
                    "[data-testid*='toolbar' i]",
                    "[data-testid*='companion' i]",
                    "[data-testid*='bottom-of-article' i]",
                    "[data-testid*='ad-' i]",
                    "[data-testid='StandardAd']",
                    "[aria-label*='Share' i]",
                    "[aria-label*='Related Content' i]",
                    "[aria-label*='Advertisement' i]"
                ].join(", ");
                var removable = clone.querySelectorAll(removableSelectors);
                for (var i = 0; i < removable.length; i++) {
                    if (removable[i].parentNode) {
                        removable[i].parentNode.removeChild(removable[i]);
                    }
                }
                // Preserve any active <audio> URL in a <meta> tag if present on the page
                try {
                    var audioEl = document.querySelector("audio[src], audio source[src]");
                    var audioSrc = audioEl ? (audioEl.getAttribute("src") || audioEl.currentSrc || "") : "";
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
