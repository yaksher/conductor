import AppKit
import MetalKit
import ConductorCore

@main @MainActor final class Desktop: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var window: NSWindow!
    var view: Surface!
    static func main() {
        let app = NSApplication.shared
        let delegate = Desktop()
        do {
            guard let gpu = MTLCreateSystemDefaultDevice() else { throw ConductorError("This experiment requires a Metal GPU.") }
            delegate.view = try Surface(canvas: Canvas(gpu))
            if let i = CommandLine.arguments.firstIndex(of:"--benchmark") {
                try delegate.view.benchmark(CommandLine.arguments.dropFirst(i+1).first)
                return
            }
            app.setActivationPolicy(.regular)
            app.delegate = delegate
            withExtendedLifetime(delegate) { app.run() }
        } catch {
            if !CommandLine.arguments.contains("--benchmark") { NSAlert(error:error).runModal() }
            print(error.localizedDescription)
            exit(1)
        }
    }
}
