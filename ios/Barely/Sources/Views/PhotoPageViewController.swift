import UIKit
import SwiftUI
import Photos

@MainActor
protocol MediaPageViewController: UIViewController {
    var item: CloudItem { get }
    var displayedImage: UIImage? { get }
    func currentImageFrame(in targetView: UIView) -> CGRect
}

@MainActor
final class PhotoPageViewController: UIViewController, MediaPageViewController, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    let item: CloudItem
    private let callbacks: ViewerPageCallbacks

    private let scrollView = ZoomScrollView(frame: .zero)
    private let spinner: UIActivityIndicatorView = {
        let s = UIActivityIndicatorView(style: .medium)
        s.color = UIColor(red: 0.478, green: 0.894, blue: 1.0, alpha: 1.0)
        s.hidesWhenStopped = true
        return s
    }()
    private var dismissPan: UIPanGestureRecognizer?
    private var swipeUpRecognizer: UISwipeGestureRecognizer?
    private var thumbTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private var hasFullImage = false

    var displayedImage: UIImage? { scrollView.imageView.image }

    func currentImageFrame(in targetView: UIView) -> CGRect {
        guard scrollView.imageView.bounds.width > 0, scrollView.imageView.bounds.height > 0 else {
            return scrollView.convert(scrollView.bounds, to: targetView)
        }
        return scrollView.imageView.convert(scrollView.imageView.bounds, to: targetView)
    }

    init(item: CloudItem, callbacks: ViewerPageCallbacks) {
        self.item = item
        self.callbacks = callbacks
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        scrollView.frame = view.bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.delegate = self
        scrollView.onZoomStateChanged = { [weak self] zoomed in
            self?.dismissPan?.isEnabled = !zoomed
            self?.swipeUpRecognizer?.isEnabled = !zoomed
        }
        view.addSubview(scrollView)

        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(singleTap)

        let swipeUp = UISwipeGestureRecognizer(target: self, action: #selector(handleSwipeUp))
        swipeUp.direction = .up
        scrollView.addGestureRecognizer(swipeUp)
        self.swipeUpRecognizer = swipeUp

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleDismissPan(_:)))
        pan.delegate = self
        scrollView.addGestureRecognizer(pan)
        self.dismissPan = pan

        if let orig = BlobCache.shared.memoryOriginalImage(for: item.viewerSHA) {
            hasFullImage = true
            scrollView.setImage(orig)
        } else if let thumb = BlobCache.shared.bestMemoryImage(for: item.displaySHA) {
            scrollView.setImage(thumb)
        } else {
            spinner.startAnimating()
            let displaySHA = item.displaySHA
            thumbTask = Task { [weak self] in
                guard let loadedThumb = await BlobCache.shared.loadThumbnail(
                    sha256: displaySHA,
                    bucket: .hi,
                    clientProvider: { FLDSMDFRClient() }
                ) else { return }
                guard let self, !self.hasFullImage, !Task.isCancelled else { return }
                self.spinner.stopAnimating()
                self.scrollView.setImage(loadedThumb)
            }
        }
        loadFullImageIfNeeded()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        loadFullImageIfNeeded()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        loadFullImageIfNeeded()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        thumbTask?.cancel()
        thumbTask = nil
        loadTask?.cancel()
        loadTask = nil
        spinner.stopAnimating()
        if scrollView.zoomScale > 1.01 {
            scrollView.fitImageToBounds()
        }
        if hasFullImage {
            hasFullImage = false
            scrollView.setImage(BlobCache.shared.bestMemoryImage(for: item.displaySHA))
        }
    }

    private func loadFullImageIfNeeded() {
        guard !hasFullImage, loadTask == nil else { return }
        if let orig = BlobCache.shared.memoryOriginalImage(for: item.viewerSHA) {
            hasFullImage = true
            thumbTask?.cancel()
            spinner.stopAnimating()
            scrollView.setImage(orig)
            return
        }
        let sha = item.viewerSHA
        let client = callbacks.makeClient()
        loadTask = Task { [weak self] in
            defer { self?.loadTask = nil }
            do {
                let (_, img) = try await BlobCache.shared.fetchImage(sha256: sha, client: client)
                guard let self, !Task.isCancelled else { return }
                self.hasFullImage = true
                self.thumbTask?.cancel()
                self.spinner.stopAnimating()
                self.scrollView.setImage(img)
            } catch {
                self?.spinner.stopAnimating()
            }
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        self.scrollView.imageView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        self.scrollView.centerImageView()
        let zoomed = scrollView.zoomScale > 1.01
        if scrollView.panGestureRecognizer.isEnabled != zoomed {
            scrollView.panGestureRecognizer.isEnabled = zoomed
            dismissPan?.isEnabled = !zoomed
            swipeUpRecognizer?.isEnabled = !zoomed
        }
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        let zoomed = scale > 1.01
        scrollView.panGestureRecognizer.isEnabled = zoomed
        dismissPan?.isEnabled = !zoomed
        swipeUpRecognizer?.isEnabled = !zoomed
    }

    @objc private func handleSingleTap() {
        if !hasFullImage && loadTask == nil {
            if scrollView.imageView.image == nil {
                spinner.startAnimating()
            }
            loadFullImageIfNeeded()
        }
        callbacks.onSingleTap()
    }

    @objc private func handleSwipeUp() {
        guard scrollView.zoomScale <= 1.01 else { return }
        callbacks.onSwipeUpInfo()
    }

    @objc private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
        if scrollView.zoomScale > 1.01 {
            scrollView.setZoomScale(1.0, animated: true)
        } else {
            let raw = recognizer.location(in: scrollView.imageView)
            let bounds = scrollView.imageView.bounds
            let pt = CGPoint(
                x: min(max(raw.x, 0), bounds.width),
                y: min(max(raw.y, 0), bounds.height)
            )
            let targetScale: CGFloat = 2.6
            let w = scrollView.bounds.width / targetScale
            let h = scrollView.bounds.height / targetScale
            let rect = CGRect(x: pt.x - w / 2, y: pt.y - h / 2, width: w, height: h)
            scrollView.zoom(to: rect, animated: true)
        }
    }

    @objc private func handleDismissPan(_ r: UIPanGestureRecognizer) {
        guard scrollView.zoomScale <= 1.01 else { return }
        let translation = r.translation(in: view)
        let velocity = r.velocity(in: view)

        switch r.state {
        case .began:
            callbacks.onDismissDragBegan(item.id)

        case .changed:
            let dy = max(0, translation.y)
            let progress = min(1.0, dy / 260.0)
            let scale = 1.0 - progress * 0.34
            scrollView.transform = CGAffineTransform(translationX: translation.x * 0.85, y: dy)
                .scaledBy(x: scale, y: scale)
            callbacks.onDismissDragProgress(progress)

        case .ended, .cancelled:
            let shouldDismiss = r.state == .ended && (translation.y > 75 || velocity.y > 480)
            if shouldDismiss {
                callbacks.onRequestHeroDismiss(self, velocity.y)
            } else {
                UIView.animate(withDuration: 0.26, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0.4) {
                    self.scrollView.transform = .identity
                }
                callbacks.onDismissDragCancelled()
            }

        default:
            break
        }
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === dismissPan, let pan = gestureRecognizer as? UIPanGestureRecognizer else {
            return true
        }
        guard scrollView.zoomScale <= 1.01 else { return false }
        let vel = pan.velocity(in: view)
        return vel.y > 20 && abs(vel.y) > abs(vel.x) * 1.25
    }
}
