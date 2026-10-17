import Foundation

/// Durations as a person would say them, used by the estimate warning and the progress line.
public enum Duration {
    public static func human(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "a moment" }
        if seconds < 60 { return unit(Int(seconds.rounded()), "second") }
        if seconds < 3600 { return unit(Int((seconds / 60).rounded()), "minute") }
        let hours = Int(seconds / 3600)
        let minutes = Int(seconds.truncatingRemainder(dividingBy: 3600) / 60)
        return minutes == 0 ? unit(hours, "hour") : "\(hours)h \(minutes)m"
    }

    public static func short(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "-" }
        if seconds < 60 { return "\(Int(seconds.rounded()))s" }
        if seconds < 3600 { return "\(Int((seconds / 60).rounded()))m" }
        return String(format: "%.1fh", seconds / 3600)
    }

    private static func unit(_ n: Int, _ word: String) -> String {
        "\(n) \(word)\(n == 1 ? "" : "s")"
    }
}

/// The one canonical form for every path the index stores.
///
/// `FileManager.enumerator` resolves symlinks, so it hands back `/private/var/...` for a folder
/// opened as `/var/...`. If folder paths are stored unresolved, removing that folder later matches
/// nothing, because the prefix comparison never lines up with what was written.
public enum FSPath {
    public static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    public static func canonical(_ url: URL) -> URL {
        url.resolvingSymlinksInPath()
    }
}
