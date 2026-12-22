import SwiftUI

extension FocusedValues {
    /// Puts the cursor in the search field of the front window, for Find in the Edit menu.
    @Entry var find: (() -> Void)?
}

/// The Mac's own search field, with its magnifying glass and clear button. Esc clears it too.
struct SearchField: NSViewRepresentable {
    @Binding var text: String
    /// Change it to put the cursor in the field.
    var focus: Int

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = "Search"
        field.sendsSearchStringImmediately = true
        field.target = context.coordinator
        field.action = #selector(Coordinator.changed)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.text = $text
        if field.stringValue != text { field.stringValue = text }
        guard context.coordinator.focus != focus else { return }
        context.coordinator.focus = focus
        DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text, focus: focus) }

    @MainActor final class Coordinator: NSObject {
        var text: Binding<String>
        var focus: Int

        init(text: Binding<String>, focus: Int) {
            self.text = text
            self.focus = focus
        }

        @objc func changed(_ field: NSSearchField) { text.wrappedValue = field.stringValue }
    }
}
