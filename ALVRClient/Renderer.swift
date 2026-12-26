//
//  Renderer.swift
//
// Stuff for the MetalClientSystem rendering
//
// Notable portions include:
// - Pipeline setup for different color formats and compiled Metal constants (rebuildRenderPipelines)
//
import CompositorServices
import Metal
import MetalKit
import simd
import Spatial
import ARKit
import VideoToolbox
import ObjectiveC

enum RendererError: Error {
    case badVertexDescriptor
}

let hudQuadVertices: [Float] = [
    -0.5, -0.5, 0.0,
     0.5, -0.5, 0.0,
    -0.5,  0.5, 0.0,
     0.5,  0.5, 0.0,
     0.0,  1.0,
     1.0,  1.0,
     0.0,  0.0,
     1.0,  0.0
]
                                       
let unitVectorXYZVertices:[Float] = [0.0, 0.0, 0.0,
                                       1.0, 0.0, 0.0,
                                       0.01,0.0,0.0,
                                       
                                       0.0, 0.0, 0.0,
                                       0.0, 1.0, 0.0,
                                       0.0,0.01,0.0,
                                       
                                       0.0, 0.0, 0.0,
                                       0.0, 0.0, 1.0,
                                       0.0,0.0,0.01,
                                       
                                       0, 1,
                                       0.5, 1,
                                       0, 0,
                                       0.5, 0]

func NonlinearToLinearRGB(_ color: simd_float3) -> simd_float3 {
    let DIV12: Float = 1.0 / 12.92;
    let DIV1: Float = 1.0 / 1.055;
    let THRESHOLD: Float = 0.04045;
    let GAMMA = simd_float3(repeating: 2.4);
        
    let condition = simd_float3(color.x < THRESHOLD ? 1.0 : 0.0, color.y < THRESHOLD ? 1.0 : 0.0, color.z < THRESHOLD ? 1.0 : 0.0);
    let lowValues = color * DIV12;
    let highValues = pow((color + 0.055) * DIV1, GAMMA);
    return condition * lowValues + (1.0 - condition) * highValues;
}

class Renderer {

    public let device: MTLDevice
    let commandQueue: MTLCommandQueue
    
    private let pipelineState: MTLRenderPipelineState
    private let depthStateAlways: MTLDepthStencilState
    private let depthStateGreater: MTLDepthStencilState

    private let dedicatedViews: Bool
    private let maxAmplification: Int
    let layerRenderer: LayerRenderer?
    var metalTextureCache: CVMetalTextureCache!
    let mtlVertexDescriptor: MTLVertexDescriptor
    let mtlVertexDescriptorNoUV: MTLVertexDescriptor
    private let frameDepthPipeline: MTLRenderPipelineState
    private let clearDepthPipeline: MTLRenderPipelineState
    // Reverse Z. Zero outside the video quad can cause the compositor to omit the border.
    private let backgroundDepth: Float = 1e-9
    // Publish all four states and the clear/border policy together. A key change can arrive mid-frame.
    private struct PipelineInputs: Equatable {
        let stream: StreamSettings
        let format: CMFormatDescription
        let key: ChromaKeyParams

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.stream === rhs.stream && lhs.format === rhs.format && lhs.key == rhs.key
        }
    }

    private struct VideoPipelines {
        let biPlanar, packed, biPlanarBorder, packedBorder: MTLRenderPipelineState
        let inputs: PipelineInputs
    }
    private struct VideoDraw {
        let frame: MTLRenderPipelineState
        let border: MTLRenderPipelineState?
        let sharpen: UInt32?
        let planes: [(CVMetalTexture, MTLTexture)]
    }
    // Retain one decoded picture. The pixel buffer itself prevents pool reuse
    // while the texture views are cached. Completions retain their own copies.
    private struct BoundPicture {
        let buffer: CVImageBuffer
        let stream: StreamSettings
        let format: CMFormatDescription
        let planes: [(CVMetalTexture, MTLTexture)]
        let packed: Bool
    }
    private var boundPicture: BoundPicture?
    private var bindingFailed = false
    private var lastVideoFormat: OSType?
    private var readyPipelines: VideoPipelines?
    var unitVectorXYZBuffer:MTLBuffer!
    /// Steam Controller body wireframe. Built on first use rather than at init,
    /// because the overwhelmingly common case is that no Steam Controller is
    /// connected and nothing ever asks to draw it.
    private var ibexMeshBufferStorage:MTLBuffer?
    private var ibexMeshBuildAttempted = false
    var ibexMeshVertexCount: Int = 0

    /// Uploads `IbexModel`'s decimated shell on first call. Returns nil if the
    /// resource is missing, and does not retry — a missing bundle resource will
    /// not fix itself, and retrying every frame would spam the log.
    func ibexMeshBuffer() -> MTLBuffer? {
        if ibexMeshBuildAttempted { return ibexMeshBufferStorage }
        ibexMeshBuildAttempted = true
        let verts = IbexModel.wireframeVertices
        guard !verts.isEmpty else { return nil }
        verts.withUnsafeBytes {
            ibexMeshBufferStorage = device.makeBuffer(bytes: $0.baseAddress!, length: $0.count)
        }
        ibexMeshVertexCount = IbexModel.wireframeVertexCount
        print("Renderer: Ibex wireframe uploaded, \(ibexMeshVertexCount) verts")
        return ibexMeshBufferStorage
    }
    var hudPipelineState: MTLRenderPipelineState!
    var hudQuadBuffer: MTLBuffer!
    private let depthStateAlwaysNoWrite: MTLDepthStencilState
    
    var drawPlanesWithInformedColors: Bool = false
    var fadeInOverlayAlpha: Float = 0.0
    var coolPulsingColorsTime: Float = 0.0
    private let chaperoneSystem = ChaperoneSystem()
#if CHAPERONE_PROFILE
    private var chaperoneProfileAccumMs: Double = 0.0
    private var chaperoneProfileSamples: Int = 0
    private var chaperoneProfileLastLog: Double = 0.0
    private var chaperoneProfileWindow: [Double] = []
    private let chaperoneProfileWindowSize: Int = 120
#endif
    var reprojectedFramesInARow: Int = 0
    var commandBufferFailures: Int = 0
    var roundTripRenderTime: Double = 0.0
    var lastRoundTripRenderTimestamp: Double = 0.0
    
    // Was curious if it improved; it's still juddery.
    var useApplesReprojection = false
    
    private let currentRenderColorFormat: MTLPixelFormat

    init(_ layerRenderer: LayerRenderer?) {
        self.layerRenderer = layerRenderer

        currentRenderColorFormat = layerRenderer?.configuration.colorFormat ??
            (EventHandler.shared.enableHdr ? renderColorFormatHDR : renderColorFormatSDR)

        self.device = layerRenderer?.device ?? MTLCreateSystemDefaultDevice()!
        self.commandQueue = self.device.makeCommandQueue()!

        let dedicated = layerRenderer?.configuration.layout == .dedicated
        let viewCount = dedicated ? 1 : (layerRenderer?.properties.viewCount ?? renderViewCount)
        self.dedicatedViews = dedicated
        self.maxAmplification = viewCount

        mtlVertexDescriptor = Renderer.buildMetalVertexDescriptor()
        mtlVertexDescriptorNoUV = Renderer.buildMetalVertexDescriptorNoUV()

        do {
            pipelineState = try Renderer.buildRenderPipelineWithDevice(device: device,
                                                                       mtlVertexDescriptor: mtlVertexDescriptor,
                                                                       colorFormat: currentRenderColorFormat,
                                                                       depthFormat: layerRenderer?.configuration.depthFormat ?? renderDepthFormat,
                                                                       viewCount: viewCount,
                                                                       vertexShaderName: "vertexShader",
                                                                       fragmentShaderName: "fragmentShader")
        } catch {
            fatalError("Unable to compile render pipeline state.  Error info: \(error)")
        }
        do {
            hudPipelineState = try Renderer.buildRenderPipelineWithDevice(device: device,
                                                                          mtlVertexDescriptor: mtlVertexDescriptor,
                                                                          colorFormat: currentRenderColorFormat,
                                                                          depthFormat: layerRenderer?.configuration.depthFormat ?? renderDepthFormat,
                                                                          viewCount: viewCount,
                                                                          vertexShaderName: "hudVertexShader",
                                                                          fragmentShaderName: "hudFragmentShader")
        } catch {
            fatalError("Unable to compile HUD render pipeline state.  Error info: \(error)")
        }

        let depthStateDescriptorAlways = MTLDepthStencilDescriptor()
        depthStateDescriptorAlways.depthCompareFunction = MTLCompareFunction.always
        depthStateDescriptorAlways.isDepthWriteEnabled = true
        self.depthStateAlways = device.makeDepthStencilState(descriptor:depthStateDescriptorAlways)!
        let depthStateDescriptorAlwaysNoWrite = MTLDepthStencilDescriptor()
        depthStateDescriptorAlwaysNoWrite.depthCompareFunction = .always
        depthStateDescriptorAlwaysNoWrite.isDepthWriteEnabled = false
        self.depthStateAlwaysNoWrite = device.makeDepthStencilState(descriptor: depthStateDescriptorAlwaysNoWrite)!
        
        let depthStateDescriptorGreater = MTLDepthStencilDescriptor()
        depthStateDescriptorGreater.depthCompareFunction = MTLCompareFunction.greater
        depthStateDescriptorGreater.isDepthWriteEnabled = true
        self.depthStateGreater = device.makeDepthStencilState(descriptor:depthStateDescriptorGreater)!
        
        if CVMetalTextureCacheCreate(nil, nil, self.device, nil, &metalTextureCache) != 0 {
            fatalError("CVMetalTextureCacheCreate")
        }
        let depthFormat = layerRenderer?.configuration.depthFormat ?? renderDepthFormat
        frameDepthPipeline = try! Renderer.depthPipeline(device: device, vertex: "videoFrameVertexShader",
                                                         colorFormat: currentRenderColorFormat, depthFormat: depthFormat, viewCount: viewCount)
        clearDepthPipeline = try! Renderer.depthPipeline(device: device, vertex: "clearDepthVertexShader",
                                                         colorFormat: currentRenderColorFormat, depthFormat: depthFormat, viewCount: viewCount)

        hudQuadVertices.withUnsafeBytes {
            hudQuadBuffer = device.makeBuffer(bytes: $0.baseAddress!, length: $0.count)
        }
        
        unitVectorXYZVertices.withUnsafeBytes {
            unitVectorXYZBuffer = device.makeBuffer(bytes: $0.baseAddress!, length: $0.count)
        }
        
        EventHandler.shared.handleRenderStarted()
        EventHandler.shared.renderStarted = true
    }
    
    private let pipelineRebuildQueue = DispatchQueue(label: "Rebuild Render Pipelines", qos: .userInitiated)
    private let pipelineRebuildLock = NSLock()
    private var pendingInputs: PipelineInputs?
    private var retryAfter: Double = 0

    // Only the render thread requests builds. Compile outside the lock and discard superseded work.
    private func videoPipelinesForDisplay(stream: StreamSettings?, format: CMFormatDescription?,
                                          settings: GlobalSettings) -> VideoPipelines? {
        guard let stream, let decoded = stream.decoded, let format else { return nil }
        let key = ChromaKeyParams.current(settings, passthrough: decoded.video.passthrough)
        let inputs = PipelineInputs(stream: stream, format: format, key: key)
        pipelineRebuildLock.lock()
        defer { pipelineRebuildLock.unlock() }
        if readyPipelines?.inputs == inputs {
            pendingInputs = nil
            return readyPipelines
        }
        if pendingInputs != inputs || (retryAfter > 0 && CACurrentMediaTime() >= retryAfter) {
            pendingInputs = inputs
            retryAfter = 0
            pipelineRebuildQueue.async { self.rebuildRenderPipelines(inputs) }
        }
        // A live key change can use the previous complete key policy while it compiles.
        guard readyPipelines?.inputs.stream === stream, readyPipelines?.inputs.format === format else { return nil }
        return readyPipelines
    }

    private func rebuildRenderPipelines(_ inputs: PipelineInputs) {
        pipelineRebuildLock.lock()
        let needed = pendingInputs == inputs
        pipelineRebuildLock.unlock()
        guard needed else { return }
        let states: VideoPipelines?
        do {
            states = try buildVideoPipelines(inputs)
        } catch {
            EventHandler.shared.streamLog("Video pipeline creation failed: \(error)")
            states = nil
        }
        pipelineRebuildLock.lock()
        defer { pipelineRebuildLock.unlock() }
        guard pendingInputs == inputs else { return }
        if let states {
            readyPipelines = states
            pendingInputs = nil
        } else {
            retryAfter = CACurrentMediaTime() + 1
        }
    }

    private func buildVideoPipelines(_ inputs: PipelineInputs) throws -> VideoPipelines {
        let start = inputs.stream.start
        let warp = Warp(start, inputs.stream.decoded?.video.foveated_encoding)
        var gamma = start.encoding_gamma
        var transform = VideoHandler.getYUVTransformForVideoFormat(inputs.format)
        let constants = MTLFunctionConstantValues()
        constants.setWarp(warp)
        inputs.key.setFunctionConstants(constants)
        constants.setConstantValue(&gamma, type: .float, index: ALVRFunctionConstant.encodingGamma.rawValue)
        constants.setConstantValue(&transform.columns.0, type: .float4, index: ALVRFunctionConstant.encodingYUVTransform0.rawValue)
        constants.setConstantValue(&transform.columns.1, type: .float4, index: ALVRFunctionConstant.encodingYUVTransform1.rawValue)
        constants.setConstantValue(&transform.columns.2, type: .float4, index: ALVRFunctionConstant.encodingYUVTransform2.rawValue)
        constants.setConstantValue(&transform.columns.3, type: .float4, index: ALVRFunctionConstant.encodingYUVTransform3.rawValue)

        let library = device.makeDefaultLibrary()!
        func build(_ variant: String, border: Bool = false) throws -> MTLRenderPipelineState {
            let prefix = border ? "videoFrameBorder" : "videoFrame"
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.label = prefix + "_" + variant
            descriptor.vertexFunction = library.makeFunction(name: prefix + "VertexShader")
            descriptor.fragmentFunction = try library.makeFunction(name: prefix + "FragmentShader_" + variant,
                                                                     constantValues: constants)
            descriptor.colorAttachments[0].pixelFormat = currentRenderColorFormat
            descriptor.depthAttachmentPixelFormat = layerRenderer?.configuration.depthFormat ?? renderDepthFormat
            descriptor.maxVertexAmplificationCount = maxAmplification
            return try device.makeRenderPipelineState(descriptor: descriptor)
        }

        return try VideoPipelines(biPlanar: build("YpCbCrBiPlanar"), packed: build("SecretYpCbCrFormats"),
                                  biPlanarBorder: build("YpCbCrBiPlanar", border: true),
                                  packedBorder: build("SecretYpCbCrFormats", border: true),
                                  inputs: inputs)
    }

    // Vertex descriptor with float3 position and float2 UVs
    class func buildMetalVertexDescriptor() -> MTLVertexDescriptor {
        // Create a Metal vertex descriptor specifying how vertices will by laid out for input into our render
        //   pipeline and how we'll layout our Model IO vertices

        let mtlVertexDescriptor = MTLVertexDescriptor()

        mtlVertexDescriptor.attributes[VertexAttribute.position.rawValue].format = MTLVertexFormat.float3
        mtlVertexDescriptor.attributes[VertexAttribute.position.rawValue].offset = 0
        mtlVertexDescriptor.attributes[VertexAttribute.position.rawValue].bufferIndex = BufferIndex.meshPositions.rawValue

        mtlVertexDescriptor.attributes[VertexAttribute.texcoord.rawValue].format = MTLVertexFormat.float2
        mtlVertexDescriptor.attributes[VertexAttribute.texcoord.rawValue].offset = 0
        mtlVertexDescriptor.attributes[VertexAttribute.texcoord.rawValue].bufferIndex = BufferIndex.meshGenerics.rawValue

        mtlVertexDescriptor.layouts[BufferIndex.meshPositions.rawValue].stride = 12
        mtlVertexDescriptor.layouts[BufferIndex.meshPositions.rawValue].stepRate = 1
        mtlVertexDescriptor.layouts[BufferIndex.meshPositions.rawValue].stepFunction = MTLVertexStepFunction.perVertex

        mtlVertexDescriptor.layouts[BufferIndex.meshGenerics.rawValue].stride = 8
        mtlVertexDescriptor.layouts[BufferIndex.meshGenerics.rawValue].stepRate = 1
        mtlVertexDescriptor.layouts[BufferIndex.meshGenerics.rawValue].stepFunction = MTLVertexStepFunction.perVertex

        return mtlVertexDescriptor
    }
    
    // Vertex descriptor without any UV info
    class func buildMetalVertexDescriptorNoUV() -> MTLVertexDescriptor {
        // Create a Metal vertex descriptor specifying how vertices will by laid out for input into our render
        //   pipeline and how we'll layout our Model IO vertices

        let mtlVertexDescriptor = MTLVertexDescriptor()

        mtlVertexDescriptor.attributes[VertexAttribute.position.rawValue].format = MTLVertexFormat.float3
        mtlVertexDescriptor.attributes[VertexAttribute.position.rawValue].offset = 0
        mtlVertexDescriptor.attributes[VertexAttribute.position.rawValue].bufferIndex = BufferIndex.meshPositions.rawValue

        mtlVertexDescriptor.layouts[BufferIndex.meshPositions.rawValue].stride = 12
        mtlVertexDescriptor.layouts[BufferIndex.meshPositions.rawValue].stepRate = 1
        mtlVertexDescriptor.layouts[BufferIndex.meshPositions.rawValue].stepFunction = MTLVertexStepFunction.perVertex

        return mtlVertexDescriptor
    }

    // Generic render pipeline, used for the wireframe rendering.
    class func buildRenderPipelineWithDevice(device: MTLDevice,
                                             mtlVertexDescriptor: MTLVertexDescriptor,
                                             colorFormat: MTLPixelFormat,
                                             depthFormat: MTLPixelFormat,
                                             viewCount: Int,
                                             vertexShaderName: String,
                                             fragmentShaderName: String) throws -> MTLRenderPipelineState {
        /// Build a render state pipeline object

        let library = device.makeDefaultLibrary()

        let vertexFunction = library?.makeFunction(name: vertexShaderName)
        let fragmentFunction = library?.makeFunction(name: fragmentShaderName)

        let pipelineDescriptor = MTLRenderPipelineDescriptor()
        pipelineDescriptor.label = "RenderPipeline"
        pipelineDescriptor.vertexFunction = vertexFunction
        pipelineDescriptor.fragmentFunction = fragmentFunction
        pipelineDescriptor.vertexDescriptor = mtlVertexDescriptor

        pipelineDescriptor.colorAttachments[0].pixelFormat = colorFormat
        pipelineDescriptor.colorAttachments[0].isBlendingEnabled = true
        pipelineDescriptor.colorAttachments[0].rgbBlendOperation = .add
        pipelineDescriptor.colorAttachments[0].alphaBlendOperation = .add
        pipelineDescriptor.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        pipelineDescriptor.colorAttachments[0].sourceAlphaBlendFactor = .sourceAlpha
        pipelineDescriptor.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        pipelineDescriptor.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        
        pipelineDescriptor.depthAttachmentPixelFormat = depthFormat

        pipelineDescriptor.maxVertexAmplificationCount = viewCount
        
        return try device.makeRenderPipelineState(descriptor: pipelineDescriptor)
    }
    
    // Copy/"passthrough" pipeline for transferring from an offscreen MTLTexture
    // to the final MTLTexture.
    func buildCopyPipelineWithDevice(device: MTLDevice,
                                             colorFormat: MTLPixelFormat,
                                             viewCount: Int,
                                             vrrScreenSize: MTLSize?,
                                             vrrPhysSize: MTLSize?,
                                             vertexShaderName: String,
                                             fragmentShaderName: String) throws -> MTLRenderPipelineState {
        /// Build a render state pipeline object

        let library = device.makeDefaultLibrary()
        
        let fragmentConstants = MTLFunctionConstantValues()
        let settings = GlobalSettingsStore.shared.snapshot()
        let chromaKeyParams = ChromaKeyParams.current(settings, passthrough: EventHandler.shared.currentStream?.decoded?.video.passthrough)

        var mutVrrScreenSize = simd_float2(Float(vrrScreenSize?.width ?? 1), Float(vrrScreenSize?.height ?? 1))
        var mutVrrPhysSize = simd_float2(Float(vrrPhysSize?.width ?? 1), Float(vrrPhysSize?.height ?? 1))
        chromaKeyParams.setFunctionConstants(fragmentConstants)
        fragmentConstants.setConstantValue(&mutVrrScreenSize, type: .float2, index: ALVRFunctionConstant.vrrScreenSize.rawValue)
        fragmentConstants.setConstantValue(&mutVrrPhysSize, type: .float2, index: ALVRFunctionConstant.vrrPhysSize.rawValue)

        let vertexFunction = try! library?.makeFunction(name: vertexShaderName, constantValues: fragmentConstants)
        let fragmentFunction = try! library?.makeFunction(name: fragmentShaderName, constantValues: fragmentConstants)

        let pipelineDescriptor = MTLRenderPipelineDescriptor()
        pipelineDescriptor.label = "RenderPipeline"
        pipelineDescriptor.vertexFunction = vertexFunction
        pipelineDescriptor.fragmentFunction = fragmentFunction
        pipelineDescriptor.vertexDescriptor = mtlVertexDescriptorNoUV

        pipelineDescriptor.colorAttachments[0].pixelFormat = colorFormat
        pipelineDescriptor.colorAttachments[0].isBlendingEnabled = false

        pipelineDescriptor.maxVertexAmplificationCount = viewCount
        
        return try device.makeRenderPipelineState(descriptor: pipelineDescriptor)
    }
    
    // Both depth draws run inside the colour pass. Match its formats, but never touch colour.
    private static func depthPipeline(device: MTLDevice, vertex: String, colorFormat: MTLPixelFormat,
                                      depthFormat: MTLPixelFormat, viewCount: Int) throws -> MTLRenderPipelineState {
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.label = "Depth: " + vertex
        descriptor.vertexFunction = device.makeDefaultLibrary()?.makeFunction(name: vertex)
        descriptor.colorAttachments[0].pixelFormat = colorFormat
        descriptor.colorAttachments[0].writeMask = []
        descriptor.depthAttachmentPixelFormat = depthFormat
        descriptor.maxVertexAmplificationCount = viewCount
        return try device.makeRenderPipelineState(descriptor: descriptor)
    }

    private func makeViewUniforms(drawable: LayerRenderer.Drawable?, viewTransforms: [simd_float4x4], sentViewTangents: [simd_float4], realViewTangents: [simd_float4], nearZ: Double, farZ: Double, framePose: simd_float4x4, simdDeviceAnchor: simd_float4x4) -> UniformsArray {
        func uniforms(forViewIndex viewIndex: Int) -> Uniforms {
            let realTangents = realViewTangents[viewIndex]
            let sentTangents = sentViewTangents[viewIndex]
            
            var framePoseNoTranslation = framePose
            var simdDeviceAnchorNoTranslation = simdDeviceAnchor
            framePoseNoTranslation.columns.3 = simd_float4(0.0, 0.0, 0.0, 1.0)
            simdDeviceAnchorNoTranslation.columns.3 = simd_float4(0.0, 0.0, 0.0, 1.0)
            let viewMatrix = (simdDeviceAnchor * viewTransforms[viewIndex]).inverse
            let viewMatrixFrame = (framePoseNoTranslation.inverse * simdDeviceAnchorNoTranslation * viewTransforms[viewIndex]).inverse
            var projection = matrix_identity_float4x4
            if #available(visionOS 2.0, *), drawable != nil {
#if XCODE_BETA_16
                projection = drawable!.computeProjection(viewIndex: viewIndex)
#else
                let p = ProjectiveTransform3D(leftTangent: Double(realTangents[0]),
                          rightTangent: Double(realTangents[1]),
                          topTangent: Double(realTangents[2]),
                          bottomTangent: Double(realTangents[3]),
                          nearZ: nearZ,
                          farZ: farZ,
                          reverseZ: true)
                projection = matrix_float4x4(p)
#endif
            }
            else {
                let p = ProjectiveTransform3D(leftTangent: Double(realTangents[0]),
                          rightTangent: Double(realTangents[1]),
                          topTangent: Double(realTangents[2]),
                          bottomTangent: Double(realTangents[3]),
                          nearZ: nearZ,
                          farZ: farZ,
                          reverseZ: true)
                projection = matrix_float4x4(p)
            }
            return Uniforms(projectionMatrix: projection, modelViewMatrixFrame: viewMatrixFrame, modelViewMatrix: viewMatrix, tangents: sentTangents)
        }
        
        var result = UniformsArray()
        result.uniforms.0 = uniforms(forViewIndex: 0)
        if viewTransforms.count > 1 {
            result.uniforms.1 = uniforms(forViewIndex: 1)
        }
        return result
    }

    // Adjust view transforms for debugging various issues.
    func fixTransform(_ transform: simd_float4x4) -> simd_float4x4 {
        //var out = matrix_identity_float4x4
        //out.columns.3 = transform.columns.3
        //out.columns.3.w = 1.0
        return transform.translationOnly() // TODO: undo this when we fix canted views in 20.15
    }
    
    // Adjusts view tangents for debugging various issues.
    func fixTangents(_ tangents: simd_float4) -> simd_float4 {
        return tangents
    }
    
    func renderToDrawable(_ drawable: LayerRenderer.Drawable) {
        
    }

    private var loggedPhysicalSize = MTLSize(width: 0, height: 0, depth: 0)
    private var drawableSizeLogs = 0

    /// One line when the drawable's physical size changes (the render quality ramps over a short time after it is set), at most 20 per run:
    /// says which quality the frames are really drawn at.
    private func logDrawableSize(_ drawable: LayerRenderer.Drawable) {
        guard drawableSizeLogs < 20, let view = drawable.views.first else { return }
        let texture = dedicatedViews ? view.textureMap.textureIndex : 0
        let maps = drawable.rasterizationRateMaps
        guard maps.indices.contains(texture) else { return }
        let map = maps[texture]
        let p = map.physicalSize(layer: dedicatedViews ? 0 : view.textureMap.sliceIndex)
        if p.width == loggedPhysicalSize.width && p.height == loggedPhysicalSize.height { return }
        loggedPhysicalSize = p
        drawableSizeLogs += 1
        EventHandler.shared.streamLog("drawable eye 0: screen \(map.screenSize.width) x \(map.screenSize.height), physical \(p.width) x \(p.height)")
    }

    // Render-thread only. Reset the request to the configured ceiling on stop
    // and reconnect, even when the previous stream was under GPU pressure.
    private var appliedQuality: Float?
    private func updateQuality(_ stream: StreamSettings?) {
#if XCODE_BETA_26
        if #available(visionOS 26.0, *), let layerRenderer,
           layerRenderer.configuration.isFoveationEnabled {
            let quality = stream?.pacing.requestedQuality ?? 1
            guard appliedQuality != quality else { return }
            layerRenderer.renderQuality = quality == 1 ? layerRenderer.configuration.maxRenderQuality : .init(quality)
            appliedQuality = quality
        }
#endif
    }

    func renderFrame() {
        EventHandler.shared.framesRendered += 1
        EventHandler.shared.totalFramesRendered += 1
        let stream = EventHandler.shared.currentStream
        let refreshRate = stream?.refreshRate ?? defaultRefreshRate
        var streamingActiveForFrame = stream != nil
        var isReprojected = false
        
        var queuedFrame:QueuedFrame? = nil
        
        updateQuality(stream)
        if stream == nil { boundPicture = nil }
        guard let frame = layerRenderer!.queryNextFrame() else { return }
        guard let timing = frame.predictTiming() else { return }

        frame.startUpdate()
        frame.endUpdate()
        LayerRenderer.Clock().wait(until: timing.optimalInputTime)
        frame.startSubmission()
        
        roundTripRenderTime = CACurrentMediaTime() - lastRoundTripRenderTimestamp
        lastRoundTripRenderTimestamp = CACurrentMediaTime()

        let predictedDeadline = LayerRenderer.Clock.Instant.epoch.duration(to: timing.renderingDeadline).timeInterval
        switch EventHandler.shared.pollFrameForDisplay(timeout: FramePacing.maximumWait, stream: stream, deadline: predictedDeadline) {
        case .resubmit(let f):
            queuedFrame = f
            EventHandler.shared.framesRendered -= 1
            isReprojected = false
        case .fresh(let f):
            queuedFrame = f
        case .reprojected(let f):
            queuedFrame = f
            EventHandler.shared.framesRendered -= 1
            isReprojected = true
        case .none:
            break
        }
        let pickedAt = CACurrentMediaTime()
        EventHandler.shared.reportTicksIfDue(stream: stream, quality: appliedQuality)
        
        if queuedFrame == nil && streamingActiveForFrame {
            streamingActiveForFrame = false
        }
        let renderingStreaming = streamingActiveForFrame && queuedFrame != nil
        
        // No command buffer (Metal is out of them or of memory): this frame is skipped the way a missing drawable is below,
        // it does not end the app.
        guard let commandBuffer = commandQueue.makeCommandBuffer() else {
            commandBufferFailures += 1
            if commandBufferFailures == 1 {
                EventHandler.shared.streamLog("Metal gave no command buffer: frame skipped (reported once)")
            }
            if queuedFrame != nil {
                EventHandler.shared.publishShownFrame(queuedFrame, stream: stream)
            }
            return
        }

#if XCODE_BETA_26
        // MTLSize(width: 4338, height: 3478, depth: 1) MTLSize(width: 1888, height: 1792, depth: 1) by default
        // MTLSize(width: 6262, height: 5020, depth: 1) MTLSize(width: 2496, height: 2432, depth: 1) at 1.0 render quality
        var mainDrawable = LayerRenderer.Drawable()
        var drawables: [LayerRenderer.Drawable] = []
        if #available(visionOS 26.0, *) {
            drawables = frame.queryDrawables()
            if drawables.isEmpty {
                if queuedFrame != nil {
                    EventHandler.shared.publishShownFrame(queuedFrame, stream: stream)
                }
                return
            }
            mainDrawable = drawables[0]
            logDrawableSize(mainDrawable)
        }
        else {
            guard let _drawable = frame.queryDrawable() else {
                if queuedFrame != nil {
                    EventHandler.shared.publishShownFrame(queuedFrame, stream: stream)
                }
                return
            }
            mainDrawable = _drawable
            drawables = [_drawable]
        }
#else
        guard let _drawable = frame.queryDrawable() else {
            if queuedFrame != nil {
                EventHandler.shared.publishShownFrame(queuedFrame, stream: stream)
            }
            return
        }
        var mainDrawable = _drawable
        var drawables: [LayerRenderer.Drawable] = [_drawable]
#endif
        
        if let picture = queuedFrame, !picture.viewParamsValid {
            withUnsafeTemporaryAllocation(of: AlvrViewParams.self, capacity: 2) { views in
                alvr_report_compositor_start(picture.timestamp, views.baseAddress!)
                queuedFrame = QueuedFrame(pictureKind: picture.pictureKind, imageBuffer: picture.imageBuffer,
                                          timestamp: picture.timestamp, viewParamsValid: true,
                                          viewParams: [views[0], views[1]])
            }
        }

        let displayFormat = EventHandler.shared.videoFormatForDisplay(for: stream)
        let settings = GlobalSettingsStore.shared.snapshot()
        let pipelines = videoPipelinesForDisplay(stream: stream, format: displayFormat, settings: settings)
        if EventHandler.shared.alvrInitialized && streamingActiveForFrame {
            var ipd = mainDrawable.views.count > 1 ? simd_length(mainDrawable.views[0].transform.columns.3 - mainDrawable.views[1].transform.columns.3) : 0.063
#if targetEnvironment(simulator)
            ipd = 0.063
            print(EventHandler.shared.lastIpd)
#endif
            // The FoV sliders are read when the view config is sent: at the first frame after Enter, and again if they changed
            // since (leaving and entering again on the same connection).
            let fovScaleH = max(fovScaleRange.lowerBound, min(fovScaleRange.upperBound, settings.fovScaleH))
            let fovScaleV = max(fovScaleRange.lowerBound, min(fovScaleRange.upperBound, settings.fovScaleV))
            let fovScaleChanged = EventHandler.shared.lastFovScale != simd_float2(fovScaleH, fovScaleV)
            if abs(EventHandler.shared.lastIpd - ipd) > 0.001 || fovScaleChanged {
                print("Send view config")
                
                if EventHandler.shared.lastIpd != -1 {
                    if abs(EventHandler.shared.lastIpd - ipd) > 0.001 {
                        print("IPD changed!", EventHandler.shared.lastIpd, "->", ipd)
                    }
                    else {
                        print("FoV scale changed:", fovScaleH, fovScaleV)
                    }
                }
                else {
                    print("IPD is", ipd)
                    EventHandler.shared.framesRendered = 0
                }
                
                // TODO: Fix tangents to fill entire FoV if canting ever becomes more intense like PFD was
                let tangentsLeft = mainDrawable.gimmeTangents(viewIndex: 0)
                let tangentsRight = mainDrawable.views.count > 1 ? mainDrawable.gimmeTangents(viewIndex: 1) : tangentsLeft
                let transformLeft = mainDrawable.views[0].transform
                let transformRight = mainDrawable.views.count > 1 ? mainDrawable.views[1].transform : transformLeft
                // Declare the frustum the compositor asks for, per eye, as the stock app does at FoV Scale 1. The lens window depends on the
                // wearer's fit and no visionOS API reports it (the render-context stencil mask covers the whole texture in full immersion),
                // so the client never cuts: an uncalibrated wearer sees the whole panel. Tightening is the streamer's (the wearer's calibrated
                // rectangle, sent to the game as absolute tangents). 1.2.0-1.3.1 cut to a fixed box and left black bars for wider fits.
                let limitedTangentsLeft = tangentsLeft
                let limitedTangentsRight = tangentsRight
                // FoV sliders (horizontal and vertical, 0.6 to 1.4): a factor per axis on what is declared, so the streamer renders, encodes and sends
                // less (or more) angle at the same pixel count. 1.0 = the compositor's whole frustum, as the stock app. Equal values give exactly the
                // old single FoV Scale result (see declaredFovAngles).
                let leftAngles = declaredFovAngles(tangents: limitedTangentsLeft, scaleH: fovScaleH, scaleV: fovScaleV)
                let rightAngles = mainDrawable.views.count > 1 ? declaredFovAngles(tangents: limitedTangentsRight, scaleH: fovScaleH, scaleV: fovScaleV) : leftAngles
                let leftFov = AlvrFov(left: -leftAngles.x, right: leftAngles.y, up: leftAngles.z, down: -leftAngles.w)
                let rightFov = AlvrFov(left: -rightAngles.x, right: rightAngles.y, up: rightAngles.z, down: -rightAngles.w)
                
                let (leftFovCorrected, tangentsLeftCorrected, transformLeftCorrected) = mainDrawable._cantedViewToProportionalCircumscribedOrthogonal(fov: leftFov, viewTransform: transformLeft, fovPostScale: 1.0)
                let (rightFovCorrected, tangentsRightCorrected, transformRightCorrected) = mainDrawable._cantedViewToProportionalCircumscribedOrthogonal(fov: rightFov, viewTransform: transformRight, fovPostScale: 1.0)
                
                EventHandler.shared.viewFovs = [leftFovCorrected, rightFovCorrected]
                EventHandler.shared.viewTransforms = [fixTransform(transformLeftCorrected), mainDrawable.views.count > 1 ? fixTransform(transformRightCorrected) : fixTransform(transformLeftCorrected)]
                EventHandler.shared.lastIpd = ipd
                EventHandler.shared.lastFovScale = simd_float2(fovScaleH, fovScaleV)
                
                // Wait, is this correct?
                if mainDrawable.views.count > 1 {
                    EventHandler.shared.sentViewTangents = [tangentsLeftCorrected, tangentsRightCorrected]
                    EventHandler.shared.realViewTangents = [tangentsLeft, tangentsRight]
                }
                else {
                    EventHandler.shared.sentViewTangents = [tangentsLeftCorrected, tangentsRightCorrected]
                    EventHandler.shared.realViewTangents = [tangentsLeft, tangentsLeft]
                }
                
                
                WorldTracker.shared.sendViewParams(viewTransforms:  EventHandler.shared.viewTransforms, viewFovs: EventHandler.shared.viewFovs)
            }
        }

        objc_sync_enter(EventHandler.shared.frameQueueLock)
        EventHandler.shared.framesSinceLastDecode += 1
        objc_sync_exit(EventHandler.shared.frameQueueLock)
        
        if queuedFrame != nil && !queuedFrame!.viewParamsValid {
            print("aaaaaaaa bad view params")
        }
        
        let vsyncTime = LayerRenderer.Clock.Instant.epoch.duration(to: mainDrawable.frameTiming.presentationTime).timeInterval
        let vsyncTimeNs = UInt64(vsyncTime * Double(NSEC_PER_SEC))
        let framePreviouslyPredictedPose = queuedFrame != nil ? WorldTracker.shared.convertSteamVRViewPose(queuedFrame!.viewParams) : nil
        
        // Do NOT move this, just in case, because DeviceAnchor is wonkey and every DeviceAnchor mutates each other.
        if EventHandler.shared.alvrInitialized && EventHandler.shared.lastIpd != -1 {
            if #available(visionOS 2.0, *) {
                EventHandler.shared.viewTransforms = [fixTransform(mainDrawable.views[0].transform), mainDrawable.views.count > 1 ? fixTransform(mainDrawable.views[1].transform) : fixTransform(mainDrawable.views[0].transform)]
            }
            // TODO: I suspect Apple changes view transforms every frame to account for pupil swim, figure out how to fit the latest view transforms in?
            // Since pupil swim is purely an axial thing, maybe we can just timewarp the view transforms as well idk
            let viewFovs = EventHandler.shared.viewFovs
            let viewTransforms = EventHandler.shared.viewTransforms

            let targetTimestamp = vsyncTime// + (Double(min(alvr_get_head_prediction_offset_ns(), WorldTracker.maxPrediction)) / Double(NSEC_PER_SEC))
            let reportedTargetTimestamp = vsyncTime
            var anchorTimestamp = vsyncTime// + (Double(min(alvr_get_head_prediction_offset_ns(), WorldTracker.maxPrediction)) / Double(NSEC_PER_SEC))//LayerRenderer.Clock.Instant.epoch.duration(to: mainDrawable.frameTiming.trackableAnchorTime).timeInterval

            if !settings.targetHandsAtRoundtripLatency {
                if #available(visionOS 2.0, *) {
                    anchorTimestamp = LayerRenderer.Clock.Instant.epoch.duration(to: mainDrawable.frameTiming.trackableAnchorTime).timeInterval
                }
                else {
                    anchorTimestamp = LayerRenderer.Clock.Instant.epoch.duration(to: mainDrawable.frameTiming.renderingDeadline).timeInterval
                }
            }

            WorldTracker.shared.sendTracking(viewTransforms: viewTransforms, viewFovs: viewFovs, targetTimestamp: targetTimestamp, reportedTargetTimestamp: reportedTargetTimestamp, anchorTimestamp: anchorTimestamp, delay: 0.0)
        }
        else {
#if DEBUG_ALVR_TRACKING
            let viewFovs = EventHandler.shared.viewFovs
            let viewTransforms = EventHandler.shared.viewTransforms

            let targetTimestamp = vsyncTime// + (Double(min(alvr_get_head_prediction_offset_ns(), WorldTracker.maxPrediction)) / Double(NSEC_PER_SEC))
            let reportedTargetTimestamp = vsyncTime
            var anchorTimestamp = vsyncTime// + (Double(min(alvr_get_head_prediction_offset_ns(), WorldTracker.maxPrediction)) / Double(NSEC_PER_SEC))//LayerRenderer.Clock.Instant.epoch.duration(to: mainDrawable.frameTiming.trackableAnchorTime).timeInterval
            
            WorldTracker.shared.sendTracking(viewTransforms: viewTransforms, viewFovs: viewFovs, targetTimestamp: targetTimestamp, reportedTargetTimestamp: reportedTargetTimestamp, anchorTimestamp: anchorTimestamp, delay: 0.0)
#endif
        }
        
        let deviceAnchor = WorldTracker.shared.worldTracking.queryDeviceAnchor(atTimestamp: vsyncTime)
        
        // List of reasons to not display a frame
        var frameIsSuitableForDisplaying = pipelines != nil
        //print(EventHandler.shared.lastIpd, WorldTracker.shared.worldTrackingAddedOriginAnchor, EventHandler.shared.framesRendered)
        if EventHandler.shared.lastIpd == -1 || EventHandler.shared.framesRendered < Int(refreshRate) {
            // Don't show frame if we haven't sent the view config and received frames
            // with that config applied.
            frameIsSuitableForDisplaying = false
            print("IPD is bad, no frame", EventHandler.shared.framesRendered)
        }
        if !WorldTracker.shared.worldTrackingAddedOriginAnchor && EventHandler.shared.framesRendered < 300 {
            // Don't show frame if we haven't figured out our origin yet.
            frameIsSuitableForDisplaying = false
            print("Origin is bad, no frame")
        }
        if displayFormat == nil {
            frameIsSuitableForDisplaying = false
            print("Missing video format, no frame")
        }
        
        let videoFrame: VideoDraw?
        if renderingStreaming, frameIsSuitableForDisplaying, let picture = queuedFrame, let pipelines {
            videoFrame = prepareVideo(picture, pipelines: pipelines)
            // A failed import still presents the room, but never acknowledges a missing picture.
            if videoFrame == nil { queuedFrame = nil }
        } else {
            boundPicture = nil
            videoFrame = nil
        }
        let deadline = LayerRenderer.Clock.Instant.epoch.duration(to: mainDrawable.frameTiming.renderingDeadline).timeInterval
        commandBuffer.addCompletedHandler { [queuedFrame, videoFrame] buffer in
            // Core Video requires the CVMetalTexture wrappers to live through GPU completion.
            withExtendedLifetime(videoFrame) {}
            if videoFrame != nil && buffer.status == .completed && EventHandler.shared.currentStream === stream {
                stream?.pacing.record(picked: pickedAt, start: buffer.gpuStartTime, end: buffer.gpuEndTime,
                                      deadline: deadline, presentation: vsyncTime)
            }
            if EventHandler.shared.alvrInitialized, let submitted = queuedFrame, EventHandler.shared.markSubmitted(submitted.timestamp, stream: stream) {
                let currentTimeNs = UInt64(CACurrentMediaTime() * Double(NSEC_PER_SEC))
                // A frame finished after its presentation time has no vsync queue left (0, not a wrapped ~1.8e19 ns that would
                // pin the head-prediction average at its cap for the next statistics window)
                alvr_report_submit(submitted.timestamp, vsyncTimeNs > currentTimeNs ? vsyncTimeNs - currentTimeNs : 0)
            }
        }

        if videoFrame == nil {
            reprojectedFramesInARow = 0
            // Things to do once if no frame is rendering (show the wireframe)
            if EventHandler.shared.totalFramesRendered > 300 {
                fadeInOverlayAlpha += 0.02
            }
        }
        else {
            // Things to do if a frame is rendering (fade wireframe, or show wireframe is reprojection is too long)
            fadeInOverlayAlpha -= 0.01
            if fadeInOverlayAlpha < 0.0 {
                fadeInOverlayAlpha = 0.0
            }
            
            if isReprojected && useApplesReprojection {
                LayerRenderer.Clock().wait(until: mainDrawable.frameTiming.renderingDeadline)
            }
            
            if isReprojected {
                reprojectedFramesInARow += 1
                if reprojectedFramesInARow > Int(refreshRate) {
                    fadeInOverlayAlpha += 0.02
                }
            }
            else {
                reprojectedFramesInARow = 0
                fadeInOverlayAlpha -= 0.02
            }
        }

        // Update proximity and haptics once per frame, even if the system requests several drawables.
        let roomPose = deviceAnchor?.originFromAnchorTransform
        // Room overlays follow the physical headset. The game's height offset stays in sendTracking.
        let simdDeviceAnchor = roomPose ?? matrix_identity_float4x4
        let trackedHead = deviceAnchor?.isTracked == true ? roomPose?.columns.3.asFloat3() : nil
        let chaperone = updateChaperone(headPosition: videoFrame == nil ? nil : trackedHead, distance: settings.chaperoneDistanceCm)
        for drawable in drawables {
            drawable.deviceAnchor = deviceAnchor
            
            let viewTransforms = drawable.views.map { $0.transform }
            let sentViewTangents = EventHandler.shared.sentViewTangents
            let realViewTangents = EventHandler.shared.realViewTangents
            let nearZ =  Double(drawable.depthRange.y)
            let farZ = Double(drawable.depthRange.x)
            let framePose = videoFrame == nil ? simdDeviceAnchor : (framePreviouslyPredictedPose ?? matrix_identity_float4x4)
            
#if DEBUG_ALVR_TRACKING
            WorldTracker.shared.lockDebuggables()
            
            let headDebug = (simdDeviceAnchor.columns.3.asFloat3() - simdDeviceAnchor.columns.2.asFloat3()).asFloat4x4() * simdDeviceAnchor.orientationOnly().asFloat4x4()
            WorldTracker.shared.addDebuggablePose(headDebug, 0.1)
            
            for transform in viewTransforms {
                let mat = headDebug * transform
                WorldTracker.shared.addDebuggablePose(mat, 0.05)
            }
            
            WorldTracker.shared.unlockDebuggables()
#endif
            let uniforms = makeViewUniforms(drawable: drawable, viewTransforms: viewTransforms,
                                            sentViewTangents: sentViewTangents, realViewTangents: realViewTangents,
                                            nearZ: nearZ, farZ: farZ, framePose: framePose, simdDeviceAnchor: simdDeviceAnchor)
            renderDrawable(drawable, commandBuffer: commandBuffer, uniforms: uniforms, video: videoFrame, chaperone: chaperone)
            drawable.encodePresent(commandBuffer: commandBuffer)
        }
        
        coolPulsingColorsTime += 0.005
        if coolPulsingColorsTime > 4.0 {
            coolPulsingColorsTime = 0.0
        }
        
        if fadeInOverlayAlpha > 1.0 {
            fadeInOverlayAlpha = 1.0
        }
        if fadeInOverlayAlpha < 0.0 {
            fadeInOverlayAlpha = 0.0
        }
        
        commandBuffer.commit()
        frame.endSubmission()
        
        EventHandler.shared.publishShownFrame(queuedFrame, stream: stream)
        EventHandler.shared.lastQueuedFramePose = framePreviouslyPredictedPose
    }
    
    // Pulse the wireframe between cyan and blue.
    func coolPulsingColor() -> simd_float4 {
        // Color picked from the ALVR logo
        let lightColor = simd_float4(0.05624, 0.73124, 0.75999, 1.0)
        let darkColor = simd_float4(0.01305, 0.26223, 0.63828, 1.0)
        var switchingFnT: Float = 0.0 // hold on light
        
        if coolPulsingColorsTime >= 1.0 && coolPulsingColorsTime < 2.0 {
            switchingFnT = coolPulsingColorsTime - 1.0 // light -> dark
        }
        else if coolPulsingColorsTime >= 2.0 && coolPulsingColorsTime < 3.0 {
            switchingFnT = 1.0 // hold on dark
        }
        else if coolPulsingColorsTime >= 3.0 && coolPulsingColorsTime < 4.0 {
            switchingFnT = coolPulsingColorsTime - 2.0 // dark -> light
        }

        var switchingFn = sin(switchingFnT * Float.pi * 0.5)
        if coolPulsingColorsTime >= 4.0 {
            switchingFn = 0.0
        }
        return simd_mix(lightColor, darkColor, simd_float4(repeating: switchingFn))
    }
    
    // Can draw planes with debug colors, or with a subtle transparency change based on the type.
    func planeToColor(plane: PlaneAnchor) -> simd_float4 {
        let planeAlpha = fadeInOverlayAlpha
        var subtleChange = 0.75 + ((Float(plane.id.hashValue & 0xFF) / Float(0xff)) * 0.25)
        
        if drawPlanesWithInformedColors {
            switch(plane.classification) {
                case .ceiling: // #62ea80
                    return simd_float4(0.3843137254901961, 0.9176470588235294, 0.5019607843137255, 1.0) * subtleChange * planeAlpha
                case .door: // #1a5ff4
                    return simd_float4(0.10196078431372549, 0.37254901960784315, 0.9568627450980393, 1.0) * subtleChange * planeAlpha
                case .floor: // #bf6505
                    return simd_float4(0.7490196078431373, 0.396078431372549, 0.0196078431372549, 1.0) * subtleChange * planeAlpha
                case .seat: // #ef67af
                    return simd_float4(0.9372549019607843, 0.403921568627451, 0.6862745098039216, 1.0) * subtleChange * planeAlpha
                case .table: // #c937d3
                    return simd_float4(0.788235294117647, 0.21568627450980393, 0.8274509803921568, 1.0) * subtleChange * planeAlpha
                case .wall: // #dced5e
                    return simd_float4(0.8627450980392157, 0.9294117647058824, 0.3686274509803922, 1.0) * subtleChange * planeAlpha
                case .window: // #4aefce
                    return simd_float4(0.2901960784313726, 0.9372549019607843, 0.807843137254902, 1.0) * subtleChange * planeAlpha
                case .unknown: // #0e576b
                    return simd_float4(0.054901960784313725, 0.3411764705882353, 0.4196078431372549, 1.0) * subtleChange * planeAlpha
                case .undetermined: // #749606
                    return simd_float4(0.4549019607843137, 0.5882352941176471, 0.023529411764705882, 1.0) * subtleChange * planeAlpha
                default:
                    return simd_float4(1.0, 0.0, 0.0, 1.0) * subtleChange * planeAlpha // red
            }
        }
        else {
            if plane.classification == .ceiling {
                subtleChange *= 0.4
            }
            else if plane.classification == .wall {
                subtleChange *= 0.1
            }
            else if plane.classification == .floor {
                subtleChange *= 0.2
            }
            else if plane.classification == .seat {
                subtleChange *= 0.5
            }
            else {
                subtleChange = 0.01
            }
            return coolPulsingColor() * subtleChange * planeAlpha
        }
    }
    
    // Line color for a given ARKit Plane
    func planeToLineColor(plane: PlaneAnchor) -> simd_float4 {
        let planeAlpha = fadeInOverlayAlpha
        let subtleChange = 0.75 + ((Float(plane.id.hashValue & 0xFF) / Float(0xff)) * 0.25)
        
        if drawPlanesWithInformedColors {
            return planeToColor(plane: plane)
        }
        else {
            return coolPulsingColor() * subtleChange * planeAlpha
        }
    }
    

    /// One pass for a layered drawable, or one pass per physical texture for dedicated views.
    private func renderDrawable(_ drawable: LayerRenderer.Drawable, commandBuffer: MTLCommandBuffer,
                                uniforms: UniformsArray, video: VideoDraw?, chaperone: [(PlaneAnchor, simd_float4)]) {
        let overlay = snapshotOverlay()
        if dedicatedViews {
            for eye in drawable.views.indices {
                renderTarget(drawable, views: eye..<(eye + 1), commandBuffer: commandBuffer, uniforms: uniforms,
                             video: video, overlay: overlay, chaperone: chaperone)
            }
        } else {
            renderTarget(drawable, views: drawable.views.indices, commandBuffer: commandBuffer, uniforms: uniforms,
                         video: video, overlay: overlay, chaperone: chaperone)
        }
    }

    private func renderTarget(_ drawable: LayerRenderer.Drawable, views: Range<Int>, commandBuffer: MTLCommandBuffer,
                              uniforms: UniformsArray, video: VideoDraw?, overlay: Overlay,
                              chaperone: [(PlaneAnchor, simd_float4)]) {
        guard let first = views.first else { return }
        let maps = views.map { drawable.views[$0].textureMap }
        let texture = dedicatedViews ? maps[0].textureIndex : 0
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.colorTextures[texture]
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        let opaque = video != nil && video?.border == nil
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: opaque ? 1 : 0)
        pass.depthAttachment.texture = drawable.depthTextures[texture]
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .store
        pass.depthAttachment.clearDepth = Double(backgroundDepth)
        let rateMaps = drawable.rasterizationRateMaps
        if rateMaps.indices.contains(texture) {
            pass.rasterizationRateMap = rateMaps[texture]
        }
        if views.count > 1 {
            pass.renderTargetArrayLength = drawable.colorTextures[texture].arrayLength
        } else if !dedicatedViews {
            pass.colorAttachments[0].slice = maps[0].sliceIndex
            pass.depthAttachment.slice = maps[0].sliceIndex
        }

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            fatalError("Failed to create drawable render encoder")
        }
        encoder.label = dedicatedViews ? "AirFrameXR eye \(first)" : "AirFrameXR drawable"
        encoder.setFrontFacing(.counterClockwise)
#if !targetEnvironment(simulator)
        encoder.setDepthClipMode(.clamp)
#endif
        // Metal copies the small uniform block for each pass. The right eye cannot overwrite
        // the left eye's view selection while its commands are still in flight.
        var passUniforms = uniforms
        passUniforms.firstView = Int32(first)
        encoder.setVertexBytes(&passUniforms, length: MemoryLayout<UniformsArray>.stride, index: BufferIndex.uniforms.rawValue)
        encoder.setViewports(maps.map { $0.viewport })
        if views.count > 1 {
            var mappings = maps.enumerated().map { index, map in
                MTLVertexAmplificationViewMapping(viewportArrayIndexOffset: UInt32(index),
                                                  renderTargetArrayIndexOffset: UInt32(map.sliceIndex))
            }
            encoder.setVertexAmplificationCount(views.count, viewMappings: &mappings)
        }

        if let video {
            drawVideo(video, on: encoder)
        }
        let drewOverlay = drawOverlay(overlay, on: encoder)
        let drewChaperone = drawChaperone(chaperone, on: encoder)
        if drewOverlay || drewChaperone {
            // Overlay depth may extend beyond the picture. Reset the entire view before restoring the quad.
            clearDepth(backgroundDepth, on: encoder)
        }
        if video == nil || drewOverlay || drewChaperone {
            encoder.setTriangleFillMode(.fill)
            encoder.setCullMode(.back)
            encoder.setDepthStencilState(depthStateAlways)
            encoder.setRenderPipelineState(frameDepthPipeline)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        encoder.endEncoding()
    }

    // A fullscreen triangle resets depth within each amplified viewport without ending the pass.
    private func clearDepth(_ value: Float, on encoder: MTLRenderCommandEncoder) {
        var depth = value
        encoder.setTriangleFillMode(.fill)
        encoder.setCullMode(.none)
        encoder.setDepthStencilState(depthStateAlways)
        encoder.setRenderPipelineState(clearDepthPipeline)
        encoder.setVertexBytes(&depth, length: MemoryLayout<Float>.size, index: BufferIndex.depthClear.rawValue)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    }

    private func beginOverlay(on encoder: MTLRenderCommandEncoder) {
        // Each group used to start with its own clear. A wall must remain visible over the wireframe.
        clearDepth(0, on: encoder)
        encoder.setCullMode(.back)
        encoder.setRenderPipelineState(pipelineState)
        encoder.setDepthStencilState(depthStateGreater)
    }

    // Build the texture views and sample the live sharpening flag once for all drawables and both eyes.
    private func prepareVideo(_ queuedFrame: QueuedFrame, pipelines: VideoPipelines) -> VideoDraw? {
        let inputs = pipelines.inputs
        if boundPicture?.buffer !== queuedFrame.imageBuffer || boundPicture?.stream !== inputs.stream ||
           boundPicture?.format !== inputs.format {
            boundPicture = bindPicture(queuedFrame.imageBuffer, inputs: inputs)
        } else if inputs.stream.start.visionos_telemetry {
            inputs.stream.pacing.reusedTexture()
        }
        guard let picture = boundPicture else { return nil }
        bindingFailed = false
        let packed = picture.packed
        let border = packed ? pipelines.packedBorder : pipelines.biPlanarBorder
        return VideoDraw(frame: packed ? pipelines.packed : pipelines.biPlanar,
                         border: inputs.key.enabled ? border : nil,
                         sharpen: packed ? nil : (alvr_airframexr_sharpen_enabled() ? 1 : 0),
                         planes: picture.planes)
    }

    private func bindPicture(_ pixelBuffer: CVImageBuffer, inputs: PipelineInputs) -> BoundPicture? {
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let packed = VideoHandler.isFormatSecret(format)
        if lastVideoFormat != format {
            lastVideoFormat = format
            let path = packed ? "packed, bilinear" : "bi-planar, adaptive with optional CAS"
            EventHandler.shared.streamLog("Video format \(format) (\(path))")
        }
        let textureTypes = VideoHandler.getTextureTypesForFormat(format)
        var planes: [(CVMetalTexture, MTLTexture)] = []
        planes.reserveCapacity(textureTypes.count)
        let count = packed ? 1 : 2
        let nonPlanar = packed && CVPixelBufferGetPlaneCount(pixelBuffer) == 0
        guard textureTypes.count >= count, !textureTypes.prefix(count).contains(.invalid),
              nonPlanar || CVPixelBufferGetPlaneCount(pixelBuffer) >= count else {
            return bindingFailure("Unsupported video planes for format \(format)")
        }
        for (i, textureType) in textureTypes.prefix(count).enumerated() {
            var textureOut: CVMetalTexture?
            let width = nonPlanar ? CVPixelBufferGetWidth(pixelBuffer) : CVPixelBufferGetWidthOfPlane(pixelBuffer, i)
            let height = nonPlanar ? CVPixelBufferGetHeight(pixelBuffer) : CVPixelBufferGetHeightOfPlane(pixelBuffer, i)
            let err = CVMetalTextureCacheCreateTextureFromImage(nil, metalTextureCache, pixelBuffer, nil,
                                                                textureType, width, height, i, &textureOut)
            guard err == 0, let textureOut, let metalTexture = CVMetalTextureGetTexture(textureOut) else {
                return bindingFailure("Cannot bind video plane \(i), CVReturn \(err)")
            }
            planes.append((textureOut, metalTexture))
        }
        return BoundPicture(buffer: pixelBuffer, stream: inputs.stream, format: inputs.format,
                            planes: planes, packed: packed)
    }

    private func bindingFailure(_ message: String) -> BoundPicture? {
        if !bindingFailed { EventHandler.shared.streamLog(message) }
        bindingFailed = true
        return nil
    }

    private func drawVideo(_ video: VideoDraw, on renderEncoder: MTLRenderCommandEncoder) {
        renderEncoder.pushDebugGroup("Video")
        renderEncoder.setRenderPipelineState(video.frame)
        if var sharpen = video.sharpen {
            renderEncoder.setFragmentBytes(&sharpen, length: MemoryLayout<UInt32>.size,
                                           index: BufferIndex.videoOptions.rawValue)
        }
        for (i, plane) in video.planes.enumerated() {
            renderEncoder.setFragmentTexture(plane.1, index: i)
        }

        // The frame shader emits premultiplied zero for keyed pixels, so it still writes the quad's depth.
        renderEncoder.setCullMode(.back)
        renderEncoder.setDepthStencilState(depthStateAlways)
        renderEncoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        if let borderPipeline = video.border {
            renderEncoder.setCullMode(.none)
            renderEncoder.setDepthStencilState(depthStateAlwaysNoWrite)
            renderEncoder.setRenderPipelineState(borderPipeline)
            renderEncoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 10)
        }
        renderEncoder.popDebugGroup()
    }

    // Start each overlay group's depth work lazily, only on its first actual draw.
    private func bindPlane(_ transform: simd_float4x4, color: simd_float4, proximity: Bool,
                           on encoder: MTLRenderCommandEncoder, firstBind: inout Bool) {
        if firstBind {
            beginOverlay(on: encoder)
            firstBind = false
        }
        var plane = PlaneUniform(planeTransform: transform, planeColor: color, planeDoProximity: proximity ? 1 : 0)
        encoder.setVertexBytes(&plane, length: MemoryLayout<PlaneUniform>.stride, index: BufferIndex.planeUniforms.rawValue)
    }

    private func drawPlane(_ plane: PlaneAnchor, color: simd_float4, fill: MTLTriangleFillMode,
                           on encoder: MTLRenderCommandEncoder, firstBind: inout Bool) {
        let faces = plane.geometry.meshFaces
        guard faces.primitive == .triangle, faces.count > 0 else { return }
        let vertices = plane.geometry.meshVertices.buffer
        encoder.setVertexBuffer(vertices, offset: 0, index: VertexAttribute.position.rawValue)
        encoder.setVertexBuffer(vertices, offset: 0, index: VertexAttribute.texcoord.rawValue)
        bindPlane(plane.originFromAnchorTransform, color: color, proximity: fill == .fill, on: encoder, firstBind: &firstBind)
        encoder.setTriangleFillMode(fill)
        encoder.drawIndexedPrimitives(type: .triangle, indexCount: faces.count * 3,
                                      indexType: faces.bytesPerIndex == 2 ? .uint16 : .uint32,
                                      indexBuffer: faces.buffer, indexBufferOffset: 0)
    }

    private struct Overlay {
        var planes: [PlaneAnchor] = []
        var transforms: [simd_float4x4] = []
        var scales: [Float] = []
        var meshes: [(simd_float4x4, simd_float4)] = []
    }

    // Consume debug geometry once and keep the same plane set for both eyes.
    private func snapshotOverlay() -> Overlay {
        let tracker = WorldTracker.shared
        var overlay = Overlay()
        if fadeInOverlayAlpha > 0 {
            tracker.lockPlaneAnchors()
            overlay.planes = Array(tracker.planeAnchors.values)
            tracker.unlockPlaneAnchors()
        }
        tracker.lockDebuggables()
        swap(&overlay.transforms, &tracker.debuggableMats)
        swap(&overlay.scales, &tracker.debuggableScales)
        swap(&overlay.meshes, &tracker.debuggableMeshes)
        tracker.unlockDebuggables()
        return overlay
    }

    private func drawOverlay(_ overlay: Overlay, on renderEncoder: MTLRenderCommandEncoder) -> Bool {
        var firstBind = true
        // Draw all fills before the wireframe, using the same depth test for both.
        for plane in overlay.planes {
            drawPlane(plane, color: planeToColor(plane: plane), fill: .fill, on: renderEncoder, firstBind: &firstBind)
        }
        for plane in overlay.planes {
            drawPlane(plane, color: planeToLineColor(plane: plane), fill: .lines, on: renderEncoder, firstBind: &firstBind)
        }

        for (matTransform, basisScaleFactor) in zip(overlay.transforms, overlay.scales) {
            let basisColors = [simd_float4(1.0, 0.0, 0.0, 1.0), simd_float4(0.0, 1.0, 0.0, 1.0), simd_float4(0.0, 0.0, 1.0, 1.0)]
            let basisScale = simd_float3x3(basisScaleFactor).asFloat4x4()
            let transform = matTransform.columns.3.asFloat3().asFloat4x4() * (basisScale * matTransform.orientationOnly().asFloat4x4())

            for i in 0..<3 {
                renderEncoder.setVertexBuffer(unitVectorXYZBuffer, offset: 0, index: VertexAttribute.position.rawValue)
                renderEncoder.setVertexBuffer(unitVectorXYZBuffer, offset: (3*4)*4, index: VertexAttribute.texcoord.rawValue)

                bindPlane(transform, color: basisColors[i], proximity: false, on: renderEncoder, firstBind: &firstBind)
                renderEncoder.setTriangleFillMode(.lines)
                renderEncoder.drawPrimitives(type: .triangle, vertexStart: 3*i, vertexCount: 3)
            }
        }

        // Render solid bodies (currently only the Steam Controller shell).
        if !overlay.meshes.isEmpty, let meshBuffer = ibexMeshBuffer(), ibexMeshVertexCount > 0 {
            for (matTransform, color) in overlay.meshes {
                renderEncoder.setVertexBuffer(meshBuffer, offset: 0, index: VertexAttribute.position.rawValue)
                // Texcoords are unused by the plane fragment shader, which is
                // flat-coloured — bind the position buffer again rather than
                // carrying a second one purely to satisfy the descriptor.
                renderEncoder.setVertexBuffer(meshBuffer, offset: 0, index: VertexAttribute.texcoord.rawValue)

                bindPlane(matTransform, color: color, proximity: false, on: renderEncoder, firstBind: &firstBind)
                renderEncoder.setTriangleFillMode(.lines)
                renderEncoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: ibexMeshVertexCount)
            }
        }

        return !firstBind
    }

    private func drawChaperone(_ renderables: [(PlaneAnchor, simd_float4)], on renderEncoder: MTLRenderCommandEncoder) -> Bool {
        var firstBind = true
        for (plane, color) in renderables {
            drawPlane(plane, color: color, fill: .fill, on: renderEncoder, firstBind: &firstBind)
        }
        return !firstBind
    }

    private func updateChaperone(headPosition: SIMD3<Float>?, distance: Int) -> [(PlaneAnchor, simd_float4)] {
        guard distance > 0, let headPosition else {
            if chaperoneSystem.isEnabled { chaperoneSystem.reset() }
            return []
        }
        let planesSnapshot = WorldTracker.shared.snapshotPlaneData()
#if CHAPERONE_PROFILE
        let profileStart = CACurrentMediaTime()
#endif
        let controllers = WorldTracker.shared.chaperoneControllers()
        let output = chaperoneSystem.update(planes: planesSnapshot,
                                            headPosition: headPosition,
                                            leftController: controllers.left,
                                            rightController: controllers.right,
                                            chaperoneDistanceCm: distance,
                                            now: CACurrentMediaTime()) { isLeft, amplitude, duration in
            WorldTracker.shared.enqueueHapticsPulse(isLeft: isLeft, amplitude: amplitude, duration: duration)
        }

#if CHAPERONE_PROFILE
        let elapsedMs = (CACurrentMediaTime() - profileStart) * 1000.0
        chaperoneProfileAccumMs += elapsedMs
        chaperoneProfileSamples += 1
        chaperoneProfileWindow.append(elapsedMs)
        if chaperoneProfileWindow.count > chaperoneProfileWindowSize {
            chaperoneProfileWindow.removeFirst(chaperoneProfileWindow.count - chaperoneProfileWindowSize)
        }
        let now = CACurrentMediaTime()
        if now - chaperoneProfileLastLog > 2.0 {
            chaperoneProfileLastLog = now
            let avg = chaperoneProfileAccumMs / Double(max(1, chaperoneProfileSamples))
            let maxSample = chaperoneProfileWindow.max() ?? 0.0
            var median: Double = 0.0
            if !chaperoneProfileWindow.isEmpty {
                let sorted = chaperoneProfileWindow.sorted()
                median = sorted[sorted.count / 2]
            }
            let recomputeSamples = max(1, output.profile.recomputeSamples)
            let recomputePct = Int((Double(output.profile.recomputeTrue) / Double(recomputeSamples)) * 100.0)
            let avgRenderables = Double(output.profile.renderableCount) / Double(recomputeSamples)
            print("[ChaperoneProfile] avg=\(String(format: "%.3f", avg))ms median=\(String(format: "%.3f", median))ms max=\(String(format: "%.3f", maxSample))ms samples=\(chaperoneProfileSamples) planes=\(planesSnapshot.count) recompute=\(recomputePct)% exact=\(output.profile.exactProximityChecks) renderables=\(String(format: "%.1f", avgRenderables)) interval=\(output.profile.recomputeIntervalFrames)")
            chaperoneProfileAccumMs = 0.0
            chaperoneProfileSamples = 0
        }
#endif
        return output.renderables
    }
}
