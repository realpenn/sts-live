import CryptoKit
import Foundation
@testable import STSModels
import Testing

@Suite struct YAMNetRouteProjectionTests {
    @Test func productionResourceDigestsAreFrozen() {
        #expect(
            YAMNetRouteProjection.productionMetadataSHA256
                == "985fb8b72f69d7a99edcef8a0362204dd2434d3f7615f0e72ff8b6dcc50320ec"
        )
        #expect(
            YAMNetRouteProjection.productionWeightsSHA256
                == "74dba932e5632190e8cce69ea1d33b3ef9e3ad99ee98e3e9bf4546a9d0ae9466"
        )
    }

    @Test func appliesFrozenFloat32EmbeddingHead() throws {
        let values: [Float] = [
            0, 0,
            1, 1,
            1, 0,
            0,
            1,
            0,
        ]
        let weights = values.withUnsafeBytes { Data($0) }
        let digest = SHA256.hash(data: weights).map { String(format: "%02x", $0) }.joined()
        let metadata = Data("""
        {
          "schema_version": 1,
          "kind": "yamnet_embedding_mlp_head",
          "feature_transform": "identity",
          "feature_count": 2,
          "hidden_units": 1,
          "weights_resource": {
            "filename": "head.bin",
            "format": "little_endian_float32",
            "float_count": 9,
            "sha256": "\(digest)"
          }
        }
        """.utf8)
        let projection = try YAMNetRouteProjection(
            metadataData: metadata,
            weightsData: weights
        )
        var scores = [Double](repeating: 0, count: 521)
        scores[132] = 0.4

        let result = try projection.project(
            embedding: [2, -1],
            scores: scores
        )

        let expectedSinging = 1 / (1 + exp(-2.0))
        #expect(abs(result.singing - expectedSinging) < 0.000_001)
        #expect(abs(result.speech - (1 - expectedSinging)) < 0.000_001)
        #expect(result.humming == 0)
        #expect(result.music == 0.4)
    }

    @Test func bundledProjectionMatchesProductionCalibration() throws {
        let projection = try YAMNetRouteProjection.production()

        #expect(projection.featureCount == 1_024)
        #expect(projection.hiddenUnits == 32)
        #expect(projection.calibrationScale == YAMNetVocalCalibration.production.scale)
        #expect(
            projection.singingHangoverWindows
                == YAMNetVocalCalibration.production.singingHangoverWindows
        )
    }
}
