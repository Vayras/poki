import SwiftUI


/// The speed and reliability options (General › Testing Options), on unless turned off there.
enum SpeedOptions {
    static let appNamesKey = "testing.appNames"
    static let quickReadKey = "testing.quickRead"
    static let textFirstModeKey = "testing.textFirstMode"
    static let retryDroppedTapsKey = "testing.retryDroppedTaps"
    static var appNames: Bool { UserDefaults.standard.object(forKey: appNamesKey) as? Bool ?? true }
    static var quickRead: Bool { UserDefaults.standard.object(forKey: quickReadKey) as? Bool ?? true }
    static var textFirstMode: Bool { UserDefaults.standard.object(forKey: textFirstModeKey) as? Bool ?? true }
    static var retryDroppedTaps: Bool { UserDefaults.standard.object(forKey: retryDroppedTapsKey) as? Bool ?? true }
}

/// General › Testing Options: the switches for speed and reliability optimizations.
struct SpeedTestingSection: View {
    @AppStorage(SpeedOptions.appNamesKey) private var appNames = true
    @AppStorage(SpeedOptions.quickReadKey) private var quickRead = true
    @AppStorage(SpeedOptions.textFirstModeKey) private var textFirstMode = true
    @AppStorage(SpeedOptions.retryDroppedTapsKey) private var retryDroppedTaps = true
    @AppStorage(SelfSigner.autoUpdateCheckKey) private var autoUpdateCheck = false
    @AppStorage("privacy.itunesLookup") private var itunesLookup = false
    @AppStorage(LocalListener.allowWiFiKey) private var allowWiFi = false
    var body: some View {
        Section {
            Toggle("Apps by Name", isOn: $appNames)
            Toggle("Read When the Screen Settles", isOn: $quickRead)
            Toggle("Fast Text-Only Reads in Apple Apps", isOn: $textFirstMode)
            Toggle("Retry Unconfirmed Taps Once", isOn: $retryDroppedTaps)
        } header: {
            Group {
                Text("Speed")
            }
            .settingsHeader()
        } footer: {
            Group {
                Text("On by default. Fast Text-Only Reads skips uploading redundant screenshots in Settings, Notes, Messages, Mail, Reminders, Contacts, Calendar, and Calculator when the element tree is complete. Retry Unconfirmed Taps retries a single non-sensitive tap once if iOS drops it.")
            }
            .settingsFooter()
        }
        Section {
            Toggle("Automatic Upstream Update Checks", isOn: $autoUpdateCheck)
            Toggle("App Store Icon & Name Lookups", isOn: $itunesLookup)
            Toggle("Allow Unencrypted Wi-Fi Control", isOn: $allowWiFi)
        } header: {
            Group {
                Text("Privacy & Network")
            }
            .settingsHeader()
        } footer: {
            Group {
                Text("All off by default on this fork: keeps update checks manual, prevents sending installed app bundle IDs to iTunes, and restricts local MCP port 47100 to USB only.")
            }
            .settingsFooter()
        }
    }
}
