import Foundation
import PiSwiftSchema

private let piDecisionLabel = "Pi Decision"

private func requiredUnitInterval(_ value: Any?, field: String) throws -> Double {
    let number = try requiredNumber(value, label: piDecisionLabel, field: field)
    guard number >= 0 && number <= 1 else {
        throw ClassifierError(message: "\(piDecisionLabel) returned out-of-range \(field): \(javaScriptNumberText(number))")
    }
    return number
}

private func parsePiDecisionProbabilities(
    _ value: Any?,
    id: String,
    criteriaKeys: Set<String>
) throws -> [String: Double] {
    guard let dict = value as? [String: Any] else {
        throw ClassifierError(message: "\(piDecisionLabel) returned invalid probabilities for \(id)")
    }
    var result: [String: Double] = [:]
    for (choice, prob) in dict {
        guard criteriaKeys.contains(choice) else {
            throw ClassifierError(message: "\(piDecisionLabel) returned unknown choice \"\(choice)\" in probabilities for \(id)")
        }
        result[choice] = try requiredUnitInterval(prob, field: "probability for \(id).\(choice)")
    }
    return result
}

private func parsePiDecisionAnswer(
    id: String,
    question: ClassifierQuestion,
    raw: Any?
) throws -> ClassifierAnswer {
    guard let answer = raw as? [String: Any] else {
        throw ClassifierError(message: "\(piDecisionLabel) returned an invalid answer for \(id)")
    }
    switch question {
    case .choice(_, let criteria):
        guard answer["type"] as? String == "choice",
              let choice = answer["choice"] as? String else {
            throw ClassifierError(message: "\(piDecisionLabel) did not return a choice answer for \(id)")
        }
        let allowed = Set(criteria.entries.map(\.0))
        guard allowed.contains(choice) else {
            throw ClassifierError(message: "\(piDecisionLabel) returned unknown choice \"\(choice)\" for \(id)")
        }
        return .choice(
            choice: choice,
            probabilities: try parsePiDecisionProbabilities(answer["probabilities"], id: id, criteriaKeys: allowed),
            confidence: try requiredUnitInterval(answer["confidence"], field: "confidence for \(id)")
        )
    case .score(_, let criteria):
        guard answer["type"] as? String == "score" else {
            throw ClassifierError(message: "\(piDecisionLabel) did not return a score answer for \(id)")
        }
        let score = try requiredNumber(answer["score"], label: piDecisionLabel, field: "score for \(id)")
        let maxScore = Double(max(0, criteria.count - 1))
        guard score >= 0 && score <= maxScore else {
            throw ClassifierError(message: "\(piDecisionLabel) returned out-of-range score for \(id): \(javaScriptNumberText(score))")
        }
        return .score(
            score: score,
            confidence: try requiredUnitInterval(answer["confidence"], field: "confidence for \(id)")
        )
    case .bool:
        guard answer["type"] as? String == "bool" else {
            throw ClassifierError(message: "\(piDecisionLabel) did not return a bool answer for \(id)")
        }
        return .bool(probability: try requiredUnitInterval(answer["probability"], field: "probability for \(id)"))
    }
}

private func parsePiDecisionAnswers(
    _ value: Any?,
    context: ClassifierContext
) throws -> [String: ClassifierAnswer] {
    guard let dict = value as? [String: Any] else {
        throw ClassifierError(message: "\(piDecisionLabel) returned an unexpected response")
    }
    var answers: [String: ClassifierAnswer] = [:]
    for (id, question) in context.questions.entries {
        guard dict.keys.contains(id) else {
            throw ClassifierError(message: "\(piDecisionLabel) did not return an answer for \(id)")
        }
        answers[id] = try parsePiDecisionAnswer(id: id, question: question, raw: dict[id])
    }
    return answers
}

private func piDecisionQuestionJSON(_ question: ClassifierQuestion) -> OrderedJSON {
    switch question {
    case .choice(let instructions, let criteria):
        let criteriaJSON: OrderedJSON = .object(criteria.entries.map { ($0.0, .string($0.1)) })
        return .object([
            ("type", .string("choice")),
            ("instructions", .string(instructions)),
            ("criteria", criteriaJSON),
        ])
    case .score(let instructions, let criteria):
        return .object([
            ("type", .string("score")),
            ("instructions", .string(instructions)),
            ("criteria", .array(criteria.map(OrderedJSON.string))),
        ])
    case .bool(let instructions, let trueCriterion, let falseCriterion):
        return .object([
            ("type", .string("bool")),
            ("instructions", .string(instructions)),
            ("criteria", .object([("true", .string(trueCriterion)), ("false", .string(falseCriterion))])),
        ])
    }
}

private func buildPiDecisionPayload(
    model: ClassifierModel,
    context: ClassifierContext,
    options: ClassifierOptions
) -> OrderedJSON {
    var contextEntries: [(String, OrderedJSON)] = [
        ("state", OrderedJSON.fromFoundation(context.state.mapValues(\.value))),
    ]
    if let images = context.images, !images.isEmpty {
        contextEntries.append((
            "images",
            .array(images.map { image in
                .object([
                    ("type", .string("image")),
                    ("data", .string(image.data)),
                    ("mimeType", .string(image.mimeType)),
                ])
            })
        ))
    }
    contextEntries.append((
        "questions",
        .object(context.questions.entries.map { ($0.0, piDecisionQuestionJSON($0.1)) })
    ))

    var rootEntries: [(String, OrderedJSON)] = [
        ("model", .string(model.id)),
        ("context", .object(contextEntries)),
    ]
    if let sessionId = options.sessionId {
        rootEntries.append(("options", .object([("sessionId", .string(sessionId))])))
    }
    return .object(rootEntries)
}

/// Classification through pi's canonical `POST <baseUrl>/decision` protocol.
public func classifyPiDecision(
    model: ClassifierModel,
    context: ClassifierContext,
    options: ClassifierOptions? = nil
) async -> ClassifierResult {
    let opts = options ?? ClassifierOptions()
    var output = ClassifierResult(api: model.api, provider: model.provider, model: model.id)

    do {
        guard model.api == .piDecision else {
            throw ClassifierError(message: "Unsupported classifier API: \(model.api.rawValue)")
        }
        let images = context.images ?? []
        if !images.isEmpty && !model.input.contains(.image) {
            throw ClassifierError(message: "\(piDecisionLabel) model \(model.id) does not support image input")
        }

        let base = model.baseUrl.replacingOccurrences(of: #"/+$"#, with: "", options: .regularExpression) + "/"
        guard let baseURL = URL(string: base), baseURL.scheme != nil,
              let url = URL(string: "decision", relativeTo: baseURL)?.absoluteURL else {
            throw ClassifierError(message: "Invalid classifier base URL: \(model.baseUrl)")
        }

        let payload = buildPiDecisionPayload(model: model, context: context, options: opts)
        let response = try await postClassifierRequest(
            label: piDecisionLabel,
            url: { url },
            model: model,
            payload: payload,
            options: opts,
            escapeSlashes: false,
            allowFragments: true,
            useStatusErrorMessage: false
        )

        guard let body = response.value as? [String: Any] else {
            throw ClassifierError(message: "\(piDecisionLabel) returned an unexpected response")
        }
        if let responseId = body["responseId"] as? String, !responseId.isEmpty {
            output.responseId = responseId
        }
        if let usage = parsePiUsage(body["usage"], model: model) {
            output.usage = usage
        }
        output.answers = try parsePiDecisionAnswers(body["answers"], context: context)
        return output
    } catch {
        output.answers = [:]
        output.stopReason = opts.signal?.isCancelled == true || Task.isCancelled ? .aborted : .error
        output.errorMessage = (error as? JsonRequestHTTPError)?.formattedMessage() ?? providerErrorWithCause(error)
        return output
    }
}
