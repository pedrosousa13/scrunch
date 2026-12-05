import ScrunchCore
import SwiftUI

/// The warning row form from docs/design: a title, and one line on how to fix it.
struct WarningRow: View {
    let notice: PasteAccessNotice

    init(notice: PasteAccessNotice) {
        self.notice = notice
    }

    init(title: String, detail: String) {
        notice = PasteAccessNotice(title: title, detail: detail)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(notice.title).font(.callout.weight(.semibold))
                Text(notice.detail).font(.caption).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}
