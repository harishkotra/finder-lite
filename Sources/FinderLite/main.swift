import Foundation

// One binary, two faces: no arguments opens the app, any argument is a command.
//
// The trace is installed before anything else, so a crash during startup leaves a record of the step
// that was running. See CrashTrace: the machine that reported the crash runs a newer macOS than the
// one this is built on, and the app has to be able to say what it was doing when it died.
CrashTrace.beginRun()
CrashTrace.installHandlers()
CrashTrace.installStartupWatchdog()

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.isEmpty {
    CrashTrace.step("main: opening the app window")
    AppMain.run()
} else {
    CrashTrace.step("main: command \(arguments.joined(separator: " "))")
    CLI.run(arguments)
}
