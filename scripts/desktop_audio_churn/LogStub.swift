// The app's `Log`, for the stand: CallAudioRouting.swift is compiled in without the rest of the app.
enum Log {
    static func info(_ m: @autoclosure () -> String, category: String) { print(m()) }
    static func error(_ m: @autoclosure () -> String, category: String) { print("ERROR " + m()) }
}
