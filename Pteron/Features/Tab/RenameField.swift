import SwiftUI
import UIKit

extension View {
    /// Selects the old name as a rename prompt's field opens, so typing replaces it, as in the
    /// Finder. A SwiftUI alert passes nothing but the field's text on to UIKit, so this goes by
    /// the field's own notice that it began editing, heard only while the prompt is up.
    func selectsName(whileRenaming renaming: Bool) -> some View {
        onReceive(NotificationCenter.default.publisher(for: UITextField.textDidBeginEditingNotification)) { note in
            guard renaming, let field = note.object as? UITextField else { return }
            // In the next turn: UIKit puts the cursor at the end after this notice.
            DispatchQueue.main.async {
                field.selectedTextRange = field.textRange(from: field.beginningOfDocument, to: field.endOfDocument)
            }
        }
    }
}
