// Safari shares the public link and title. A raw page snapshot requires
// verified account and capture-job ownership, not a shared URL lookup.
var ExtensionPreprocessingJS = {
    run: function(arguments) {
        var title = "";
        var url = "";
        try {
            title = document.title || "";
            url = document.URL || window.location.href || "";
        } catch (error) {}
        arguments.completionFunction({ url: url, title: title });
    },
    finalize: function(arguments) {}
};
