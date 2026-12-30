@preconcurrency import CocoaSpice
@preconcurrency import CocoaSpiceRenderer
import CoreVideo
import Foundation
import IOSurface
import Metal

/// Seamless mode's frames for other processes (one Mac process per Windows app): every guest display update is copied
/// into the next of three IOSurfaces, which those processes show directly (a layer's contents). The surfaces are not
/// global: they reach those processes as Mach ports (`HostPorts`). A renderer of the
/// display like the windows' own, on the same command queue, so it copies a frame only after it is complete.
final class SeamlessFrameShare: NSObject, CSRenderer, @unchecked Sendable {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    var viewportOrigin: CGPoint = .zero
    var viewportScale: CGFloat = 1

    /// The surfaces (all of the display's size) and their Metal textures; `surfaceIDs` changes with the display size.
    private(set) var surfaces: [IOSurfaceRef] = []
    private var textures: [MTLTexture] = []
    private var next = 0
    private let lock = NSLock()
    /// A new set of surfaces, or a new frame in surface `index` (main queue).
    var onSurfaces: (([IOSurfaceRef], CGSize) -> Void)?
    var onFrame: ((Int) -> Void)?

    init(device: MTLDevice, commandQueue: MTLCommandQueue) {
        self.device = device
        self.commandQueue = commandQueue
    }

    // swiftlint:disable:next function_parameter_count
    func renderSouce(
        _ renderSource: any CSRenderSource, copy sourceBuffer: any MTLBuffer, region: MTLRegion, sourceOffset: UInt,
        sourceBytesPerRow: UInt, completion: (@Sendable () -> Void)?
    ) {
        // The first renderer copies the update into the display's texture: here it goes straight to the surface too.
        guard let texture = renderSource.texture else {
            completion?()
            return
        }
        let buffer = commandQueue.makeCommandBuffer()
        let blit = buffer?.makeBlitCommandEncoder()
        blit?.copy(
            from: sourceBuffer, sourceOffset: Int(sourceOffset), sourceBytesPerRow: Int(sourceBytesPerRow), sourceBytesPerImage: 0,
            sourceSize: region.size, to: texture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: region.origin)
        blit?.endEncoding()
        buffer?.commit()
        share(texture, completion: completion)
    }

    func invalidateRenderSource(_ renderSource: any CSRenderSource, withCompletion completion: (@Sendable () -> Void)?) {
        guard let texture = renderSource.texture, renderSource.isVisible else {
            completion?()
            return
        }
        share(texture, completion: completion)
    }

    func disableRender() {}

    /// Copies the display's texture into the next surface, then says so.
    private func share(_ texture: MTLTexture, completion: (@Sendable () -> Void)?) {
        lock.lock()
        if surfaces.isEmpty || textures.first?.width != texture.width || textures.first?.height != texture.height {
            makeSurfaces(width: texture.width, height: texture.height, format: texture.pixelFormat)
        }
        let index = next
        next = (next + 1) % max(textures.count, 1)
        let target = textures.isEmpty ? nil : textures[index]
        lock.unlock()
        guard let target, let buffer = commandQueue.makeCommandBuffer(), let blit = buffer.makeBlitCommandEncoder() else {
            completion?()
            return
        }
        blit.copy(from: texture, to: target)
        blit.endEncoding()
        buffer.addCompletedHandler { [weak self] _ in
            DispatchQueue.main.async { self?.onFrame?(index) }
            completion?()
        }
        buffer.commit()
    }

    private func makeSurfaces(width: Int, height: Int, format: MTLPixelFormat) {
        surfaces = []
        textures = []
        for _ in 0..<3 {
            let properties: [String: Any] = [
                kIOSurfaceWidth as String: width, kIOSurfaceHeight as String: height, kIOSurfaceBytesPerElement as String: 4,
                kIOSurfacePixelFormat as String: kCVPixelFormatType_32BGRA,
            ]
            guard let surface = IOSurfaceCreate(properties as CFDictionary) else { continue }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: format, width: width, height: height, mipmapped: false)
            descriptor.usage = [.shaderRead]
            descriptor.storageMode = .shared
            guard let texture = device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0) else { continue }
            surfaces.append(surface)
            textures.append(texture)
        }
        let shared = surfaces
        let size = CGSize(width: width, height: height)
        DispatchQueue.main.async { [weak self] in self?.onSurfaces?(shared, size) }
    }
}
