//
//  main.swift
//  foofoil
//
//  Created by tolg on 2026/7/7.
//

import Cocoa

@MainActor
private var appDelegate: AppDelegate?

@MainActor
private func runApp() {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    appDelegate = delegate
    app.delegate = delegate
    app.run()
}

if CommandLine.arguments.count == 2,
   let socket = ProcessInfo.processInfo.environment[TerminalSSHAskPass.socketEnvironmentKey] {
    TerminalSSHAskPass.run(path: socket, prompt: CommandLine.arguments[1])
}

MainActor.assumeIsolated {
    runApp()
}
