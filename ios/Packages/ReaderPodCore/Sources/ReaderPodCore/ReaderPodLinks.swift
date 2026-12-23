import Foundation

/// Links built for the installed app and its currently selected service.
public enum ReaderPodLinks {
    public static func saveURL(appScheme: String, queryItems: [URLQueryItem]) -> URL? {
        var components = URLComponents()
        components.scheme = appScheme
        components.host = "save"
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        return components.url
    }
}
