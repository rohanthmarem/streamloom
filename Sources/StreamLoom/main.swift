import AppKit

let arguments = CommandLine.arguments
let smokeSeconds = arguments.firstIndex(of: "--smoke-test").map { index in
    index + 1 < arguments.count ? Double(arguments[index + 1]) ?? 3 : 3
}
let controller = AppController(smokeTestSeconds: smokeSeconds)
let application = NSApplication.shared
application.delegate = controller
application.run()
