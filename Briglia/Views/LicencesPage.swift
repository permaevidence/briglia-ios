import SwiftUI

/// The software of others in the app, with the licence texts that must come
/// with it: the packages' own files, unchanged (Briglia/Licences).
struct LicencesPage: View {
    private static let parts: [(name: String, paragraphs: [String])] = [
        ("swift-secp256k1", paragraphs("swift-secp256k1")),
        ("libsecp256k1", paragraphs("libsecp256k1")),
        ("SwiftCrypto", paragraphs("SwiftCrypto-notice") + paragraphs("SwiftCrypto-licence")),
    ]

    var body: some View {
        ScrollView {
            // Not lazy: every part numbers its paragraphs from 0, and a lazy
            // stack leaves a number blank that an earlier part has used.
            VStack(alignment: .leading, spacing: 10) {
                Text("licences.intro").foregroundStyle(Palette.inkSoft)
                ForEach(Self.parts, id: \.name) { part in
                    Text(verbatim: part.name).font(.headline).padding(.top, 20)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(Array(part.paragraphs.enumerated()), id: \.offset) { Text(verbatim: $0.element) }
                }
            }
            .font(.footnote)
            .foregroundStyle(Palette.ink)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(22)
        }
        .navigationTitle("Licences")
    }

    /// The files break their lines at 80 characters, too wide for a phone:
    /// a paragraph ends at an empty line, a ruled line or a list item.
    private static func paragraphs(_ file: String) -> [String] {
        guard let url = Bundle.main.url(forResource: file, withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var paragraphs = [""]
        for line in text.components(separatedBy: .newlines).map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if line.allSatisfy({ $0 == "=" || $0 == "-" }) {
                paragraphs.append("")
            } else if line.hasPrefix("* ") {
                paragraphs.append(line)
            } else {
                let last = paragraphs.removeLast()
                paragraphs.append(last.isEmpty ? line : last + " " + line)
            }
        }
        return paragraphs.filter { !$0.isEmpty }
    }
}
