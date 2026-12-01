import AppKit

// Programmatic entry point: no storyboard or nib. Top-level code runs on the main actor.
let delegate = AppDelegate()
NSApplication.shared.delegate = delegate
_ = NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv)
