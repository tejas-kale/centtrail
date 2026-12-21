#if os(macOS)
import Foundation

public enum DecisionBridgeError: Error, LocalizedError, Equatable, Sendable {
    case loopbackViolation(String)
    case unavailable(String)
    case protocolError(String)

    public var errorDescription: String? {
        switch self {
        case .loopbackViolation(let message),
             .unavailable(let message),
             .protocolError(let message):
            return message
        }
    }
}

public enum DecisionValue: Equatable, Sendable {
    case bool(Bool)
    case string(String)
    case double(Double)

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }
}

public struct DecisionAnswer: Equatable, Sendable {
    public let questionType: String
    public let value: DecisionValue
    public let probabilities: [String: Double]
    public let confidence: Double

    public init(
        questionType: String,
        value: DecisionValue,
        probabilities: [String: Double],
        confidence: Double
    ) {
        self.questionType = questionType
        self.value = value
        self.probabilities = probabilities
        self.confidence = confidence
    }

    /// Probability gap between the top two options (1.0 if fewer than two).
    public func topTwoMargin() -> Double {
        guard probabilities.count >= 2 else { return 1.0 }
        let scores = probabilities.values.sorted(by: >)
        return scores[0] - scores[1]
    }
}

public struct SystemOneResponse: Equatable, Sendable {
    public let model: String
    public let answers: [String: DecisionAnswer]

    public init(model: String, answers: [String: DecisionAnswer]) {
        self.model = model
        self.answers = answers
    }
}

public struct DecisionQuestionDefinition: Equatable, Sendable {
    public let type: String
    public let instructions: String
    public let criteria: [String: String]?

    public init(type: String, instructions: String, criteria: [String: String]? = nil) {
        self.type = type
        self.instructions = instructions
        self.criteria = criteria
    }

    func toJSONObject() -> [String: Any] {
        var obj: [String: Any] = [
            "type": type,
            "instructions": instructions,
        ]
        if let criteria {
            obj["criteria"] = criteria
        }
        return obj
    }
}

public struct BridgeHTTPResponse: Equatable, Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: Data

    public init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }
}

public typealias DecisionBridgeTransport = @Sendable (
    _ method: String,
    _ url: URL,
    _ headers: [String: String],
    _ body: Data?,
    _ timeout: TimeInterval
) async throws -> BridgeHTTPResponse

/// Refuses all HTTP redirects so requests can never leave loopback.
private final class LoopbackOnlySessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

public struct DecisionBridgeClient: Sendable {
    public static let fixedHost = "127.0.0.1"
    public static let fixedPort = 47616
    public static let defaultBaseURLString = "http://\(fixedHost):\(fixedPort)"
    public static let defaultTimeout: TimeInterval = 30.0
    public static let healthTimeout: TimeInterval = 5.0
    public static let bridgeHeaderName = "X-Decision-Bridge"
    public static let bridgeHeaderValue = "1"

    public let baseURLString: String
    public let timeout: TimeInterval
    private let transport: DecisionBridgeTransport

    public init(
        timeout: TimeInterval = DecisionBridgeClient.defaultTimeout,
        transport: DecisionBridgeTransport? = nil
    ) {
        self.baseURLString = Self.defaultBaseURLString
        self.timeout = timeout
        self.transport = transport ?? Self.defaultTransport
    }

    public static func validateEndpointURL(_ urlString: String) throws -> String {
        guard let components = URLComponents(string: urlString) else {
            throw DecisionBridgeError.loopbackViolation("Invalid URL: \(urlString)")
        }
        guard components.scheme?.lowercased() == "http" else {
            throw DecisionBridgeError.loopbackViolation(
                "Only http://\(fixedHost):\(fixedPort) is allowed, got scheme \(components.scheme ?? "nil")."
            )
        }
        guard components.host == fixedHost else {
            throw DecisionBridgeError.loopbackViolation(
                "Refusing host \(components.host ?? "nil"); only \(fixedHost) is allowed."
            )
        }
        guard components.port == fixedPort else {
            throw DecisionBridgeError.loopbackViolation(
                "Refusing port \(components.port.map(String.init) ?? "nil"); only \(fixedPort) is allowed."
            )
        }
        return urlString.hasSuffix("/") ? String(urlString.dropLast()) : urlString
    }

    private static func defaultTransport(
        method: String,
        url: URL,
        headers: [String: String],
        body: Data?,
        timeout: TimeInterval
    ) async throws -> BridgeHTTPResponse {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.connectionProxyDictionary = [:]
        let delegate = LoopbackOnlySessionDelegate()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.httpBody = body
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw DecisionBridgeError.protocolError("Bridge response was not HTTP.")
            }
            var responseHeaders: [String: String] = [:]
            for (k, v) in http.allHeaderFields {
                responseHeaders[String(describing: k)] = String(describing: v)
            }
            return BridgeHTTPResponse(statusCode: http.statusCode, headers: responseHeaders, body: data)
        } catch let error as DecisionBridgeError {
            throw error
        } catch {
            throw DecisionBridgeError.unavailable("decision-bridge is not reachable at \(url.absoluteString): \(error.localizedDescription)")
        }
    }

    public func checkHealth(timeout: TimeInterval = DecisionBridgeClient.healthTimeout) async -> Bool {
        do {
            let (statusCode, json) = try await requestJSONWithStatus(
                method: "GET",
                path: "/health",
                body: nil,
                timeout: timeout
            )
            guard statusCode == 200 else { return false }
            guard let okNumber = json["ok"] as? NSNumber,
                  CFGetTypeID(okNumber) == CFBooleanGetTypeID() else {
                return false
            }
            return okNumber.boolValue
        } catch {
            return false
        }
    }

    public func decide(
        state: String,
        questions: [String: DecisionQuestionDefinition]
    ) async throws -> SystemOneResponse {
        let questionsObject = questions.mapValues { $0.toJSONObject() }
        let payload: [String: Any] = [
            "state": state,
            "questions": questionsObject,
        ]
        let raw = try await requestJSON(method: "POST", path: "/v1/systemone", body: payload, timeout: timeout)
        guard let rawAnswers = raw["answers"] as? [String: Any] else {
            throw DecisionBridgeError.protocolError("Bridge response missing 'answers' object.")
        }
        let missing = questions.keys.filter { rawAnswers[$0] == nil }.sorted()
        if !missing.isEmpty {
            throw DecisionBridgeError.protocolError("Bridge response missing answers for: \(missing.joined(separator: ", ")).")
        }
        var answers: [String: DecisionAnswer] = [:]
        for (name, item) in rawAnswers {
            let qDef = questions[name]
            answers[name] = try Self.adaptSystemOneAnswer(name: name, questionType: qDef?.type ?? "choice", rawItem: item)
        }
        let model = (raw["model"] as? String) ?? "unknown"
        return SystemOneResponse(model: model, answers: answers)
    }

    private func requestJSON(
        method: String,
        path: String,
        body: [String: Any]?,
        timeout: TimeInterval
    ) async throws -> [String: Any] {
        try await requestJSONWithStatus(method: method, path: path, body: body, timeout: timeout).json
    }

    private func requestJSONWithStatus(
        method: String,
        path: String,
        body: [String: Any]?,
        timeout: TimeInterval
    ) async throws -> (statusCode: Int, json: [String: Any]) {
        let fullURLString = "\(baseURLString)\(path)"
        _ = try Self.validateEndpointURL(fullURLString)
        guard let url = URL(string: fullURLString) else {
            throw DecisionBridgeError.loopbackViolation("Invalid URL: \(fullURLString)")
        }
        var headers: [String: String] = [
            Self.bridgeHeaderName: Self.bridgeHeaderValue,
        ]
        var bodyData: Data?
        if let body {
            bodyData = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            headers["Content-Type"] = "application/json"
        }

        let response = try await transport(method, url, headers, bodyData, timeout)
        if (300..<400).contains(response.statusCode) {
            let location = response.headers["Location"] ?? response.headers["location"] ?? ""
            throw DecisionBridgeError.loopbackViolation("Refusing HTTP redirect (\(response.statusCode)) to \(location).")
        }
        if response.statusCode >= 400 {
            let detail = String(decoding: response.body, as: UTF8.self)
            throw DecisionBridgeError.protocolError("Bridge returned HTTP \(response.statusCode): \(detail)")
        }
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: response.body, options: [])
        } catch {
            throw DecisionBridgeError.protocolError("Bridge returned invalid JSON: \(error.localizedDescription)")
        }
        guard let object = parsed as? [String: Any] else {
            throw DecisionBridgeError.protocolError("Bridge response was not a JSON object.")
        }
        return (response.statusCode, object)
    }

    static func adaptSystemOneAnswer(
        name: String,
        questionType defaultType: String,
        rawItem: Any
    ) throws -> DecisionAnswer {
        if let number = rawItem as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            let prob = number.doubleValue
            if defaultType == "noul" {
                let noProb = (max(0.0, 1.0 - prob) * 1_000_000).rounded() / 1_000_000
                let probs = ["yes": prob, "no": noProb]
                return DecisionAnswer(
                    questionType: "noul",
                    value: .bool(prob >= 0.5),
                    probabilities: probs,
                    confidence: max(prob, noProb)
                )
            }
            return DecisionAnswer(
                questionType: "score",
                value: .double(prob),
                probabilities: ["score": prob],
                confidence: prob
            )
        }

        guard let dict = rawItem as? [String: Any] else {
            throw DecisionBridgeError.protocolError("Malformed answer for '\(name)': expected object or number.")
        }

        if dict["probabilities"] != nil || dict["value"] != nil || dict["choice"] != nil || dict["noul"] != nil {
            let qType = (dict["type"] as? String) ?? defaultType
            var probs: [String: Double] = [:]
            if let rawProbs = dict["probabilities"] as? [String: Any] {
                for (k, v) in rawProbs {
                    if let num = v as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
                        probs[k] = num.doubleValue
                    }
                }
            }

            if qType == "noul" {
                if probs["yes"] == nil, let trueProb = probs["true"] {
                    let falseProb = probs["false"] ?? ((max(0.0, 1.0 - trueProb) * 1_000_000).rounded() / 1_000_000)
                    probs = ["yes": trueProb, "no": falseProb]
                }
                let boolVal: Bool
                if let rawVal = dict["value"], !(rawVal is NSNull), let boolObj = rawVal as? Bool {
                    boolVal = boolObj
                } else if let noulNum = dict["noul"] as? NSNumber, CFGetTypeID(noulNum) != CFBooleanGetTypeID() {
                    let yesP = noulNum.doubleValue
                    boolVal = yesP >= 0.5
                    if probs.isEmpty {
                        let noP = (max(0.0, 1.0 - yesP) * 1_000_000).rounded() / 1_000_000
                        probs = ["yes": yesP, "no": noP]
                    }
                } else if let yesP = probs["yes"] {
                    boolVal = yesP >= (probs["no"] ?? 0.5)
                } else {
                    throw DecisionBridgeError.protocolError("Missing noul value/probabilities for '\(name)'.")
                }
                let confidence = (dict["confidence"] as? NSNumber)?.doubleValue ?? probs.values.max() ?? 0.0
                return DecisionAnswer(questionType: "noul", value: .bool(boolVal), probabilities: probs, confidence: confidence)
            }

            if qType == "choice" {
                let chosen: String
                if let val = dict["value"] as? String {
                    chosen = val
                } else if let choice = dict["choice"] as? String {
                    chosen = choice
                } else if let best = probs.max(by: { $0.value < $1.value })?.key {
                    chosen = best
                } else {
                    throw DecisionBridgeError.protocolError("Missing choice value/probabilities for '\(name)'.")
                }
                let confidence = (dict["confidence"] as? NSNumber)?.doubleValue ?? probs.values.max() ?? 0.0
                return DecisionAnswer(questionType: "choice", value: .string(chosen), probabilities: probs, confidence: confidence)
            }

            let confidence = (dict["confidence"] as? NSNumber)?.doubleValue ?? probs.values.max() ?? 0.0
            if let num = (dict["value"] ?? dict["score"]) as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
                return DecisionAnswer(questionType: qType, value: .double(num.doubleValue), probabilities: probs, confidence: confidence)
            }
            if let str = dict["value"] as? String {
                return DecisionAnswer(questionType: qType, value: .string(str), probabilities: probs, confidence: confidence)
            }
            throw DecisionBridgeError.protocolError("Unrecognised value for '\(name)'.")
        }

        // Raw probability map: e.g. {"total": 0.88, "count": 0.12}.
        if !dict.isEmpty {
            var probs: [String: Double] = [:]
            var allNumbers = true
            for (k, v) in dict {
                if let num = v as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
                    probs[k] = num.doubleValue
                } else {
                    allNumbers = false
                    break
                }
            }
            if allNumbers {
                if defaultType == "noul" {
                    let yesP = probs["yes"] ?? probs["true"] ?? probs["True"] ?? 0.0
                    let noP = probs["no"] ?? probs["false"] ?? probs["False"] ?? ((max(0.0, 1.0 - yesP) * 1_000_000).rounded() / 1_000_000)
                    let normProbs = ["yes": yesP, "no": noP]
                    return DecisionAnswer(
                        questionType: "noul",
                        value: .bool(yesP >= noP),
                        probabilities: normProbs,
                        confidence: max(yesP, noP)
                    )
                }
                if let best = probs.max(by: { $0.value < $1.value }) {
                    return DecisionAnswer(
                        questionType: defaultType,
                        value: .string(best.key),
                        probabilities: probs,
                        confidence: best.value
                    )
                }
            }
        }

        throw DecisionBridgeError.protocolError("Unrecognised answer structure for '\(name)'.")
    }
}
#endif
