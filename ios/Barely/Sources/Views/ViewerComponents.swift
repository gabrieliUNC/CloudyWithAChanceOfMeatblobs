import UIKit
import AVFoundation
import SwiftUI

@MainActor
struct ViewerPageCallbacks {
    let makeClient: () -> FLDSMDFRClient
    let onSingleTap: () -> Void
    let onSwipeUpInfo: () -> Void
    let onDismissDragBegan: (String) -> Void
    let onDismissDragProgress: (CGFloat) -> Void
    let onDismissDragCancelled: () -> Void
    let onRequestHeroDismiss: (any MediaPageViewController, CGFloat) -> Void
}

final class ZoomScrollView: UIScrollView {
    let imageView: UIImageView = {
        let iv = UIImageView()
        iv.contentMode = .scaleAspectFit
        iv.isUserInteractionEnabled = true
        return iv
    }()

    var onZoomStateChanged: ((Bool) -> Void)?
    private var lastBoundsSize: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        bouncesZoom = true
        decelerationRate = .fast
        minimumZoomScale = 1.0
        maximumZoomScale = 6.0
        contentInsetAdjustmentBehavior = .never
        addSubview(imageView)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != lastBoundsSize && bounds.size != .zero {
            lastBoundsSize = bounds.size
            fitImageToBounds()
        }
    }

    func setImage(_ image: UIImage?) {
        let hadImage = (imageView.image != nil)
        let prevAspect = imageView.image.map { $0.size.width / max($0.size.height, 1) }
        imageView.image = image
        let newAspect = image.map { $0.size.width / max($0.size.height, 1) }

        let aspectChanged: Bool
        if let prevAspect, let newAspect {
            aspectChanged = abs(prevAspect - newAspect) > 0.02
        } else {
            aspectChanged = true
        }
        if !hadImage || (zoomScale <= 1.01 && aspectChanged) {
            fitImageToBounds()
        }
    }

    func fitImageToBounds() {
        guard bounds.width > 0, bounds.height > 0,
              let img = imageView.image, img.size.width > 0, img.size.height > 0 else {
            return
        }
        let scale = min(bounds.width / img.size.width, bounds.height / img.size.height)
        let fitted = CGSize(width: img.size.width * scale, height: img.size.height * scale)
        zoomScale = 1.0
        imageView.frame = CGRect(origin: .zero, size: fitted)
        contentSize = fitted
        panGestureRecognizer.isEnabled = false
        centerImageView()
        contentOffset = CGPoint(x: -contentInset.left, y: -contentInset.top)
        onZoomStateChanged?(false)
    }

    func centerImageView() {
        let xInset = max((bounds.width - contentSize.width) * 0.5, 0)
        let yInset = max((bounds.height - contentSize.height) * 0.5, 0)
        let target = UIEdgeInsets(top: yInset, left: xInset, bottom: yInset, right: xInset)
        if contentInset != target {
            contentInset = target
        }
    }
}

final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}
