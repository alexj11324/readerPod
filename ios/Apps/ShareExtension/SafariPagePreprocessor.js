// Standard Apple Safari Share Extension JavaScript Preprocessing File.
// Passes the currently visible Safari page URL, title, and rendered HTML to ReaderPod
// when the user shares a webpage from Safari.
var ExtensionPreprocessingJS = {
    run: function(arguments) {
        var title = "";
        var url = "";
        var html = "";
        try {
            title = document.title || "";
            url = document.URL || window.location.href || "";
            var raw = document.documentElement ? document.documentElement.outerHTML : "";
            // Cap capture size at 900KB so App Group handoff stays instantaneous.
            html = raw.length > 900000 ? raw.slice(0, 900000) : raw;
        } catch (e) {}
        arguments.completionFunction({
            "url": url,
            "title": title,
            "html": html
        });
    },
    finalize: function(arguments) {}
};
