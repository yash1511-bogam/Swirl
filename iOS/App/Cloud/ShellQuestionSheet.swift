import CloudStorage
import SwiftUI

/// What an SSH server asks while signing in, such as a one-time code: the server's name in Swirl's words, then the
/// server's own words, which Swirl only passes on, and a field for each of its prompts. Answers that the server doesn't want
/// shown are typed in secure fields.
struct ShellQuestionSheet: View {
  let question: ShellQuestions.Question
  @State private var answers: [String]
  @FocusState private var focused: Int?

  init(question: ShellQuestions.Question) {
    self.question = question
    _answers = State(initialValue: Array(repeating: "", count: question.prompts.count))
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          if !question.title.isEmpty { Text(verbatim: question.title).font(.headline) }
          if !question.instruction.isEmpty { Text(verbatim: question.instruction) }
          ForEach(question.prompts.indices, id: \.self) { index in
            let prompt = question.prompts[index]
            Group {
              if prompt.isShown {
                TextField(text: $answers[index]) { Text(verbatim: prompt.text) }
                  .textInputAutocapitalization(.never)
                  .autocorrectionDisabled()
              } else {
                SecureField(text: $answers[index]) { Text(verbatim: prompt.text) }
                  .textContentType(.oneTimeCode)
              }
            }
            .focused($focused, equals: index)
            .submitLabel(index == question.prompts.count - 1 ? .done : .next)
            .onSubmit { if index == question.prompts.count - 1 { answer() } else { focused = index + 1 } }
          }
        } footer: {
          Text("These words come from the server, not from Swirl. Only answer if you expected it to ask.")
        }
      }
      .navigationTitle(Text("“\(question.server)” Asks"))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .cancel) { ShellQuestionDesk.shared.decline(question) } }
        ToolbarItem(placement: .confirmationAction) {
          Button(question.prompts.isEmpty ? LocalizedStringKey("Continue") : LocalizedStringKey("Answer"), action: answer)
        }
      }
    }
    .presentationDetents([.medium, .large])
    .onAppear { focused = question.prompts.isEmpty ? nil : 0 }
  }

  private func answer() { ShellQuestionDesk.shared.answer(question, with: answers) }
}

/// Shows what servers ask over the view it's on, while that view is the one on top: a form that's a sheet itself shows them
/// over itself.
struct ShellQuestionPresenter: ViewModifier {
  @State private var id = UUID()
  /// The question on the screen, which closing the sheet declines. A new one isn't declined that way.
  @State private var shown: UUID?

  func body(content: Content) -> some View {
    let desk = ShellQuestionDesk.shared
    content
      .sheet(
        item: Binding(
          get: { desk.question(for: id) },
          set: { if $0 == nil, let current = desk.question(for: id), current.id == shown { desk.decline(current) } })
      ) { question in
        ShellQuestionSheet(question: question).id(question.id).onAppear { shown = question.id }
      }
      .onAppear { desk.enter(id) }
      .onDisappear { desk.leave(id) }
  }
}

extension View {
  func shellQuestions() -> some View { modifier(ShellQuestionPresenter()) }
}
