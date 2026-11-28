import Foundation

/// The app that made a photo, as Photos records it on the original file: what Photos shows as
/// "Saved from …". Exact, but read only by `pool index --creators`, as it needs the original.
public enum Creator: Sendable {
    static let appNames: [String: String] = [
        "com.apple.camera": "Camera", "com.apple.mobileslideshow": "Photos", "com.apple.mobilesafari": "Safari",
        "com.apple.MobileSMS": "Messages", "com.apple.mobilemail": "Mail", "com.apple.Passbook": "Wallet",
        "ph.telegra.Telegraph": "Telegram", "net.whatsapp.WhatsApp": "WhatsApp", "com.atebits.Tweetie2": "X",
        "com.burbn.instagram": "Instagram", "com.zhiliaoapp.musically": "TikTok", "com.toyopagroup.picaboo": "Snapchat",
        "com.facebook.Facebook": "Facebook", "com.facebook.Messenger": "Messenger", "org.whispersystems.signal": "Signal",
        "pinterest": "Pinterest", "com.google.chrome.ios": "Chrome", "com.tinyspeck.chatlyio": "Slack",
        "com.openai.chat": "ChatGPT", "com.anthropic.claude": "Claude", "com.vk.vkclient": "VK",
        "dazz.camera.vintagecamera": "Dazz", "com.chroma-noise.halide": "Halide", "com.visualsupply.cam": "VSCO",
    ]

    /// A readable name for a bundle id; the id itself when the app is not one of the common ones.
    public static func appName(_ bundleID: String) -> String {
        appNames[bundleID] ?? bundleID
    }

    /// Lowercased bundle ids a name or id given on the command line stands for.
    public static func bundleIDs(matching name: String) -> Set<String> {
        let name = name.trimmingCharacters(in: .whitespaces).lowercased()
        return Set(appNames.filter { $0.value.lowercased() == name }.keys.map { $0.lowercased() }).union([name])
    }
}
