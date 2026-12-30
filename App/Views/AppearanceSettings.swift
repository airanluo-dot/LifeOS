import SwiftUI
import LifeAgent

enum LibraryAppearance: String, CaseIterable {
    case system, light, dark

    var scheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    var label: String {
        switch self {
        case .system: tr("Use System Appearance")
        case .light: tr("Light")
        case .dark: tr("Dark")
        }
    }
}

struct AppearanceSettings: View {
    @AppStorage("LifeOSAppearance") private var appearance = LibraryAppearance.system
    @AppStorage("LifeOSReadingSize") private var readingSize = 13.0

    @State private var checking = false
    @State private var isolated: Bool?

    var body: some View {
        Form {
            Picker(tr("Appearance"), selection: $appearance) {
                ForEach(LibraryAppearance.allCases, id: \.self) { choice in
                    Text(choice.label).tag(choice)
                }
            }
            LabeledContent(tr("Reading text size")) {
                Slider(value: $readingSize, in: 12...22, step: 1)
                    .accessibilityLabel(tr("Reading text size"))
                Text(verbatim: "\(Int(readingSize)) pt").monospacedDigit()
            }
            Text(tr("Return to a saved passage and compare its sources."))
                .font(.system(size: readingSize)).textSelection(.enabled)
            Button(tr("Use Default Settings")) {
                appearance = .system
                readingSize = 13
            }
            Section(tr("Agent connections")) {
                Button(tr("Check network service isolation")) {
                    checking = true
                    isolated = nil
                    Task {
                        do { try await ModelGateway().verifyIsolation(); isolated = true }
                        catch { isolated = false }
                        checking = false
                    }
                }
                .disabled(checking)
                .accessibilityIdentifier("settings.checkService")
                if let isolated {
                    Label(isolated ? tr("Isolated service responded") : tr("Network service unavailable"),
                          systemImage: isolated ? "checkmark.shield" : "exclamationmark.triangle")
                        .accessibilityIdentifier(isolated ? "settings.isolated" : "settings.unavailable")
                } else {
                    Text(tr("Checks the signed service without sending data or reading keys."))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 470, height: 425)
        .preferredColorScheme(appearance.scheme)
    }
}
