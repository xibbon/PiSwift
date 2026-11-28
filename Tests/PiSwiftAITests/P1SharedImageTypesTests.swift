import Foundation
import Testing
@testable import PiSwiftAI

@Suite("P1 shared image types")
struct P1SharedImageTypesTests {
    // Upstream models-runtime.test.ts: prices image output tokens at the image rate and the rest of output at the output rate.
    @Test func pricesImageOutputTokensAtImageRateAndRemainderAtOutputRate() {
        func model(imageRate: Double?) -> Model {
            Model(id: "google/gemini-3-pro-image", name: "Image cost test", api: .openAICompletions,
                provider: "openrouter", baseUrl: "https://openrouter.ai/api/v1", reasoning: true,
                input: [.text],
                cost: ModelCost(input: 2, output: 12, cacheRead: 0.2, cacheWrite: 0.375,
                    imageOutput: imageRate), contextWindow: 128_000, maxTokens: 4_096)
        }
        func usage(_ imageOutput: Int?) -> Usage {
            Usage(input: 10, output: 1_370, cacheRead: 0, cacheWrite: 0,
                reasoning: 250, imageOutput: imageOutput, totalTokens: 1_380)
        }
        var split = usage(1_120)
        #expect(abs(calculateCost(model: model(imageRate: 120), usage: &split).total - 0.13742) < 1e-9)
        var missingSplit = usage(nil)
        #expect(abs(calculateCost(model: model(imageRate: 120), usage: &missingSplit).output - 0.1644) < 1e-9)
        var oversizedSplit = usage(5_000)
        #expect(abs(calculateCost(model: model(imageRate: 120), usage: &oversizedSplit).output - 0.1644) < 1e-9)
        var missingRate = usage(1_120)
        #expect(abs(calculateCost(model: model(imageRate: nil), usage: &missingRate).output - 0.01644) < 1e-9)
    }

    @Test func imageUsageAndRateCodingOmitAbsentValues() throws {
        let usage = Usage(input: 1, output: 2, cacheRead: 0, cacheWrite: 0,
            imageOutput: 1, totalTokens: 3)
        let json = usageToJSONObject(usage)
        #expect(json["imageOutput"] as? Int == 1)
        #expect(usageFromJSONObject(json).imageOutput == 1)
        #expect(usageToJSONObject(Usage(input: 0, output: 0, cacheRead: 0,
            cacheWrite: 0, totalTokens: 0))["imageOutput"] == nil)
        let cost = ModelCost(input: 1, output: 2, cacheRead: 0, cacheWrite: 0, imageOutput: 60)
        let encoded = try JSONEncoder().encode(cost)
        #expect(try JSONDecoder().decode(ModelCost.self, from: encoded).imageOutput == 60)
        let absent = try JSONEncoder().encode(ModelCost(input: 1, output: 2, cacheRead: 0, cacheWrite: 0))
        #expect(try JSONSerialization.jsonObject(with: absent) as? [String: Any] != nil)
        #expect((try JSONSerialization.jsonObject(with: absent) as? [String: Any])?["imageOutput"] == nil)
    }

    @Test func imageOptionsKeepAspectRatioAndSize() {
        let options = ImagesOptions(aspectRatio: "16:9", size: "2K")
        #expect(options.aspectRatio == "16:9")
        #expect(options.size == "2K")
        #expect(ImagesOptions().aspectRatio == nil)
        #expect(ImagesOptions().size == nil)
    }
}
