import Foundation

@MainActor
final class HaasRealtimeClient {
    private enum State { case idle, connecting, connected, finishing, finished, failed, cancelled }
    private struct Waiter {
        let id: UUID
        let condition: () -> Bool
        let continuation: CheckedContinuation<Void, Error>
        let deadline: Task<Void, Never>
    }

    private let server: HaasSpeechServer
    private let onEvent: @MainActor (HaasRealtimeEvent) -> Void
    private var state: State = .idle
    private var session: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var dictionarySocket: URLSessionWebSocketTask?
    private var dictionaryReceiver: Task<Void, Never>?
    private var dictionarySender: Task<Void, Never>?
    private var dictionaryQueue: AsyncStream<URLSessionWebSocketTask.Message>.Continuation?
    private var dictionaryDeadline: Task<Void, Never>?
    private var comparison: HaasDictionaryComparison?
    private var sendTail: Task<Void, Error>?
    private var waiter: Waiter?
    private var transcript = HaasRealtimeTranscript()
    private var failure: Error?
    private var sessionCreated = false
    private var sessionConfigured = false
    private var drainRequested = false
    private var drainAcknowledged = false
    private var pendingAudioBytes = 0
    private let maximumPendingAudioBytes = 1_048_576

    init(configuration: HaasRuntimeConfiguration, onEvent: @escaping @MainActor (HaasRealtimeEvent) -> Void) {
        server = HaasSpeechServer(configuration: configuration)
        self.onEvent = onEvent
        server.onUnexpectedExit = { [weak self] error in self?.fail(error) }
    }

    deinit {
        receiveTask?.cancel()
        dictionaryQueue?.finish()
        dictionaryReceiver?.cancel()
        dictionarySender?.cancel()
        dictionaryDeadline?.cancel()
        dictionarySocket?.cancel(with: .goingAway, reason: nil)
        sendTail?.cancel()
        socket?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
    }

    nonisolated static func transcriptionSettings(vocabulary: String) -> [String: Any] {
        var transcription: [String: Any] = ["model": HaasRuntimeConfiguration.modelID, "language": "ja"]
        let keywords = vocabulary.split(separator: "\n").compactMap(keyword)
        if !keywords.isEmpty {
            // 強さは登録語数に応じてエンジンに調整させる。固定で強くすると無関係な語も置き換わる。
            transcription["keywords"] = keywords
            transcription["keywords_guard"] = true
        }
        return transcription
    }

    // 1.5 が区切りとみなす全角記号を含む表記や読みは、アプリ側の照合だけに使う。
    private nonisolated static func keyword(_ line: Substring) -> String? {
        let fields = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        let name = String(fields[0])
        guard !name.isEmpty, !name.contains("＝") else { return nil }
        guard fields.count == 2 else { return name }
        let readings = fields[1].split(separator: ",").filter { reading in
            !reading.contains(where: { $0 == "、" || $0 == "，" || $0 == "＝" })
        }
        return readings.isEmpty ? name : name + "=" + readings.joined(separator: ",")
    }

    func connect(vocabulary: String, comparison: HaasDictionaryComparison) async throws {
        guard state == .idle else { throw HaasRuntimeError.protocolViolation("接続はセッションごとに一度だけ開始します。") }
        state = .connecting
        do {
            let baseURL = try await server.start()
            try checkActive()
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 15
            configuration.timeoutIntervalForResource = 3_600
            let session = URLSession(configuration: configuration)
            self.session = session
            try await verifyRuntime(baseURL: baseURL, session: session)
            try checkActive()

            guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
                throw HaasRuntimeError.protocolViolation("接続先 URL が不正です。")
            }
            components.scheme = "ws"
            components.path = "/v1/realtime"
            components.queryItems = [URLQueryItem(name: "model", value: HaasRuntimeConfiguration.modelID)]
            guard let url = components.url else { throw HaasRuntimeError.protocolViolation("接続先 URL が不正です。") }
            let socket = session.webSocketTask(with: url)
            socket.maximumMessageSize = 1_048_576
            self.socket = socket
            socket.resume()
            receiveTask = startReceiving(socket, fromDictionary: false)
            try await waitUntil("接続", seconds: 15) { self.sessionCreated }

            try await send(Self.sessionUpdate(Self.transcriptionSettings(vocabulary: "")))
            try await waitUntil("設定", seconds: 15) { self.sessionConfigured }
            try checkActive()
            let settings = Self.transcriptionSettings(vocabulary: vocabulary)
            if settings["keywords"] != nil {
                startDictionary(session.webSocketTask(with: url), settings: settings, comparison: comparison)
            }
            state = .connected
        } catch {
            fail(error)
            throw failure ?? error
        }
    }

    private static func sessionUpdate(_ transcription: [String: Any]) -> [String: Any] {
        [
            "type": "session.update", "event_id": UUID().uuidString,
            "session": [
                "type": "transcription",
                "audio": ["input": [
                    "format": ["type": "audio/pcm", "rate": Int(HaasPCMConverter.outputSampleRate)],
                    "transcription": transcription,
                    "turn_detection": [
                        "type": "server_vad", "threshold": 0.5,
                        "prefix_padding_ms": 200, "silence_duration_ms": 500,
                    ],
                ]],
            ],
        ]
    }

    // 辞書なしの認識を主経路とし、同じサーバーに同じ音声を送る。補助側が遅れても録音は止めない。
    private func startDictionary(
        _ socket: URLSessionWebSocketTask, settings: [String: Any], comparison: HaasDictionaryComparison
    ) {
        let (queue, continuation) = AsyncStream<URLSessionWebSocketTask.Message>.makeStream(bufferingPolicy: .bufferingOldest(128))
        self.comparison = comparison
        dictionaryQueue = continuation
        dictionarySocket = socket
        socket.maximumMessageSize = 1_048_576
        socket.resume()
        dictionaryReceiver = startReceiving(socket, fromDictionary: true)
        dictionarySender = Task { [weak self] in
            do {
                try await socket.send(Self.message(Self.sessionUpdate(settings)))
                for await message in queue {
                    try Task.checkCancellation()
                    try await socket.send(message)
                }
            } catch {
                if !Task.isCancelled { self?.usePlainTranscript() }
            }
        }
    }

    private func usePlainTranscript() {
        let pending = comparison?.unverified ?? []
        closeDictionary()
        do {
            for event in pending { try receive(event) }
        } catch {
            fail(error)
        }
    }

    private func closeDictionary() {
        comparison = nil
        dictionaryDeadline?.cancel()
        dictionaryDeadline = nil
        dictionaryQueue?.finish()
        dictionaryQueue = nil
        dictionarySender?.cancel()
        dictionarySender = nil
        dictionaryReceiver?.cancel()
        dictionaryReceiver = nil
        dictionarySocket?.cancel(with: .normalClosure, reason: nil)
        dictionarySocket = nil
    }

    /// `data` は 24 kHz・モノラル・16 bit リトルエンディアンの PCM (録音側で変換済み)。
    func sendAudioChunk(_ data: Data) async throws {
        try checkActive()
        guard state == .connected else { throw HaasRuntimeError.notConnected }
        guard data.count.isMultiple(of: MemoryLayout<Int16>.size) else {
            let error = HaasRuntimeError.invalidAudio
            fail(error)
            throw error
        }
        guard pendingAudioBytes + data.count <= maximumPendingAudioBytes else {
            let error = HaasRuntimeError.audioBacklog
            fail(error)
            throw error
        }
        pendingAudioBytes += data.count
        do {
            let previous = sendTail
            let task = Task { [weak self] in
                defer { self?.pendingAudioBytes -= data.count }
                try await previous?.value
                try Task.checkCancellation()
                guard let self else { throw CancellationError() }
                try self.checkActive()
                if !data.isEmpty {
                    try await self.send(["type": "input_audio_buffer.append", "audio": data.base64EncodedString()])
                }
            }
            sendTail = task
            try await task.value
        } catch {
            fail(error)
            throw failure ?? error
        }
    }

    func finish() async throws -> String {
        if state == .finished { return transcript.fullText }
        try checkActive()
        guard state == .connected else { throw HaasRuntimeError.notConnected }
        state = .finishing
        do {
            try await sendTail?.value
            try checkActive()
            // 手動モードへの切り替えで、末尾の無音を再認識せず VAD の最後の発話を確定する。
            // https://github.com/nyosegawa/speech.cpp/blob/v0.20.1/tools/common/realtime-session.cpp#L508-L514
            drainRequested = true
            try await send([
                "type": "session.update", "event_id": UUID().uuidString,
                "session": ["type": "transcription", "audio": ["input": ["turn_detection": NSNull()]]],
            ])
            try await waitUntil("最後の区間の認識", seconds: 60) {
                self.drainAcknowledged && self.transcript.isComplete && self.comparison?.waitingForDictionary != true
            }
            try checkActive()
            let text = transcript.fullText
            state = .finished
            closeConnection()
            return text
        } catch {
            fail(error)
            throw failure ?? error
        }
    }

    func cancel() {
        guard state != .finished, state != .cancelled, state != .failed else { return }
        state = .cancelled
        failure = CancellationError()
        resolveWaiter(throwing: CancellationError())
        closeConnection()
    }

    private func startReceiving(_ socket: URLSessionWebSocketTask, fromDictionary: Bool) -> Task<Void, Never> {
        Task { [weak self] in
            do {
                while !Task.isCancelled {
                    let message = try await socket.receive()
                    guard let self else { return }
                    guard self.state == .connecting || self.state == .connected || self.state == .finishing else { return }
                    let data: Data
                    switch message {
                    case .string(let string): data = Data(string.utf8)
                    case .data(let bytes): data = bytes
                    @unknown default: throw HaasRuntimeError.protocolViolation("未知の応答形式です。")
                    }
                    let event = try JSONDecoder().decode(HaasServerEvent.self, from: data)
                    guard !Task.isCancelled else { return }
                    try self.route(event, fromDictionary: fromDictionary)
                }
            } catch {
                guard !Task.isCancelled else { return }
                if fromDictionary { self?.usePlainTranscript() } else { self?.fail(error) }
            }
        }
    }

    private func route(_ event: HaasServerEvent, fromDictionary: Bool) throws {
        guard comparison != nil else {
            if !fromDictionary { try receive(event) }
            return
        }
        if fromDictionary && (event.type == "error" || event.type.hasSuffix(".failed")) {
            usePlainTranscript()
            return
        }
        let ready = comparison?.receive(event, fromDictionary: fromDictionary)
        if comparison?.waitingForDictionary != true {
            dictionaryDeadline?.cancel()
            dictionaryDeadline = nil
        } else if dictionaryDeadline == nil {
            dictionaryDeadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                self?.usePlainTranscript()
            }
        }
        if let ready { try receive(ready) }
    }

    private func receive(_ event: HaasServerEvent) throws {
        if event.type == "session.created" { sessionCreated = true }
        if event.type == "session.updated" {
            guard let input = event.session?.audio.input else {
                throw HaasRuntimeError.protocolViolation("セッション設定がありません。")
            }
            if state == .connecting, input.turnDetection?.type == "server_vad" {
                sessionConfigured = true
            } else if state == .finishing, drainRequested, input.turnDetection == nil {
                drainAcknowledged = true
            }
        }
        let isProvisional = event.type == "conversation.item.input_audio_transcription.delta"
            || event.type == "input_audio_buffer.speech_started"
        if !(state == .finishing && isProvisional) {
            for output in try transcript.receive(event) {
                guard state == .connecting || state == .connected || state == .finishing else { return }
                onEvent(output)
            }
        }
        if waiter?.condition() == true { resolveWaiter() }
    }

    private static func message(_ object: [String: Any]) throws -> URLSessionWebSocketTask.Message {
        let data = try JSONSerialization.data(withJSONObject: object)
        guard let text = String(data: data, encoding: .utf8) else { throw HaasRuntimeError.invalidAudio }
        return .string(text)
    }

    private func send(_ object: [String: Any]) async throws {
        try checkActive()
        guard let socket else { throw HaasRuntimeError.notConnected }
        let message = try Self.message(object)
        if let dictionaryQueue, case .dropped = dictionaryQueue.yield(message) { usePlainTranscript() }
        try await socket.send(message)
        try checkActive()
    }

    private func waitUntil(_ operation: String, seconds: Double, condition: @escaping () -> Bool) async throws {
        try checkActive()
        if condition() { return }
        guard waiter == nil else { throw HaasRuntimeError.protocolViolation("同時に複数の応答を待機しています。") }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let id = UUID()
                let deadline = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                    guard self?.waiter?.id == id else { return }
                    self?.resolveWaiter(throwing: HaasRuntimeError.timeout(operation))
                }
                waiter = Waiter(id: id, condition: condition, continuation: continuation, deadline: deadline)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel() }
        }
    }

    private func resolveWaiter(throwing error: Error? = nil) {
        guard let pending = waiter else { return }
        waiter = nil
        pending.deadline.cancel()
        if let error { pending.continuation.resume(throwing: error) }
        else { pending.continuation.resume() }
    }

    private func checkActive() throws {
        try Task.checkCancellation()
        if let failure { throw failure }
        if state == .cancelled { throw CancellationError() }
    }

    private func fail(_ error: Error) {
        guard state != .finished, state != .cancelled, state != .failed else { return }
        failure = error
        state = .failed
        resolveWaiter(throwing: error)
        closeConnection()
        onEvent(.error(error))
    }

    private func closeConnection() {
        closeDictionary()
        receiveTask?.cancel()
        receiveTask = nil
        sendTail?.cancel()
        sendTail = nil
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        session?.invalidateAndCancel()
        session = nil
        server.stop()
    }

    private func verifyRuntime(baseURL: URL, session: URLSession) async throws {
        struct Catalog: Decodable {
            let data: [Model]
            struct Model: Decodable {
                let id: String
                let version: String
                let speech: Speech
                struct Speech: Decodable {
                    let task: String
                    let layout: Int?
                    let weightType: String?
                    let device: String?
                    enum CodingKeys: String, CodingKey {
                        case task, layout, device
                        case weightType = "weight_type"
                    }
                }
            }
        }
        let (data, response) = try await session.data(from: baseURL.appendingPathComponent("v1/models"))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw HaasRuntimeError.unsupportedRuntime }
        let catalog = try JSONDecoder().decode(Catalog.self, from: data)
        guard catalog.data.contains(where: {
            $0.id == HaasRuntimeConfiguration.modelID && $0.version == HaasRuntimeConfiguration.speechVersion
                && $0.speech.task == "recognition" && $0.speech.layout == HaasRuntimeConfiguration.modelLayout
                && $0.speech.weightType == "Q8_0" && $0.speech.device == "MTL0"
        }), catalog.data.contains(where: { $0.speech.task == "detection" }) else {
            throw HaasRuntimeError.unsupportedRuntime
        }
    }
}
