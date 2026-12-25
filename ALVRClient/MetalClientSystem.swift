//
//  MetalClientSystem.swift
//
// MetalClientSystem owns the CompositorLayer render loop.
//

import CompositorServices
import Metal
import QuartzCore   // CACurrentMediaTime for the double-tap timing
import MetalKit
import simd
import Spatial
import ARKit
import VideoToolbox
import ObjectiveC
import SwiftUI

extension LayerRenderer.Clock.Instant.Duration {
    var timeInterval: TimeInterval {
        let nanoseconds = TimeInterval(components.attoseconds / 1_000_000_000)
        return TimeInterval(components.seconds) + (nanoseconds / TimeInterval(NSEC_PER_SEC))
    }
}

// Render target description shared by the renderer and the capabilities sent to the streamer.
let renderWidth = Int(1888)
let renderHeight = Int(1824)
let renderColorFormatSDR = MTLPixelFormat.bgra8Unorm_srgb
var renderColorFormatHDR = MTLPixelFormat.rgba16Float
let renderColorFormatDrawableSDR = renderColorFormatSDR
var renderColorFormatDrawableHDR = MTLPixelFormat.rgba16Float
let renderColorFormatVisionOS2HDR = MTLPixelFormat.rgba16Float
let renderColorFormatDrawableVisionOS2HDR = MTLPixelFormat.rgba16Float
let renderDepthFormat = MTLPixelFormat.depth16Unorm
let renderViewCount = 2

class MetalClientSystem {

    var renderer: Renderer;
    let layerRenderer: LayerRenderer

    init(_ layerRenderer: LayerRenderer) {
        self.renderer = Renderer(layerRenderer)
        self.layerRenderer = layerRenderer
    }

    func startRenderLoop() {
        Task(priority: .userInteractive) {
            renderer.rebuildRenderPipelines()
            let renderThread = Thread {
                self.renderLoop()
            }
            renderThread.name = "Render Thread"
            renderThread.start()
        }
    }
    
    /// The ceiling (ALVRClientApp, maxRenderQuality 1) sizes the drawable textures; the quality actually rendered is a separate request that
    /// starts at the device's default. Upstream measured 1888 x 1792 physical per eye at the default against 2496 x 2432 at 1.0 on a 2025 beta
    /// (Renderer.renderFrame); the AirFrameXR profile's logged rate map has the 1.0 screen size (6261 x 5023), so the default may already be 1.0
    /// on current visionOS: the "render quality" line says which. Asked once the layer runs (2.1.1, owner: the headset GPU has room; Klepton,
    /// OpenVision and gcn-recomp ask for 1.0 too; the 10 s "headset render" line says how much the GPU spends).
    func applyRenderQuality() {
#if XCODE_BETA_26
        if #available(visionOS 26.0, *) {
            guard ContentStageConfiguration.renderQualityCeiling else {
                EventHandler.shared.streamLog("render quality left at \(layerRenderer.renderQuality) (no ceiling configured: no foveation)")
                return
            }
            let before = layerRenderer.renderQuality
            layerRenderer.renderQuality = .init(1.0)   // the ceiling ALVRClientApp configures
            EventHandler.shared.streamLog("render quality \(before) -> \(layerRenderer.renderQuality) (ceiling \(layerRenderer.configuration.maxRenderQuality))")
        }
#endif
    }

    func renderLoop() {

        layerRenderer.waitUntilRunning()
        applyRenderQuality()

        EventHandler.shared.handleHeadsetRemovedOrReentry()
        let timeSinceLastLoop = CACurrentMediaTime()
        while EventHandler.shared.renderStarted {
            if layerRenderer.state == .invalidated && EventHandler.shared.leaveRequested {
                // the app left the space itself (link lost): no alvr_pause, no exit(0), the Entry window is back
                print("Layer is invalidated: left on a lost link")
                EventHandler.shared.handleHeadsetRemovedOrReentry()
                EventHandler.shared.handleHeadsetRemoved()
                WorldTracker.shared.resetPlayspace()
                EventHandler.shared.renderStarted = false
                EventHandler.shared.leaveRequested = false
                break
            } else if layerRenderer.state == .invalidated {
                print("Layer is invalidated")
                //EventHandler.shared.stop()
                EventHandler.shared.handleHeadsetRemovedOrReentry()
                EventHandler.shared.handleHeadsetRemoved()
                WorldTracker.shared.resetPlayspace()
                alvr_pause()

                // visionOS sometimes sends these invalidated things really fkn late...
                // But generally, we want to exit fully when the user exits.
                if CACurrentMediaTime() - timeSinceLastLoop < 1.0 {
                    exit(0)
                }
                break
            } else if layerRenderer.state == .paused {
                layerRenderer.waitUntilRunning()
                //EventHandler.shared.handleHeadsetRemovedOrReentry()
                continue
            } else {
                autoreleasepool {
                    renderer.renderFrame()
                }
            }
        }
    }
}
