//
//  CoreLogLines.swift
//  Construct Messenger
//
//  What construct-core warns about, in the app's own log (TODO 418, construct-docs
//  decisions/core-log-reaches-the-app.md). An ordinary conversation writes nothing here, so a line
//  is worth reading. The core cuts identifiers in it; `Log` hides fronts and addresses.
//

import Foundation

final class CoreLogLines: CoreLog {
    /// Once, before the first other call into the core: a line written earlier is lost. The App
    /// Store build has no log, so there the core is not asked for lines at all.
    static func install() {
        guard LogCollector.isAvailable else { return }
        setCoreLog(log: CoreLogLines())
    }

    /// Called from the middle of a core operation, under its lock: nothing here may call the core.
    func write(level: CoreLogLevel, area: String, line: String) {
        switch level {
        case .error: Log.error(line, category: "core.\(area)")
        case .warning: Log.info("warning: \(line)", category: "core.\(area)")
        }
    }
}
