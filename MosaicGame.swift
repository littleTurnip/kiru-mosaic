import Combine
import SwiftUI
import UIKit

@MainActor
final class MosaicGame: ObservableObject {
  @Published private(set) var sourceImage: UIImage?
  @Published private(set) var currentFrame: UIImage?
  @Published private(set) var stage = 0
  @Published private(set) var stageCount = 1
  @Published private(set) var gridColumns = 1
  @Published private(set) var gridRows = 1
  @Published private(set) var isActive = false
  private var stages: [(Int, Int)] = [(1, 1)]

  func start(with image: UIImage) -> UIImage? {
    sourceImage = image
    // Split rows first, then columns: 1x1, 1x2, 2x2, 2x4, ...
    stages = [(1, 1)]
    var columns = 1
    var rows = 1
    while rows < 128 {
      rows *= 2
      stages.append((columns, rows))
      if columns < 128 {
        columns *= 2
        stages.append((columns, rows))
      }
    }
    stageCount = stages.count
    stage = 0
    isActive = true
    return renderStage(0)
  }

  func revealNext() -> UIImage? {
    guard isActive, stage < stages.count - 1 else { return nil }
    stage += 1
    return renderStage(stage)
  }

  func pause() { isActive = false }

  func stop() {
    isActive = false
    sourceImage = nil
    currentFrame = nil
    stage = 0
  }

  private func renderStage(_ index: Int) -> UIImage? {
    guard let sourceImage, stages.indices.contains(index) else { return nil }
    let (columns, rows) = stages[index]
    gridColumns = columns
    gridRows = rows
    let gridSize = CGSize(width: columns, height: rows)
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let tiny = UIGraphicsImageRenderer(size: gridSize, format: format).image { _ in
      sourceImage.draw(in: CGRect(origin: .zero, size: gridSize))
    }
    // Keep only the small RGB grid; Core Animation handles display enlargement.
    currentFrame = tiny
    return tiny
  }
}

@MainActor
final class AnswerDraft: ObservableObject {
  @Published var text = ""
}

struct AnimatedMosaicView: UIViewRepresentable {
  let image: UIImage
  let stage: Int
  let busy: Bool

  func makeUIView(context: Context) -> MosaicAnimationSurface {
    MosaicAnimationSurface()
  }

  func updateUIView(_ view: MosaicAnimationSurface, context: Context) {
    view.update(image: image, stage: stage, busy: busy)
  }
}

/// A single rasterized soap surface keeps the 128 × 128 stages inexpensive;
/// Core Animation only moves the reveal mask and the blade during each cut.
final class MosaicAnimationSurface: UIView {
  private let picture = CALayer()
  private let underlay = CALayer()
  private let revealMask = CAShapeLayer()
  private let blade = CAGradientLayer()
  private let bladeEdge = CALayer()
  private var stage = -1
  private var currentImage: UIImage?
  private var renderedSize = CGSize.zero
  private var cutGeneration = 0

  override init(frame: CGRect) {
    super.init(frame: frame)
    layer.masksToBounds = true
    layer.addSublayer(underlay)
    layer.addSublayer(picture)
    revealMask.fillColor = UIColor.black.cgColor
    blade.colors = [
      UIColor(white: 0.96, alpha: 0.96).cgColor,
      UIColor(white: 0.72, alpha: 0.87).cgColor,
      UIColor(white: 0.51, alpha: 0.92).cgColor,
      UIColor(white: 0.82, alpha: 0.94).cgColor,
    ]
    blade.locations = [0, 0.08, 0.82, 1]
    blade.shadowColor = UIColor.black.cgColor
    blade.shadowOpacity = 0.28
    blade.shadowRadius = 8
    blade.shadowOffset = CGSize(width: 0, height: 7)
    bladeEdge.backgroundColor = UIColor.white.withAlphaComponent(0.9).cgColor
    blade.addSublayer(bladeEdge)
    blade.isHidden = true
    layer.addSublayer(blade)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard renderedSize != bounds.size, bounds.width > 1, bounds.height > 1 else { return }
    cancelCut()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    underlay.frame = bounds
    picture.frame = bounds
    if let currentImage { picture.contents = renderSoap(currentImage)?.cgImage }
    renderedSize = bounds.size
    CATransaction.commit()
  }

  func update(image: UIImage, stage: Int, busy: Bool) {
    guard self.stage != stage || currentImage !== image else { return }
    let shouldAnimate = currentImage != nil && self.stage != stage
      && !UIAccessibility.isReduceMotionEnabled && bounds.width > 1 && bounds.height > 1
    let previous = picture.contents
    cancelCut()
    currentImage = image
    self.stage = stage
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    picture.frame = bounds
    underlay.frame = bounds
    underlay.contents = previous
    underlay.isHidden = !shouldAnimate
    picture.contents = renderSoap(image)?.cgImage
    renderedSize = bounds.size
    CATransaction.commit()
    if shouldAnimate { animateCut(stage: stage) }
  }

  private func cancelCut() {
    cutGeneration += 1
    blade.removeAllAnimations()
    revealMask.removeAllAnimations()
    picture.mask = nil
    underlay.isHidden = true
    blade.isHidden = true
  }

  private func animateCut(stage: Int) {
    let generation = cutGeneration
    // The game's first subdivision is 1 × 2; the next is 2 × 2.
    let horizontal = !stage.isMultiple(of: 2)
    let duration = 1.15
    let extent = horizontal ? bounds.height : bounds.width
    let thickness = min(70, max(24, extent * 0.13))
    let empty = horizontal
      ? CGRect(x: 0, y: 0, width: bounds.width, height: 0)
      : CGRect(x: 0, y: 0, width: 0, height: bounds.height)
    let timing = CAMediaTimingFunction(controlPoints: 0.32, 0.05, 0.55, 1)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    revealMask.frame = bounds
    revealMask.path = UIBezierPath(rect: bounds).cgPath
    picture.mask = revealMask
    blade.isHidden = false
    blade.startPoint = .zero
    blade.endPoint = horizontal ? CGPoint(x: 0, y: 1) : CGPoint(x: 1, y: 0)
    blade.frame = horizontal
      ? CGRect(x: -12, y: bounds.height, width: bounds.width + 24, height: thickness)
      : CGRect(x: bounds.width, y: -12, width: thickness, height: bounds.height + 24)
    bladeEdge.frame = horizontal
      ? CGRect(x: 0, y: 0, width: blade.bounds.width, height: 2)
      : CGRect(x: 0, y: 0, width: 2, height: blade.bounds.height)
    CATransaction.commit()
    let reveal = CABasicAnimation(keyPath: "path")
    reveal.fromValue = UIBezierPath(rect: empty).cgPath
    reveal.toValue = UIBezierPath(rect: bounds).cgPath
    reveal.duration = duration
    reveal.timingFunction = timing
    let travel = CABasicAnimation(keyPath: horizontal ? "position.y" : "position.x")
    travel.fromValue = thickness / 2
    travel.toValue = extent + thickness / 2
    travel.duration = duration
    travel.timingFunction = timing
    revealMask.add(reveal, forKey: "cutReveal")
    blade.add(travel, forKey: "bladeTravel")
    DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
      guard let self, self.cutGeneration == generation else { return }
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      self.picture.mask = nil
      self.underlay.isHidden = true
      self.blade.isHidden = true
      CATransaction.commit()
    }
  }

  private func renderSoap(_ image: UIImage) -> UIImage? {
    guard bounds.width > 1, bounds.height > 1, let source = image.cgImage else { return image }
    // Full-resolution originals replace the final grid without soap shading.
    guard source.width <= 128, source.height <= 128 else { return image }
    let columns = source.width
    let rows = source.height
    var rgba = [UInt8](repeating: 0, count: columns * rows * 4)
    let read = rgba.withUnsafeMutableBytes { bytes -> Bool in
      guard let context = CGContext(data: bytes.baseAddress, width: columns, height: rows,
        bitsPerComponent: 8, bytesPerRow: columns * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
      context.draw(source, in: CGRect(x: 0, y: 0, width: columns, height: rows))
      return true
    }
    guard read else { return image }
    let format = UIGraphicsImageRendererFormat()
    format.scale = min(traitCollection.displayScale, 2)
    return UIGraphicsImageRenderer(size: bounds.size, format: format).image { renderer in
      let context = renderer.cgContext
      UIColor(white: 0.16, alpha: 1).setFill()
      context.fill(bounds)
      let width = bounds.width / CGFloat(columns)
      let height = bounds.height / CGFloat(rows)
      let shortest = min(width, height)
      let gap = min(2.5, shortest * 0.055)
      let depth = min(9, height * 0.12)
      let radius = min(14, shortest * 0.19)
      for row in 0..<rows {
        for column in 0..<columns {
          let index = (row * columns + column) * 4
          let red = CGFloat(rgba[index]) / 255
          let green = CGFloat(rgba[index + 1]) / 255
          let blue = CGFloat(rgba[index + 2]) / 255
          let rect = CGRect(x: CGFloat(column) * width + gap,
                            y: CGFloat(row) * height + gap,
                            width: max(0.5, width - gap * 2), height: max(0.5, height - gap * 2 - depth))
          let side = UIBezierPath(roundedRect: rect.offsetBy(dx: 0, dy: depth), cornerRadius: radius)
          UIColor(red: red * 0.68, green: green * 0.68, blue: blue * 0.68, alpha: 1).setFill()
          side.fill()
          let face = UIBezierPath(roundedRect: rect, cornerRadius: radius)
          UIColor(red: red, green: green, blue: blue, alpha: 1).setFill()
          face.fill()
          context.saveGState()
          face.addClip()
          if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [
            UIColor.white.withAlphaComponent(0.42).cgColor,
            UIColor.white.withAlphaComponent(0.03).cgColor,
            UIColor.black.withAlphaComponent(0.16).cgColor,
          ] as CFArray, locations: [0, 0.38, 1]) {
            context.drawLinearGradient(gradient, start: rect.origin,
              end: CGPoint(x: rect.maxX, y: rect.maxY), options: [])
          }
          context.restoreGState()
          UIColor.white.withAlphaComponent(0.22).setStroke()
          face.lineWidth = min(1, shortest * 0.04)
          face.stroke()
          if shortest > 12 {
            let shine = UIBezierPath(roundedRect: CGRect(x: rect.minX + radius * 0.48,
              y: rect.minY + radius * 0.4, width: rect.width * 0.2,
              height: max(1, min(3, rect.height * 0.04))), cornerRadius: 2)
            UIColor.white.withAlphaComponent(0.65).setFill()
            shine.fill()
          }
        }
      }
    }
  }
}
