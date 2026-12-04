import AppKit

/// A turn that ends in a question with options shows them as one question card: a header that says it is a question,
/// the question, and the options to click, so it does not read as one more paragraph.
final class ClosingQuestionReadsAsQuestion: Scenario {
    func testClosingQuestionReadsAsQuestion() throws {
        try scenario("A closing question with options reads as a question card") { nook, screen, app in
            let project = try nook.project("demo", files: ["Sources/Math.swift": "enum Math {}\n"])
            let session = try nook.session(project: project, title: "Idle profile", messages: ["Make the idle profile"],
                                           recording: "closing-question")
            try nook.open(session)

            // The turn is on screen: what follows is about how its question shows.
            try expect(screen.text("What do you want me to do now?", exact: false)).toBeVisible()
            try app.screenshot("question")
            try expect(screen.text("Question for you")).toBeVisible(timeout: 5)
        }
    }
}
