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
        // The signed app carries its own bundle in Contents/Resources. SwiftPM
        // builds and tests use the generated module accessor.
        let resources: Bundle?
        if Bundle.main.bundleURL.pathExtension == "app" {
            resources = Bundle.main.url(forResource: "Conductor_ConductorCore", withExtension: "bundle")
                .flatMap(Bundle.init(url:))
        } else {
            resources = .module
        }
        guard let url = resources?.url(forResource: file, withExtension: nil, subdirectory: "MobileWeb")
        else { return nil }
        return try? Data(contentsOf: url)
    }
}
