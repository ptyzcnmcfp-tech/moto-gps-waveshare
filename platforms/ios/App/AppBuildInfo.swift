import Foundation

/// Version strings shown inside the app so a sideloaded build can be identified
/// without digging into the IPA. Keep them identical to the values in
/// `project.yml`; the sideload script names the IPA from the same source.
enum AppBuildInfo {
    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知"
    }

    static var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "未知"
    }

    /// e.g. "0.3.15 (24)"
    static var displayText: String {
        "\(version) (\(build))"
    }
}
