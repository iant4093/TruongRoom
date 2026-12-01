import Foundation
import Metal
import PhotoDomain

/// Reusable presentation textures (RGBA16Float, top-down, display color space). A frame
/// returns its texture here when its last reference goes away (the canvas holds frames
/// inside draw command-buffer completion handlers, so a texture is never reused while
/// the GPU reads it). At most `limit` free textures are kept, only of recent sizes.
final class PresentationTexturePool: Sendable {
    static let freeLimit = 4

    private struct State {
        var free: [any MTLTexture] = []
        var allocations = 0
    }

    private let context: MetalRenderContext
    private let state = Protected(State())

    init(context: MetalRenderContext) {
        self.context = context
    }

    func checkout(width: Int, height: Int) throws(PhotoError) -> any MTLTexture {
        let reused = state.withLock { state -> (any MTLTexture)? in
            guard let index = state.free.firstIndex(where: { $0.width == width && $0.height == height }) else { return nil }
            return state.free.remove(at: index)
        }
        if let reused { return reused }
        let texture = try context.makeSurfaceTexture(width: width, height: height)
        state.withLock { $0.allocations += 1 }
        return texture
    }

    /// The recycle hook a frame calls from `deinit` (any thread).
    var recycler: @Sendable (any MTLTexture) -> Void {
        let state = self.state
        return { texture in
            let box = UncheckedTexture(texture)
            state.withLock { state in
                state.free.append(box.texture)
                if state.free.count > Self.freeLimit { state.free.removeFirst(state.free.count - Self.freeLimit) }
            }
        }
    }

    var freeCount: Int { state.withLock { $0.free.count } }

    func removeAll() {
        state.withLock { $0.free = [] }
    }
}

/// Moves a texture reference across a `@Sendable` boundary. Safe because presentation
/// textures are only written by one render at a time and read after its completion.
struct UncheckedTexture: @unchecked Sendable {
    let texture: any MTLTexture

    init(_ texture: any MTLTexture) {
        self.texture = texture
    }
}
