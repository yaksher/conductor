import ConductorCore
import Foundation

if CommandLine.arguments.contains("--menu") {
    DaemonMenu.run()
} else {
    await ManagementDaemon.run()
}
