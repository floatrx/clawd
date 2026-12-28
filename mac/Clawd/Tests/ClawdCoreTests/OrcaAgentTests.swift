import Testing
@testable import ClawdCore

/// Step 8.3: the parts of the Swift agent.cjs that must match Orca / agent.cjs exactly.
struct OrcaAgentTests {
    /// Expected values come from Orca's own structuredAgentSessionPayloadFingerprint (Orca 1.4.321), run under its
    /// Electron in node mode — a wrong canonical JSON makes Orca refuse every cancel and answer.
    @Test("payload fingerprint matches Orca's own function")
    func fingerprint() {
        #expect(CanonicalJSON.fingerprint(method: "agentSession.cancel", sessionId: "s-1", fields: [:])
            == "9d04088f983f65bd57bf45fd91a948624dd9096cdad14f9861800de4887f7325")
        #expect(CanonicalJSON.fingerprint(method: "agentSession.respondTo:question", sessionId: "abc", fields: [
            "itemId": "orca:claude-prompt%3Aabc", "expectedRevision": 3,
            "optionId": #"question-group:[{"questionId":"q1","optionIds":["a","b"]}]"#,
        ]) == "1b87bc7f03dcd7149aa4a35d04d6a93a9499ea852565f90abb5e3018cd33ce45")
        #expect(CanonicalJSON.fingerprint(method: "agentSession.respondTo:question", sessionId: "ü", fields: [
            "optionId": "Відповідь\n\t\"x\"\\", "expectedRevision": 1, "itemId": "z",
        ]) == "8a4282738b206029649ee7292604fa0337e335e6af61febfde9328d174932bd5")
    }

    @Test("canonical JSON sorts keys and writes integers without a fraction")
    func canonical() {
        #expect(CanonicalJSON.text(["b": 1, "a": [true, .null, "x"]]) == #"{"a":[true,null,"x"],"b":1}"#)
        #expect(CanonicalJSON.text("\u{01}") == #""\u0001""#)
    }

    private static let page: JSON = [
        "actionablePromptIds": ["q-old", "q-new"],
        "items": [
            ["itemId": "m1", "sequence": 1, "body": ["kind": "message", "role": "assistant", "blocks": [["type": "text", "text": " Hi "]]]],
            ["itemId": "q-old", "sequence": 2, "revision": 1,
             "body": ["kind": "question", "question": "Old?", "options": [["id": "o1", "label": "Yes"]], "resolution": ["state": "answered"]]],
            ["itemId": "q-new", "sequence": 3, "revision": 4,
             "body": ["kind": "question", "resolution": ["state": "pending"],
                      "questions": [["id": "q1", "question": "Pick a fruit", "header": "Fruit", "multiSelect": false,
                                     "options": [["id": "c1", "label": "Apple"], ["id": "c2", "label": "Pear"]]]]]],
        ],
    ]

    @Test("newest assistant text and the pending, actionable question")
    func historyParts() throws {
        #expect(OrcaAgent.newestAssistantText(Self.page) == "Hi")
        let question = try #require(OrcaAgent.pendingQuestion(Self.page))
        #expect(question["itemId"] == "q-new")
        #expect(question["revision"] == 4)
        #expect(question["text"] == "Pick a fruit")
        #expect(question["header"] == "Fruit")
        #expect(question["answerable"] == true)
        #expect(question["groupAnswerable"] == true)
    }

    @Test("answer text: one line per question, labels in the question's order; stale picks throw")
    func answerText() throws {
        let question = try #require(OrcaAgent.pendingQuestion(Self.page))
        #expect(try OrcaAgent.answerText(question, ["optionId": "c2"]) == "Відповідь на твоє питання «Pick a fruit» → Pear")
        #expect(throws: OrcaAgent.Failure.self) { try OrcaAgent.answerText(question, ["optionId": "nope"]) }
    }

    @Test("an empty first.options does not fall back to body.options (JS: [] is truthy)")
    func emptyOptions() throws {
        let page: JSON = ["actionablePromptIds": ["q"], "items": [["itemId": "q", "sequence": 1, "revision": 1, "body": [
            "kind": "question", "resolution": ["state": "pending"], "options": [["id": "x", "label": "X"]],
            "questions": [["id": "q1", "question": "Free text?", "options": []]],
        ]]]]
        let question = try #require(OrcaAgent.pendingQuestion(page))
        #expect(question["options"] == .array([]))
        #expect(question["answerable"] == false)
        #expect(question["groupAnswerable"] == false)
    }
}
