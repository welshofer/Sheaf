import SwiftUI
import SheafCore

/// The app's light or dark appearance, chosen in Settings.
enum GatherAppearance: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var colorScheme: ColorScheme? {
        switch self { case .system: nil; case .light: .light; case .dark: .dark }
    }
}

/// macOS's bridged NSSegmentedControl can synchronously query a closing file
/// panel's accessibility focus during a SwiftUI update. The nested sheet layout
/// then reenters AttributeGraph and spins. Keep these controls in SwiftUI on Mac;
/// iOS retains its native segmented picker.
struct GatherSegmentedControl<Value: Hashable, Content: View>: View {
    let title: String
    @Binding var selection: Value
    let options: [Value]
    @ViewBuilder let content: (Value) -> Content

    init(_ title: String, selection: Binding<Value>, options: [Value],
         @ViewBuilder content: @escaping (Value) -> Content) {
        self.title = title
        _selection = selection
        self.options = options
        self.content = content
    }

    var body: some View {
        #if os(macOS)
        HStack(spacing: 3) {
            ForEach(options, id: \.self) { option in
                Button {
                    if selection != option { selection = option }
                } label: {
                    content(option)
                        .labelStyle(.titleOnly)
                        .font(.callout)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .foregroundStyle(selection == option ? Color.white : Color.primary)
                        .background(selection == option ? Color.accentColor : Color.clear,
                                    in: .rect(cornerRadius: 6))
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == option ? .isSelected : [])
            }
        }
        .padding(3)
        .background(.quaternary, in: .rect(cornerRadius: 9))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
        #else
        Picker(title, selection: $selection) {
            ForEach(options, id: \.self) { option in content(option).tag(option) }
        }
        .pickerStyle(.segmented)
        #endif
    }
}

extension Text {
    /// A passage with the words of `query` in a stronger weight and the primary colour.
    /// The text itself is unchanged.
    init(passage: String, marking query: String) {
        var attributed = AttributedString(passage)
        for range in SearchHighlight.ranges(in: passage, query: query) {
            guard let lower = AttributedString.Index(range.lowerBound, within: attributed),
                  let upper = AttributedString.Index(range.upperBound, within: attributed) else { continue }
            attributed[lower..<upper].inlinePresentationIntent = .stronglyEmphasized
            attributed[lower..<upper].foregroundColor = .primary
        }
        self.init(attributed)
    }
}
