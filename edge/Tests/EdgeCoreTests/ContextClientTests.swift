import Foundation
import Testing

@testable import EdgeCore

@Suite struct ContextObservationTests {
    private func json(_ o: ContextObservation) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(o)) as! [String: Any]
    }

    @Test func speechMatchesTheBackendShape() throws {
        var u = Utterance(t: 12.5, duration: 2, text: "Hello there", words: [])
        u.speakerBasis = .mouth
        let body = try json(.speech(u, personID: "6b1c"))
        #expect(body["kind"] as? String == "speech")
        #expect(body["t"] as? Double == 12.5)
        #expect(body["duration"] as? Double == 2)
        #expect(body["person_id"] as? String == "6b1c")
        #expect(body["text"] as? String == "Hello there")
        #expect((body["data"] as? [String: Any])?["speaker_basis"] as? String == "mouth")
    }

    @Test func unknownSpeakerAndPresenceLeaveOutWhatIsMissing() throws {
        let speech = try json(.speech(Utterance(t: 1, duration: 1, text: "Hi", words: []), personID: nil))
        #expect(speech["person_id"] == nil)
        #expect((speech["data"] as? [String: Any])?.isEmpty == true)
        let presence = try json(.presence(["a", "b"], at: 4))
        #expect(presence["kind"] as? String == "presence")
        #expect((presence["data"] as? [String: Any])?["people"] as? [String] == ["a", "b"])
        #expect(presence["text"] == nil)
    }
}
