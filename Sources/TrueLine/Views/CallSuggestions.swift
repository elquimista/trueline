import SwiftUI

/// People to call, for a field that takes a name or number. The highlighted one is who Return calls.
struct CallSuggestions: View {
    var people: [Suggestion]
    var highlighted: Suggestion.ID?
    /// Leave out the green phone when choosing someone doesn't call them yet.
    var showsPhone = true
    var choose: (Suggestion) -> Void

    var body: some View {
        if !people.isEmpty {
            VStack(spacing: 2) { ForEach(people, content: row) }
                .padding(4)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04)))
        }
    }

    private func row(_ person: Suggestion) -> some View {
        Button {
            choose(person)
        } label: {
            HStack(spacing: 10) {
                Avatar(name: person.avatarName, imageData: person.image, size: 26)
                VStack(alignment: .leading, spacing: 0) {
                    Text(person.name).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                    Text(person.detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                if showsPhone {
                    Image(systemName: "phone.fill").foregroundStyle(Color.callGreen).font(.system(size: 12))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(SuggestionButtonStyle())
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(person.id == highlighted ? 0.09 : 0)))
        .accessibilityAddTraits(person.id == highlighted ? .isSelected : [])
    }
}

private struct SuggestionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(configuration.isPressed ? 0.12 : 0.0001)))
    }
}
