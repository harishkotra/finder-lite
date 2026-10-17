import Foundation

// One binary, two faces: no arguments opens the app, any argument is a command.
let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.isEmpty {
    AppMain.run()
} else {
    CLI.run(arguments)
}
