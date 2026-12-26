//
//  Settings.swift
//
// ALVR server-side settings decoded from JSON.
//
import Foundation

enum SettingsError: Error {
    case badJson
}

struct SettingsCodables {
    //
    // Passthrough (video.passthrough). The streamer's chroma key settings, same meaning as on the
    // standalone clients. Decoding never throws: a variant or field this client doesn't know
    // becomes .unsupported rather than invalidating the whole settings blob.
    //
    struct RgbChromaKeyConfig: Codable {
        var red: Float = 0
        var green: Float = 0
        var blue: Float = 0
        var distance_threshold: Float = 1
        var feathering: Float = 0.01
    }

    struct HsvChromaKeyConfig: Codable {
        var hue_start_max_deg: Float = 0
        var hue_start_min_deg: Float = 0
        var hue_end_min_deg: Float = 0
        var hue_end_max_deg: Float = 0
        var saturation_start_max: Float = 0
        var saturation_start_min: Float = 0
        var saturation_end_min: Float = 0
        var saturation_end_max: Float = 0
        var value_start_max: Float = 0
        var value_start_min: Float = 0
        var value_end_min: Float = 0
        var value_end_max: Float = 0
    }

    enum PassthroughMode: Codable {
        case blend // alpha blending has no counterpart here, treated as no keying
        case rgbChromaKey(RgbChromaKeyConfig)
        case hsvChromaKey(HsvChromaKeyConfig)
        case unsupported

        enum CodingKeys: String, CodingKey {
            case Blend, RgbChromaKey, HsvChromaKey
        }

        init(from decoder: Decoder) throws {
            guard let container = try? decoder.container(keyedBy: CodingKeys.self) else {
                self = .unsupported
                return
            }
            if let rgb = try? container.decode(RgbChromaKeyConfig.self, forKey: .RgbChromaKey) {
                self = .rgbChromaKey(rgb)
            } else if let hsv = try? container.decode(HsvChromaKeyConfig.self, forKey: .HsvChromaKey) {
                self = .hsvChromaKey(hsv)
            } else if container.contains(.Blend) {
                self = .blend
            } else {
                self = .unsupported
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .rgbChromaKey(let rgb): try container.encode(rgb, forKey: .RgbChromaKey)
            case .hsvChromaKey(let hsv): try container.encode(hsv, forKey: .HsvChromaKey)
            case .blend, .unsupported: break
            }
        }
    }

    struct VideoConfig: Codable {
        @OptionSwitch var foveated_encoding: FoveationSettings?
        @OptionSwitch var passthrough: PassthroughMode?
    }
    
    //
    // Headset
    //
    struct HandSkeletonConfig: Codable {
        @DefaultFalse var steamvr_input_2_0: Bool
    }
    
    struct HandTrackingInteraction: Codable {
        @DefaultFalse var only_touch: Bool
    }
    
    struct ControllersConfig: Codable {
        @DefaultTrue var tracked: Bool
        //@DefaultTrue var enable_skeleton: Bool
        @DefaultFalse var multimodal_tracking: Bool
        @DefaultEmptyArray var left_controller_position_offset: [Float]
        @DefaultEmptyArray var left_controller_rotation_offset: [Float]
        @DefaultEmptyArray var left_hand_tracking_position_offset: [Float]
        @DefaultEmptyArray var left_hand_tracking_rotation_offset: [Float]
        @OptionSwitch var hand_skeleton: HandSkeletonConfig?
        @OptionSwitch var hand_tracking_interaction: HandTrackingInteraction?
        @DefaultEmptyString var emulation_mode: String
    }
    
    struct HeadsetConfig: Codable {
        @OptionSwitch var controllers: ControllersConfig?
    }

    struct Settings: Codable {
        let video: VideoConfig
        let headset: HeadsetConfig
    }
}

/// Immutable for one StreamingStarted event. Identity distinguishes reconnects with identical settings.
final class StreamSettings {
    let start: StreamingStarted_Body
    let decoded: SettingsCodables.Settings?
    let refreshRate: Float
    let pacing: FramePacing

    // Only the event thread calls this, before polling again. In client_core alvr_poll_event
    // replaces the JSON. The size query and the unbounded C copy must see the same string.
    init(_ start: StreamingStarted_Body) {
        self.start = start
        self.pacing = FramePacing(telemetry: start.visionos_telemetry)
        self.decoded = Self.readSettings()
        self.refreshRate = EventHandler.effectiveRefreshRate(setting: VideoHandler.streamFPS,
                                                           negotiated: start.refresh_rate_hint,
                                                           deviceDefault: defaultRefreshRate)
    }

    private static func readSettings() -> SettingsCodables.Settings? {
        guard let count = Int(exactly: alvr_get_settings_json(nil)), count > 1 else { return nil }
        var data = Data(count: count)
        let copied = data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            alvr_get_settings_json(bytes.bindMemory(to: CChar.self).baseAddress)
        }
        guard copied == UInt64(count), data.last == 0 else { return nil }
        data.removeLast()
        return try? JSONDecoder().decode(SettingsCodables.Settings.self, from: data)
    }
}
