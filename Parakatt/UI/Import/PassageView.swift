import SwiftUI
import ParakattCore

struct PassageView: View {
    let passage: TranscriptUtterance

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(passage.speaker ?? "Unlabelled").fontWeight(.medium)
                Spacer()
                if let start = passage.startSecs {
                    Text(String(format: "%.3f s", start)).monospacedDigit()
                } else {
                    Text("Untimed")
                }
            }.font(.caption).foregroundStyle(.secondary)
            Text(passage.text).textSelection(.enabled)
        }.padding(.vertical, 4)
    }
}
