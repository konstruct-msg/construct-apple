// What the compiled-in app files name from files this stand leaves out.
enum Log {
    static func info(_ m: @autoclosure () -> String, category: String) { print("  log: " + m()) }
    static func error(_ m: @autoclosure () -> String, category: String) { print("  log: ERROR " + m()) }
}

protocol StudioProgramOutput: AnyObject {
    func stop()
}

let studioSampleFullScale: Float = 8_388_608
