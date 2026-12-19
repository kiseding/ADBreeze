import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// File providers don't always assign an APK a known type. Ask Files for
/// any item and let iOS materialize a private copy before checking the name.
struct APKDocumentPicker: UIViewControllerRepresentable {
    typealias Completion = (Result<ImportedAPK, Error>?) -> Void
    let completion: Completion

    func makeCoordinator() -> Coordinator { Coordinator(completion) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}

    @MainActor final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let completion: Completion

        init(_ completion: @escaping Completion) { self.completion = completion }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            completion(nil)
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let copy = urls.first else { completion(nil); return }
            completion(Result { try ImportedAPK(pickerCopy: copy) })
        }
    }
}
