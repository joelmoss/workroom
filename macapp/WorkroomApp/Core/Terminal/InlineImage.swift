import CoreGraphics
import Foundation
@preconcurrency import Metal
import Observation

/// The renderer hands us the immutable source texture, not a placement or a reusable Kitty ID.
/// Keep it until readback finishes, then keep only the CPU pixels for the lifetime of the tab.
@MainActor @Observable
final class InlineImage {
  let origin: TerminalTab.ID
  let controls = ImageViewControls()
  private(set) var image: CGImage?
  private(set) var failed = false
  @ObservationIgnored private let readback: Task<CGImage?, Never>

  init(texture: any MTLTexture, origin: TerminalTab.ID) {
    self.origin = origin
    readback = Task.detached(priority: .userInitiated) {
      let width = texture.width
      let height = texture.height
      let stride = width * 4
      guard texture.pixelFormat == .rgba8Unorm_srgb,
        let space = CGColorSpace(name: CGColorSpace.sRGB),
        let pixels = malloc(stride * height)
      else { return nil }
      texture.getBytes(
        pixels, bytesPerRow: stride, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
      let bytes = Data(bytesNoCopy: pixels, count: stride * height, deallocator: .free)
      guard let provider = CGDataProvider(data: bytes as CFData) else { return nil }
      return CGImage(
        width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: stride,
        space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
        provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
  }

  func load() async {
    guard image == nil, !failed else { return }
    image = await readback.value
    failed = image == nil
  }
}
