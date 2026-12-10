import SwiftUI

struct IOSAskSavedView: View {
    let store: IOSSavedStore
    let meetingsOnly: Bool
    @State private var question = ""
    @State private var answer: String?
    @State private var error: String?
    @State private var request: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            Section {
                TextField("Question", text: $question)
                    .submitLabel(.search)
                    .onSubmit(ask)
                Button("Ask", action: ask)
                    .disabled(request != nil || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if request != nil { Section { ProgressView() } }
            if let answer { Section { Text(answer).textSelection(.enabled) } }
            if let error { Section { Text(error).foregroundStyle(Color.yankDanger) } }
        }
        .navigationTitle(meetingsOnly ? "Ask about meetings" : "Ask Saved")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
        }
        .task(id: request) {
            guard let request else { return }
            let material = store.records.filter { !meetingsOnly || $0.kind == .meeting }.compactMap { record -> (String, String)? in
                do {
                    return (record.name, try SavedQuestionContext.text(for: record) {
                        store.readFile(id: record.id, name: $0)
                    })
                } catch {
                    clipStoreLog.error("Could not read a Saved item for a question.")
                    return nil
                }
            }
            let text = SavedQuestionContext.select(question: request, material: material)
            do throws(IOSLibraryAIError) {
                answer = text.isEmpty ? "There are no saved items with text to use." :
                    try await IOSLibraryAI.answer(request, about: text)
            } catch {
                if !Task.isCancelled { self.error = error.message }
            }
            self.request = nil
        }
    }

    private func ask() {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard request == nil, !trimmed.isEmpty else { return }
        answer = nil
        error = nil
        request = trimmed
    }
}
