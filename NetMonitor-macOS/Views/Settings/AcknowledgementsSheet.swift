import NetMonitorCore
import SwiftUI

/// The licence notices of the packages the app ships (#716).
struct AcknowledgementsSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(ThirdPartyNotice.all) { notice in
                        Text(notice.name)
                            .font(.headline)
                            .accessibilityIdentifier("acknowledgements_item_\(notice.name.lowercased())")
                        ForEach(Array(notice.paragraphs.enumerated()), id: \.offset) { _, paragraph in
                            Text(paragraph)
                                .font(.caption)
                                .textSelection(.enabled)
                        }
                        Divider()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }

            Button("Done") {
                dismiss()
            }
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("acknowledgements_button_done")
            .padding()
        }
        .frame(width: 560, height: 480)
    }
}
