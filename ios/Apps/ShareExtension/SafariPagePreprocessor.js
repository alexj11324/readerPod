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
                // Strip heavy non-content elements so large news pages (e.g. NYT, Bloomberg)
                // never truncate before <article> / <body>. Keep <meta>, <title>, and ld+json.
                var removable = clone.querySelectorAll("style, noscript, svg, iframe, template, canvas, script:not([type='application/ld+json'])");
                for (var i = 0; i < removable.length; i++) {
                    if (removable[i].parentNode) {
                        removable[i].parentNode.removeChild(removable[i]);
                    }
                }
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
