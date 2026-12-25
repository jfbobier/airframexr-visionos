//
//  FFR.swift
//
// Foveation vars as read from the Streamer's JSON config.
//

import Foundation
import Metal

struct FoveationSettings: Codable {
    var centerSizeX: Float = 0
    var centerSizeY: Float = 0
    var centerShiftX: Float = 0
    var centerShiftY: Float = 0
    var edgeRatioX: Float = 0
    var edgeRatioY: Float = 0

    enum CodingKeys: String, CodingKey {
        case centerSizeX = "center_size_x"
        case centerSizeY = "center_size_y"
        case centerShiftX = "center_shift_x"
        case centerShiftY = "center_shift_y"
        case edgeRatioX = "edge_ratio_x"
        case edgeRatioY = "edge_ratio_y"
    }
}

struct Warp {
    let eyeRatio, center, shift, edgeRatio: SIMD2<Float>

    init?(_ event: StreamingStarted_Body, _ settings: FoveationSettings?) {
        guard let s = settings else { return nil }
        let pixels = SIMD2(Float(event.view_width), Float(event.view_height))
        let size = SIMD2(s.centerSizeX, s.centerSizeY)
        let offset = SIMD2(s.centerShiftX, s.centerShiftY)
        edgeRatio = SIMD2(s.edgeRatioX, s.edgeRatioY)
        // FFR.cpp promotes to double for alignment, then stores float results.
        let step = SIMD2<Double>(edgeRatio) * 2
        let edge = SIMD2<Double>(pixels - size * pixels)
        let snapped = (edge / step).rounded(.up) * step
        center = SIMD2<Float>(1 - snapped / SIMD2<Double>(pixels))
        let aligned = pixels - center * pixels
        let steps = (SIMD2<Double>(offset * aligned) / step).rounded(.up)
        shift = SIMD2<Float>(steps * step / SIMD2<Double>(aligned.replacing(with: 1, where: aligned .== 0)))
        let c = SIMD2<Double>(center)
        let length = SIMD2<Float>(c + (1 - c) / SIMD2<Double>(edgeRatio)) * pixels
        eyeRatio = length / ((length / 32).rounded(.up) * 32)
    }
}

extension MTLFunctionConstantValues {
    func setWarp(_ warp: Warp?) {
        var enabled = warp != nil
        setConstantValue(&enabled, type: .bool, index: ALVRFunctionConstant.ffrEnabled.rawValue)
        func vector(_ value: SIMD2<Float>, _ key: ALVRFunctionConstant) {
            var v = value
            setConstantValue(&v, type: .float2, index: key.rawValue)
        }
        vector(warp?.eyeRatio ?? .one, .ffrCommonShaderEyeSizeRatio)
        vector(warp?.center ?? .one, .ffrCommonShaderCenterSize)
        vector(warp?.shift ?? .zero, .ffrCommonShaderCenterShift)
        vector(warp?.edgeRatio ?? .one, .ffrCommonShaderEdgeRatio)
    }
}
