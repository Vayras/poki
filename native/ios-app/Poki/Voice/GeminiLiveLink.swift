import AVFoundation
import Foundation

/// Bidirectional WebSocket transport + full-duplex PCM audio engine for Google's Gemini Live API
/// (`BidiGenerateContent`). Translates Gemini Live events into the Realtime event dialect `VoiceModel`
/// already handles so live audio, interruptions, transcripts, screenshots and phone tools work seamlessly.
final class GeminiLiveLink: NSObject, VoiceConnection, URLSessionWebSocketDelegate, @unchecked Sendable {
    static let endpoint = URL(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")!
    static let inputSampleRate: Double = 16_000
    static let defaultOutputSampleRate: Double = 24_000
    /// ~40 ms of 16 kHz mono Int16 PCM (640 samples * 2 bytes) for low-latency voice turn-taking.
    private static let inputChunkBytes = 1_280

    private let onEvent: @MainActor ([String: Any]) -> Void
    private let onClosed: @MainActor (String) -> Void
    private let model: String
    private let voiceName: String
    private let instructions: String
    private let tools: [[String: Any]]

    private var urlSession: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?

    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var playbackFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var inputBuffer = Data()
    private var holdsAudioSession = false
    private var capturesMicrophone = false
    private var audioObservers: [NSObjectProtocol] = []

    @MainActor private var diagnostics: (@MainActor (String) -> Void)?

    private let lock = NSLock()
    private var closing = false
    private var opened = false
    private var apiKey: String = ""
    private var resumptionHandle: String?
    private var isReconnecting = false
    private var resumptionRetries = 0
    private var setupContinuation: CheckedContinuation<Void, Error>?
    private var remoteVolume: Float = 1.0
    private var pendingAudioBuffers = 0
    private var playbackGeneration = 0
    private var isPlayingAudio = false
    private var turnAudioComplete = false
    private var activeResponseID: String?
    private var captionTurnOffsetMs = 1_000
    private var streamedOutputThisTurn = false
    private var pendingInputTranscript = ""
    private var pendingOutputTranscript = ""
    private var callNamesByID: [String: String] = [:]

    init(
        model: String,
        voiceName: String,
        instructions: String = VoiceDirect.realtimeInstructions,
        tools: [[String: Any]] = VoiceDirect.geminiTools,
        onEvent: @escaping @MainActor ([String: Any]) -> Void,
        onClosed: @escaping @MainActor (String) -> Void
    ) {
        self.model = model
        self.voiceName = voiceName
        self.instructions = instructions
        self.tools = tools
        self.onEvent = onEvent
        self.onClosed = onClosed
    }

    // MARK: - Protocol Payload Builders (pure & unit-testable)

    static func setupPayload(
        model: String,
        voiceName: String,
        instructions: String,
        tools: [[String: Any]],
        resumptionHandle: String? = nil
    ) -> [String: Any] {
        let modelPath = model.hasPrefix("models/") ? model : "models/\(model)"
        var resumption: [String: Any] = [:]
        if let handle = resumptionHandle, !handle.isEmpty {
            resumption["handle"] = handle
        }
        var setup: [String: Any] = [
            "model": modelPath,
            "generationConfig": [
                "responseModalities": ["AUDIO"],
                "speechConfig": [
                    "voiceConfig": [
                        "prebuiltVoiceConfig": [
                            "voiceName": voiceName
                        ]
                    ]
                ]
            ],
            "systemInstruction": [
                "parts": [["text": instructions]]
            ],
            "inputAudioTranscription": [String: Any](),
            "outputAudioTranscription": [String: Any](),
            "sessionResumption": resumption
        ]
        if !tools.isEmpty {
            setup["tools"] = [["functionDeclarations": tools]]
        }
        return ["setup": setup]
    }

    static func realtimeAudioPayload(_ pcm16k: Data) -> [String: Any] {
        [
            "realtimeInput": [
                "audio": [
                    "mimeType": "audio/pcm;rate=16000",
                    "data": pcm16k.base64EncodedString()
                ]
            ]
        ]
    }

    static func realtimeImagePayload(dataURL: String) -> [String: Any]? {
        guard dataURL.hasPrefix("data:"),
              let comma = dataURL.firstIndex(of: ",") else { return nil }
        let header = String(dataURL[dataURL.index(dataURL.startIndex, offsetBy: 5)..<comma])
        let mimeType = header.split(separator: ";").first.map(String.init) ?? "image/jpeg"
        let base64 = String(dataURL[dataURL.index(after: comma)...])
        guard !base64.isEmpty else { return nil }
        return [
            "realtimeInput": [
                "video": [
                    "mimeType": mimeType,
                    "data": base64
                ]
            ]
        ]
    }

    static func toolResponsePayload(callID: String, name: String, output: String) -> [String: Any] {
        var entry: [String: Any] = [
            "id": callID,
            "response": ["output": output]
        ]
        if !name.isEmpty {
            entry["name"] = name
        }
        return [
            "toolResponse": [
                "functionResponses": [entry]
            ]
        ]
    }

    static func clientTextPayload(_ text: String, turnComplete: Bool) -> [String: Any] {
        [
            "clientContent": [
                "turns": [
                    [
                        "role": "user",
                        "parts": [["text": text]]
                    ]
                ],
                "turnComplete": turnComplete
            ]
        ]
    }

    static func parseSampleRate(from mimeType: String?) -> Double {
        guard let mimeType else { return defaultOutputSampleRate }
        for part in mimeType.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed.hasPrefix("rate="), let rate = Double(trimmed.dropFirst(5)), rate > 0 {
                return rate
            }
        }
        return defaultOutputSampleRate
    }

    /// Translates a `VoiceModel` outgoing Realtime event into zero or more Gemini Live JSON envelopes.
    static func translateOutgoing(
        _ event: [String: Any],
        callNames: [String: String]
    ) -> (messages: [[String: Any]], clearsAudio: Bool) {
        guard let type = event["type"] as? String else { return ([], false) }
        switch type {
        case "response.cancel", "output_audio_buffer.clear":
            return ([], true)
        case "conversation.item.create", "response.item.create":
            guard let item = event["item"] as? [String: Any],
                  let itemType = item["type"] as? String else { return ([], false) }
            if itemType == "function_call_output",
               let callID = item["call_id"] as? String {
                let output = item["output"] as? String ?? ""
                let name = callNames[callID] ?? ""
                return ([toolResponsePayload(callID: callID, name: name, output: output)], false)
            }
            if itemType == "message", let content = item["content"] as? [[String: Any]] {
                let role = item["role"] as? String ?? "user"
                var messages: [[String: Any]] = []
                for part in content {
                    switch part["type"] as? String {
                    case "input_image":
                        if let url = part["image_url"] as? String,
                           let payload = realtimeImagePayload(dataURL: url) {
                            messages.append(payload)
                        }
                    case "input_text":
                        if let text = part["text"] as? String, !text.isEmpty {
                            // System/context notes are sent without forcing a new model turn.
                            messages.append(clientTextPayload(text, turnComplete: role != "system"))
                        }
                    case "input_audio":
                        if let base64 = part["audio"] as? String, !base64.isEmpty {
                            messages.append([
                                "realtimeInput": [
                                    "audio": [
                                        "mimeType": "audio/pcm;rate=24000",
                                        "data": base64
                                    ]
                                ]
                            ])
                        }
                    default:
                        break
                    }
                }
                return (messages, false)
            }
            return ([], false)
        default:
            return ([], false)
        }
    }

    // MARK: - VoiceConnection

    @MainActor
    func connect(secret: String, base: URL? = nil, microphone: Bool = true, direct: Bool = false) async throws {
        guard !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw VoiceError.noBridge
        }
        lock.withLock { apiKey = secret }
        try await openWebSocket(secret: secret, resumptionHandle: nil)

        if microphone {
            try startAudioEngine(captureMicrophone: true)
            diagnostics?("Gemini Live audio active (\(model), voice \(voiceName))")
        } else {
            try? startAudioEngine(captureMicrophone: false)
        }
        if let socket {
            startKeepaliveLoop(task: socket)
        }

        onEvent(["type": "session.created", "session": [:]])
    }

    @MainActor
    private func openWebSocket(secret: String, resumptionHandle: String?) async throws {
        var request = URLRequest(url: Self.endpoint, timeoutInterval: 20)
        request.setValue(secret, forHTTPHeaderField: "x-goog-api-key")

        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        let task = session.webSocketTask(with: request)
        self.urlSession = session
        self.socket = task
        task.resume()

        let setup = Self.setupPayload(
            model: model,
            voiceName: voiceName,
            instructions: instructions,
            tools: tools,
            resumptionHandle: resumptionHandle
        )
        guard sendJSON(setup) else {
            throw VoiceError.realtime(0, "Failed to encode Gemini Live setup message")
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [weak self] in
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    guard let self else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    self.lock.withLock {
                        if self.closing {
                            continuation.resume(throwing: CancellationError())
                        } else if self.opened {
                            continuation.resume()
                        } else {
                            self.setupContinuation = continuation
                        }
                    }
                    self.startReceiveLoop(task: task)
                }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(15))
                throw VoiceError.timeout("Gemini Live connection")
            }
            try await group.next()
            group.cancelAll()
        }
    }

    @MainActor
    private func reconnectWithResumptionHandle(reason: String) async {
        let (secret, handle): (String, String?) = lock.withLock {
            guard !closing, !isReconnecting, let handle = resumptionHandle, !handle.isEmpty else {
                return ("", nil)
            }
            isReconnecting = true
            opened = false
            return (apiKey, handle)
        }
        guard let handle, !secret.isEmpty else { return }

        diagnostics?("Gemini Live resuming session (\(reason))")
        pingTask?.cancel()
        pingTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil

        do {
            try await openWebSocket(secret: secret, resumptionHandle: handle)
            let stillActive = lock.withLock { () -> Bool in
                isReconnecting = false
                return !closing
            }
            guard stillActive else { return }
            if let socket { startKeepaliveLoop(task: socket) }
            diagnostics?("Gemini Live session resumed seamlessly")
        } catch {
            lock.withLock { isReconnecting = false }
            let message = VoiceDirect.scrubSecrets(error.localizedDescription)
            onClosed("Gemini Live reconnect failed: \(message)")
        }
    }

    func hasRemoteSpeech() async -> Bool {
        lock.withLock { pendingAudioBuffers > 0 }
    }

    @discardableResult
    func send(_ event: [String: Any]) -> Bool {
        let names = lock.withLock { callNamesByID }
        let translated = Self.translateOutgoing(event, callNames: names)
        if translated.clearsAudio {
            clearPlaybackQueue(notifyCleared: false)
        }
        var ok = true
        for message in translated.messages {
            ok = sendJSON(message) && ok
        }
        return ok
    }

    func setRemoteVolume(_ value: Double) {
        let clamped = Float(max(0, min(1, value)))
        lock.withLock { remoteVolume = clamped }
        playerNode?.volume = clamped
    }

    @MainActor
    func diagnose(_ write: @escaping @MainActor (String) -> Void) {
        diagnostics = write
    }

    @MainActor
    func close() {
        let continuation: CheckedContinuation<Void, Error>? = lock.withLock {
            if closing { return nil }
            closing = true
            let pending = setupContinuation
            setupContinuation = nil
            pendingAudioBuffers = 0
            isPlayingAudio = false
            turnAudioComplete = false
            return pending
        }
        continuation?.resume(throwing: CancellationError())
        pingTask?.cancel()
        pingTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil
        stopAudioEngine()
    }

    // MARK: - WebSocket I/O

    private func startKeepaliveLoop(task: URLSessionWebSocketTask) {
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                guard !Task.isCancelled, let self else { return }
                let alive = self.lock.withLock { !self.closing && self.opened }
                guard alive else { return }
                task.sendPing { [weak self] error in
                    if let error {
                        self?.handleSocketFailure(error)
                    }
                }
            }
        }
    }

    @discardableResult
    private func sendJSON(_ object: [String: Any]) -> Bool {
        guard let socket,
              JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else { return false }
        let isClosing = lock.withLock { closing }
        guard !isClosing else { return false }
        socket.send(.string(text)) { [weak self] error in
            if let error {
                self?.handleSocketFailure(error)
            }
        }
        return true
    }

    private func startReceiveLoop(task: URLSessionWebSocketTask) {
        receiveTask?.cancel()
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    guard let self else { return }
                    let rawData: Data
                    switch message {
                    case .string(let text):
                        rawData = Data(text.utf8)
                    case .data(let data):
                        rawData = data
                    @unknown default:
                        continue
                    }
                    if let json = (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any] {
                        self.handleServerMessage(json)
                    }
                } catch {
                    self?.handleSocketFailure(error)
                    return
                }
            }
        }
    }

    private func handleSocketFailure(_ error: Error) {
        let (wasOpened, continuation, shouldResume): (Bool, CheckedContinuation<Void, Error>?, Bool) = lock.withLock {
            if closing { return (false, nil, false) }
            let pending = setupContinuation
            setupContinuation = nil
            if pending != nil { return (opened, pending, false) }
            let canResume = opened && !isReconnecting && !(resumptionHandle ?? "").isEmpty && resumptionRetries < 2
            if canResume { resumptionRetries += 1 }
            return (opened, nil, canResume)
        }
        if let continuation {
            let reason = VoiceDirect.scrubSecrets(error.localizedDescription)
            continuation.resume(throwing: VoiceError.realtime(0, reason))
            return
        }
        guard wasOpened else { return }
        let reason = VoiceDirect.scrubSecrets(error.localizedDescription)
        Task { @MainActor [weak self] in
            if shouldResume {
                await self?.reconnectWithResumptionHandle(reason: "socket dropped: \(reason)")
            } else {
                self?.onClosed(reason)
            }
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        let detail = reason.flatMap { String(data: $0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = (detail?.isEmpty == false ? detail! : "Gemini Live closed (\(closeCode.rawValue))")
        let (wasOpened, continuation, shouldResume): (Bool, CheckedContinuation<Void, Error>?, Bool) = lock.withLock {
            if closing { return (false, nil, false) }
            let pending = setupContinuation
            setupContinuation = nil
            if pending != nil { return (opened, pending, false) }
            let recoverable = closeCode != .policyViolation && closeCode != .unsupportedData && closeCode != .invalid
            let canResume = recoverable && opened && !isReconnecting && !(resumptionHandle ?? "").isEmpty && resumptionRetries < 2
            if canResume { resumptionRetries += 1 }
            return (opened, nil, canResume)
        }
        if let continuation {
            continuation.resume(throwing: VoiceError.realtime(closeCode.rawValue, VoiceDirect.scrubSecrets(message)))
            return
        }
        guard wasOpened else { return }
        let clean = VoiceDirect.scrubSecrets(message)
        Task { @MainActor [weak self] in
            if shouldResume {
                await self?.reconnectWithResumptionHandle(reason: clean)
            } else {
                self?.onClosed(clean)
            }
        }
    }

    // MARK: - Server Event Translation

    func handleServerMessage(_ json: [String: Any]) {
        if json["setupComplete"] != nil {
            let continuation: CheckedContinuation<Void, Error>? = lock.withLock {
                opened = true
                resumptionRetries = 0
                let pending = setupContinuation
                setupContinuation = nil
                return pending
            }
            continuation?.resume()
            return
        }

        if let update = json["sessionResumptionUpdate"] as? [String: Any],
           update["resumable"] as? Bool == true,
           let handle = update["newHandle"] as? String, !handle.isEmpty {
            lock.withLock { resumptionHandle = handle }
            return
        }

        if let goAway = json["goAway"] as? [String: Any] {
            let left = (goAway["timeLeft"] as? String) ?? "soon"
            let canResume = lock.withLock { !(resumptionHandle ?? "").isEmpty }
            Task { @MainActor [weak self] in
                self?.diagnostics?("Gemini Live session expiring (\(left))")
                if canResume {
                    await self?.reconnectWithResumptionHandle(reason: "goAway \(left)")
                }
            }
            return
        }

        if let error = json["error"] as? [String: Any] {
            let code = (error["code"] as? Int) ?? 0
            let message = VoiceDirect.scrubSecrets((error["message"] as? String) ?? "Gemini Live error")
            let continuation: CheckedContinuation<Void, Error>? = lock.withLock {
                let pending = setupContinuation
                setupContinuation = nil
                return pending
            }
            if let continuation {
                continuation.resume(throwing: VoiceError.realtime(code, message))
            } else {
                emit(["type": "error", "error": ["message": message]])
            }
            return
        }

        if let serverContent = json["serverContent"] as? [String: Any] {
            handleServerContent(serverContent)
        }

        if let toolCall = json["toolCall"] as? [String: Any],
           let functionCalls = toolCall["functionCalls"] as? [[String: Any]] {
            flushInputTranscript()
            for call in functionCalls {
                let id = (call["id"] as? String) ?? UUID().uuidString
                guard let name = call["name"] as? String, !name.isEmpty else { continue }
                lock.withLock { callNamesByID[id] = name }
                let argsObj = call["args"] ?? [String: Any]()
                let argsString: String
                if JSONSerialization.isValidJSONObject(argsObj),
                   let data = try? JSONSerialization.data(withJSONObject: argsObj) {
                    argsString = String(decoding: data, as: UTF8.self)
                } else {
                    argsString = "{}"
                }
                emit([
                    "type": "response.output_item.done",
                    "item": [
                        "type": "function_call",
                        "call_id": id,
                        "name": name,
                        "arguments": argsString
                    ]
                ])
            }
        }
    }

    private func handleServerContent(_ content: [String: Any]) {
        if content["interrupted"] as? Bool == true {
            flushOutputTranscript()
            clearPlaybackQueue(notifyCleared: true)
            let finishedID: String? = lock.withLock {
                let id = activeResponseID
                activeResponseID = nil
                turnAudioComplete = false
                return id
            }
            emit(["type": "input_audio_buffer.speech_started"])
            if let finishedID {
                emit(["type": "response.done", "response": ["id": finishedID, "status": "cancelled", "status_details": ["reason": "turn_detected"]]])
            }
        }

        if let inputTranscription = content["inputTranscription"] as? [String: Any],
           let text = inputTranscription["text"] as? String, !text.isEmpty {
            let shouldSignalHearing: Bool = lock.withLock {
                let first = pendingInputTranscript.isEmpty
                pendingInputTranscript += text
                return first
            }
            if shouldSignalHearing {
                emit(["type": "input_audio_buffer.speech_started"])
            }
        }

        if let outputTranscription = content["outputTranscription"] as? [String: Any],
           let text = outputTranscription["text"] as? String, !text.isEmpty {
            flushInputTranscript()
            ensureResponseCreated()
            let offsetMs: Int = lock.withLock {
                pendingOutputTranscript += text
                streamedOutputThisTurn = true
                return captionTurnOffsetMs
            }
            emit([
                "type": "session.output_transcript.delta",
                "delta": text,
                "start_ms": offsetMs,
                "end_ms": offsetMs
            ])
        }

        if let modelTurn = content["modelTurn"] as? [String: Any],
           let parts = modelTurn["parts"] as? [[String: Any]] {
            flushInputTranscript()
            ensureResponseCreated()
            for part in parts {
                if let inlineData = part["inlineData"] as? [String: Any],
                   let mimeType = inlineData["mimeType"] as? String,
                   mimeType.lowercased().hasPrefix("audio/pcm"),
                   let base64 = inlineData["data"] as? String,
                   let pcmData = Data(base64Encoded: base64), !pcmData.isEmpty {
                    let rate = Self.parseSampleRate(from: mimeType)
                    enqueueOutputPCM(pcmData, sampleRate: rate)
                } else if part["thought"] as? Bool != true,
                          let text = part["text"] as? String, !text.isEmpty {
                    lock.withLock {
                        if pendingOutputTranscript.isEmpty {
                            pendingOutputTranscript = text
                        }
                    }
                }
            }
        }

        if content["turnComplete"] as? Bool == true {
            flushInputTranscript()
            flushOutputTranscript()
            let (finishedID, shouldStopAudio): (String?, Bool) = lock.withLock {
                turnAudioComplete = true
                let id = activeResponseID
                activeResponseID = nil
                let stopNow = isPlayingAudio && pendingAudioBuffers == 0
                if stopNow { isPlayingAudio = false }
                return (id, stopNow)
            }
            if let finishedID {
                emit(["type": "response.done", "response": ["id": finishedID, "status": "completed"]])
            }
            if shouldStopAudio {
                emit(["type": "output_audio_buffer.stopped"])
            }
        }
    }

    private func ensureResponseCreated() {
        let newID: String? = lock.withLock {
            guard activeResponseID == nil else { return nil }
            let id = "gemini-\(UUID().uuidString.prefix(8).lowercased())"
            activeResponseID = id
            turnAudioComplete = false
            streamedOutputThisTurn = false
            captionTurnOffsetMs += 1_000
            return id
        }
        if let newID {
            emit(["type": "response.created", "response": ["id": newID]])
        }
    }

    private func flushInputTranscript() {
        let text: String = lock.withLock {
            let current = pendingInputTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            pendingInputTranscript = ""
            return current
        }
        guard !text.isEmpty else { return }
        emit(["type": "input_audio_buffer.speech_stopped"])
        emit(["type": "conversation.item.input_audio_transcription.completed", "transcript": text])
    }

    private func flushOutputTranscript() {
        let (text, alreadyStreamed): (String, Bool) = lock.withLock {
            let current = pendingOutputTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            let streamed = streamedOutputThisTurn
            pendingOutputTranscript = ""
            streamedOutputThisTurn = false
            return (current, streamed)
        }
        guard !text.isEmpty, !alreadyStreamed else { return }
        emit(["type": "response.output_audio_transcript.done", "transcript": text])
    }

    private func emit(_ event: [String: Any]) {
        Task { @MainActor [weak self] in
            self?.onEvent(event)
        }
    }

    // MARK: - Full-Duplex Audio Engine (16 kHz Input, 24 kHz Output)

    @MainActor
    private func startAudioEngine(captureMicrophone: Bool) throws {
        capturesMicrophone = captureMicrophone
        installAudioSessionObservers()
        try configureAndStartEngine(captureMicrophone: captureMicrophone)
    }

    @MainActor
    private func configureAndStartEngine(captureMicrophone: Bool) throws {
        let avSession = AVAudioSession.sharedInstance()
        try avSession.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try avSession.setPreferredSampleRate(Self.defaultOutputSampleRate)
        try avSession.setActive(true)
        holdsAudioSession = true

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)

        let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Self.defaultOutputSampleRate, channels: 1, interleaved: false)!
        engine.connect(player, to: engine.mainMixerNode, format: outFormat)
        player.volume = lock.withLock { remoteVolume }

        if captureMicrophone {
            let inputNode = engine.inputNode
            try? inputNode.setVoiceProcessingEnabled(true)
            let hwFormat = inputNode.outputFormat(forBus: 0)
            let targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Self.inputSampleRate, channels: 1, interleaved: true)!
            let converter = AVAudioConverter(from: hwFormat, to: targetFormat)
            self.converter = converter

            inputNode.installTap(onBus: 0, bufferSize: 2048, format: hwFormat) { [weak self] buffer, _ in
                self?.processMicrophoneBuffer(buffer, targetFormat: targetFormat)
            }
        }

        engine.prepare()
        try engine.start()
        player.play()

        self.engine = engine
        self.playerNode = player
        self.playbackFormat = outFormat
    }

    @MainActor
    private func installAudioSessionObservers() {
        removeAudioSessionObservers()
        let center = NotificationCenter.default
        let interruption = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let rawType = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
            let rawOptions = (notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? NSNumber)?.uintValue ?? 0
            Task { @MainActor [weak self] in
                guard let self, let rawType, let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
                let stillOpen = self.lock.withLock { !self.closing && self.opened }
                guard stillOpen else { return }
                if type == .ended && AVAudioSession.InterruptionOptions(rawValue: rawOptions).contains(.shouldResume) {
                    self.restartAudioEngineAfterRouteOrInterruption("audio interruption ended")
                }
            }
        }
        let routeChange = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let rawReason = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue
            Task { @MainActor [weak self] in
                guard let self, let rawReason, let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason) else { return }
                guard reason == .newDeviceAvailable || reason == .oldDeviceUnavailable else { return }
                let stillOpen = self.lock.withLock { !self.closing && self.opened }
                guard stillOpen else { return }
                self.restartAudioEngineAfterRouteOrInterruption("audio route changed")
            }
        }
        audioObservers = [interruption, routeChange]
    }

    @MainActor
    private func removeAudioSessionObservers() {
        for observer in audioObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        audioObservers.removeAll()
    }

    @MainActor
    private func restartAudioEngineAfterRouteOrInterruption(_ reason: String) {
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            playerNode?.stop()
            engine.stop()
        }
        self.engine = nil
        self.playerNode = nil
        self.playbackFormat = nil
        self.converter = nil
        lock.withLock {
            inputBuffer.removeAll()
            playbackGeneration &+= 1
            pendingAudioBuffers = 0
            isPlayingAudio = false
        }
        do {
            try configureAndStartEngine(captureMicrophone: capturesMicrophone)
            diagnostics?("Gemini Live audio recovered (\(reason))")
        } catch {
            diagnostics?("Gemini Live audio recovery failed (\(reason)): \(error.localizedDescription)")
        }
    }

    @MainActor
    private func stopAudioEngine() {
        removeAudioSessionObservers()
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            playerNode?.stop()
            engine.stop()
        }
        engine = nil
        playerNode = nil
        playbackFormat = nil
        converter = nil
        lock.withLock { inputBuffer.removeAll() }
        if holdsAudioSession {
            holdsAudioSession = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func processMicrophoneBuffer(_ buffer: AVAudioPCMBuffer, targetFormat: AVAudioFormat) {
        guard let converter else { return }
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let outFrames = AVAudioFrameCount(max(1, Int(ceil(Double(buffer.frameLength) * ratio))))
        guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outFrames) else { return }

        var provided = false
        var error: NSError?
        let status = converter.convert(to: converted, error: &error) { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, error == nil, converted.frameLength > 0,
              let channelData = converted.int16ChannelData else { return }

        let byteCount = Int(converted.frameLength) * MemoryLayout<Int16>.size
        let chunk = Data(bytes: channelData[0], count: byteCount)

        var readyChunks: [Data] = []
        lock.withLock {
            guard !closing, opened else { return }
            inputBuffer.append(chunk)
            while inputBuffer.count >= Self.inputChunkBytes {
                readyChunks.append(inputBuffer.prefix(Self.inputChunkBytes))
                inputBuffer.removeFirst(Self.inputChunkBytes)
            }
        }

        for pcm in readyChunks {
            _ = sendJSON(Self.realtimeAudioPayload(pcm))
        }
    }

    private func enqueueOutputPCM(_ pcmData: Data, sampleRate: Double) {
        guard let playerNode, let playbackFormat else { return }
        let sampleCount = pcmData.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return }

        guard let sourceFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let sourceBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(sampleCount)),
              let floatChannel = sourceBuffer.floatChannelData?[0] else { return }
        sourceBuffer.frameLength = AVAudioFrameCount(sampleCount)

        pcmData.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            let scale: Float = 1.0 / 32768.0
            for i in 0..<sampleCount {
                floatChannel[i] = Float(Int16(littleEndian: samples[i])) * scale
            }
        }

        let bufferToPlay: AVAudioPCMBuffer
        if abs(sampleRate - playbackFormat.sampleRate) > 1.0,
           let resampler = AVAudioConverter(from: sourceFormat, to: playbackFormat) {
            let ratio = playbackFormat.sampleRate / sampleRate
            let outFrames = AVAudioFrameCount(max(1, Int(ceil(Double(sampleCount) * ratio))))
            if let resampled = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: outFrames) {
                var provided = false
                var err: NSError?
                _ = resampler.convert(to: resampled, error: &err) { _, outStatus in
                    if provided { outStatus.pointee = .noDataNow; return nil }
                    provided = true
                    outStatus.pointee = .haveData
                    return sourceBuffer
                }
                bufferToPlay = (err == nil && resampled.frameLength > 0) ? resampled : sourceBuffer
            } else {
                bufferToPlay = sourceBuffer
            }
        } else {
            bufferToPlay = sourceBuffer
        }

        let (shouldEmitStarted, generation): (Bool, Int) = lock.withLock {
            pendingAudioBuffers += 1
            let gen = playbackGeneration
            if !isPlayingAudio {
                isPlayingAudio = true
                return (true, gen)
            }
            return (false, gen)
        }
        if shouldEmitStarted {
            emit(["type": "output_audio_buffer.started"])
        }

        if !playerNode.isPlaying {
            playerNode.play()
        }
        playerNode.scheduleBuffer(bufferToPlay, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            guard let self else { return }
            let shouldEmitStopped: Bool = self.lock.withLock {
                guard self.playbackGeneration == generation else { return false }
                self.pendingAudioBuffers = max(0, self.pendingAudioBuffers - 1)
                if self.pendingAudioBuffers == 0 && self.turnAudioComplete && self.isPlayingAudio {
                    self.isPlayingAudio = false
                    return true
                }
                return false
            }
            if shouldEmitStopped {
                self.emit(["type": "output_audio_buffer.stopped"])
            }
        }
    }

    private func clearPlaybackQueue(notifyCleared: Bool) {
        let hadAudio: Bool = lock.withLock {
            let was = isPlayingAudio || pendingAudioBuffers > 0
            playbackGeneration &+= 1
            pendingAudioBuffers = 0
            isPlayingAudio = false
            turnAudioComplete = false
            return was
        }
        if let playerNode {
            playerNode.stop()
            playerNode.play()
        }
        if notifyCleared && hadAudio {
            emit(["type": "output_audio_buffer.cleared"])
        }
    }
}
