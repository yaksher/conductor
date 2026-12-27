import Foundation

/// Only these bundled files are available before pairing. Never resolve a request
/// path against the project directory or use it as an arbitrary resource name.
enum MobileWeb {
    static func data(path: String) -> Data? {
        let file: String
        switch path {
        case "/": file = "index.html"
        case "/app.css", "/app.js", "/manifest.webmanifest",
             "/icon-180.png", "/icon-192.png", "/icon-512.png":
            file = String(path.dropFirst())
        default: return nil
        }
        let resources = ConductorInstallation.coreResources
        guard let url = resources?.url(forResource: file, withExtension: nil, subdirectory: "MobileWeb")
        else { return nil }
        return try? Data(contentsOf: url)
    }
}
