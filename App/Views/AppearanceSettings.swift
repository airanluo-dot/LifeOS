import SwiftUI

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
        }
        .formStyle(.grouped)
        .frame(width: 440, height: 265)
        .preferredColorScheme(appearance.scheme)
    }
}
