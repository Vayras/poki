import XCTest
@testable import Poki

@MainActor
final class GeminiLiveTests: XCTestCase {
    private var isolated: IsolatedTestStorage!

    override func setUp() async throws {
        isolated = try IsolatedTestStorage(prefix: "gemini-live")
    }

    override func tearDown() async throws {
        try isolated?.tearDown()
    }

    // MARK: - Protocol payload tests

    func testSetupPayloadIncludesAudioModalityVoiceToolsAndTranscriptions() {
        let payload = GeminiLiveLink.setupPayload(
            model: "gemini-2.5-flash-native-audio-preview-12-2025",
            voiceName: "Kore",
            instructions: "You are Poki.",
            tools: VoiceDirect.geminiTools
        )
        let setup = payload["setup"] as? [String: Any]
        XCTAssertEqual(setup?["model"] as? String, "models/gemini-2.5-flash-native-audio-preview-12-2025")

        let genConfig = setup?["generationConfig"] as? [String: Any]
        XCTAssertEqual(genConfig?["responseModalities"] as? [String], ["AUDIO"])
        let speech = genConfig?["speechConfig"] as? [String: Any]
        let voice = (speech?["voiceConfig"] as? [String: Any])?["prebuiltVoiceConfig"] as? [String: Any]
        XCTAssertEqual(voice?["voiceName"] as? String, "Kore")

        XCTAssertNotNil(setup?["inputAudioTranscription"])
        XCTAssertNotNil(setup?["outputAudioTranscription"])
        XCTAssertNotNil(setup?["sessionResumption"])

        let resumed = GeminiLiveLink.setupPayload(
            model: "gemini-2.5-flash-native-audio-preview-12-2025",
            voiceName: "Kore",
            instructions: "You are Poki.",
            tools: [],
            resumptionHandle: "handle-abc-123"
        )
        let resumedSetup = resumed["setup"] as? [String: Any]
        XCTAssertEqual((resumedSetup?["sessionResumption"] as? [String: Any])?["handle"] as? String, "handle-abc-123")

        let tools = setup?["tools"] as? [[String: Any]]
        let decls = tools?.first?["functionDeclarations"] as? [[String: Any]]
        let names = decls?.compactMap { $0["name"] as? String } ?? []
        XCTAssertEqual(Set(names), Set(VoiceDirect.localTools + [VoiceDirect.cancelCurrentTask]))
        // Gemini rejects `additionalProperties` inside Schema definitions.
        let jsonData = try? JSONSerialization.data(withJSONObject: payload)
        let jsonString = jsonData.map { String(decoding: $0, as: UTF8.self) } ?? ""
        XCTAssertFalse(jsonString.contains("additionalProperties"))
    }

    func testTranslateOutgoingFunctionCallOutputAndScreenshot() {
        let toolOut = GeminiLiveLink.translateOutgoing(
            ["type": "conversation.item.create", "item": [
                "type": "function_call_output",
                "call_id": "call-42",
                "output": "opened Notes"
            ]],
            callNames: ["call-42": "open_app"]
        )
        XCTAssertFalse(toolOut.clearsAudio)
        XCTAssertEqual(toolOut.messages.count, 1)
        let responses = (toolOut.messages.first?["toolResponse"] as? [String: Any])?["functionResponses"] as? [[String: Any]]
        XCTAssertEqual(responses?.first?["id"] as? String, "call-42")
        XCTAssertEqual(responses?.first?["name"] as? String, "open_app")
        XCTAssertEqual((responses?.first?["response"] as? [String: Any])?["output"] as? String, "opened Notes")

        let screenshot = GeminiLiveLink.translateOutgoing(
            ["type": "conversation.item.create", "item": [
                "type": "message",
                "role": "user",
                "content": [["type": "input_image", "image_url": "data:image/jpeg;base64,AAAA"]]
            ]],
            callNames: [:]
        )
        XCTAssertEqual(screenshot.messages.count, 1)
        let video = (screenshot.messages.first?["realtimeInput"] as? [String: Any])?["video"] as? [String: Any]
        XCTAssertEqual(video?["mimeType"] as? String, "image/jpeg")
        XCTAssertEqual(video?["data"] as? String, "AAAA")

        let cancel = GeminiLiveLink.translateOutgoing(["type": "output_audio_buffer.clear"], callNames: [:])
        XCTAssertTrue(cancel.clearsAudio)
        XCTAssertTrue(cancel.messages.isEmpty)
    }

    func testParseSampleRateFromMimeType() {
        XCTAssertEqual(GeminiLiveLink.parseSampleRate(from: "audio/pcm;rate=24000"), 24_000)
        XCTAssertEqual(GeminiLiveLink.parseSampleRate(from: "audio/pcm; rate=16000"), 16_000)
        XCTAssertEqual(GeminiLiveLink.parseSampleRate(from: nil), 24_000)
    }

    func testServerMessageTranslatesTranscriptsInterruptionsAndToolCalls() async {
        var events: [[String: Any]] = []
        let link = GeminiLiveLink(
            model: ModelCatalog.voiceGeminiDefault,
            voiceName: "Kore",
            onEvent: { events.append($0) },
            onClosed: { _ in }
        )

        link.handleServerMessage([
            "serverContent": [
                "inputTranscription": ["text": "Open Notes"]
            ]
        ])
        link.handleServerMessage([
            "toolCall": [
                "functionCalls": [
                    ["id": "g-call-1", "name": "open_app", "args": ["app": "Notes"]]
                ]
            ]
        ])
        link.handleServerMessage([
            "serverContent": [
                "outputTranscription": ["text": "Opening Notes now."],
                "turnComplete": true
            ]
        ])

        try? await Task.sleep(for: .milliseconds(50))

        XCTAssertTrue(events.contains { ($0["type"] as? String) == "conversation.item.input_audio_transcription.completed" && ($0["transcript"] as? String) == "Open Notes" })
        XCTAssertTrue(events.contains { event in
            guard (event["type"] as? String) == "response.output_item.done",
                  let item = event["item"] as? [String: Any] else { return false }
            return (item["call_id"] as? String) == "g-call-1" && (item["name"] as? String) == "open_app"
        })
        XCTAssertTrue(events.contains { ($0["type"] as? String) == "session.output_transcript.delta" && ($0["delta"] as? String) == "Opening Notes now." })
        XCTAssertTrue(events.contains { ($0["type"] as? String) == "response.done" })
    }

    // MARK: - Account, Catalog, and VoiceModel integration tests

    func testGeminiAccountSelectionVoicesAndModelDiscovery() throws {
        let storage = isolated.storage
        try ModelKeys.save("AIzaSyTestGeminiKey123456", for: .gemini, storage: storage)

        XCTAssertEqual(VoiceDirect.account(in: storage), .gemini)
        XCTAssertEqual(VoiceDirect.apiKey(in: storage), "AIzaSyTestGeminiKey123456")
        XCTAssertEqual(VoiceCatalog.voice(for: .gemini, in: storage), .kore)
        XCTAssertEqual(LiveVoiceOption.puck.geminiVoiceName, "Puck")

        VoiceCatalog.setVoice(.puck, for: .gemini, in: storage)
        XCTAssertEqual(VoiceCatalog.voice(for: .gemini, in: storage), .puck)

        // ModelCatalog.store should pick up bidiGenerateContent models into models.listed.voice.gemini.
        let catalogJSON: [String: Any] = [
            "models": [
                ["name": "models/gemini-3.8-flash", "supportedGenerationMethods": ["generateContent"]],
                ["name": "models/gemini-3.8-live", "supportedGenerationMethods": ["bidiGenerateContent"]],
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: catalogJSON)
        _ = try ModelCatalog.store(data, for: .gemini, storage: storage)
        let voiceIDs = ModelCatalog.voiceChoices(for: .gemini, storage: storage).map(\.id)
        XCTAssertTrue(voiceIDs.contains(ModelCatalog.voiceGeminiDefault))
        XCTAssertTrue(voiceIDs.contains("gemini-3.8-live"))
        XCTAssertTrue(ProviderRef.account(.gemini).uses.contains(.voice))
    }

    func testVoiceModelStartsGeminiSessionAndExecutesPhoneTool() async throws {
        let storage = isolated.storage
        try ModelKeys.save("AIzaSyTestGeminiKey999999", for: .gemini, storage: storage)
        VoiceCatalog.setVoice(.aoede, for: .gemini, in: storage)

        final class FakeGeminiConnection: VoiceConnection, @unchecked Sendable {
            let onEvent: @MainActor ([String: Any]) -> Void
            var connectedSecret: String?
            var sent: [[String: Any]] = []

            init(onEvent: @escaping @MainActor ([String: Any]) -> Void) {
                self.onEvent = onEvent
            }

            @MainActor func connect(secret: String, base: URL?, microphone: Bool, direct: Bool) async throws {
                connectedSecret = secret
                onEvent(["type": "session.created", "session": [:]])
            }

            @discardableResult func send(_ event: [String: Any]) -> Bool {
                sent.append(event)
                return true
            }

            func setRemoteVolume(_ value: Double) {}
            @MainActor func diagnose(_ write: @escaping @MainActor (String) -> Void) {}
            @MainActor func close() {}
        }

        var capturedModel: String?
        var capturedVoice: String?
        var fake: FakeGeminiConnection?
        var ranTool: String?

        let voice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: { name, _, _ in
                ranTool = name
                return ("app: Notes", false, nil)
            },
            readyCue: {},
            geminiConnection: { model, voiceName, onEvent, _ in
                capturedModel = model
                capturedVoice = voiceName
                let conn = FakeGeminiConnection(onEvent: onEvent)
                fake = conn
                return conn
            },
            storage: storage
        )

        XCTAssertTrue(voice.canTalkLive)
        await voice.start(microphone: false)

        XCTAssertEqual(capturedModel, ModelCatalog.voiceGeminiDefault)
        XCTAssertEqual(capturedVoice, "Aoede")
        XCTAssertEqual(fake?.connectedSecret, "AIzaSyTestGeminiKey999999")
        XCTAssertEqual(voice.phase, .listening)

        fake?.onEvent([
            "type": "response.output_item.done",
            "item": [
                "type": "function_call",
                "call_id": "gem-1",
                "name": "look",
                "arguments": "{}"
            ]
        ])
        try? await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(ranTool, "look")
        let delivered = fake?.sent.contains { event in
            guard let item = event["item"] as? [String: Any] else { return false }
            return (item["type"] as? String) == "function_call_output" && (item["call_id"] as? String) == "gem-1"
        } ?? false
        XCTAssertTrue(delivered)
        voice.stop()
    }
}
