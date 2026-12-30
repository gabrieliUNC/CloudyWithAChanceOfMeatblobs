import UIKit
import AVFoundation
import SwiftUI

@MainActor
final class VideoPageViewController: UIViewController, MediaPageViewController, UIGestureRecognizerDelegate {
    let item: CloudItem
    private let callbacks: ViewerPageCallbacks

    private let mediaContainer = UIView()
    private let posterView: UIImageView = {
        let iv = UIImageView()
        iv.contentMode = .scaleAspectFit
        iv.clipsToBounds = true
        return iv
    }()
    private let playerHost = PlayerLayerView()
    private let spinner: UIActivityIndicatorView = {
        let s = UIActivityIndicatorView(style: .medium)
        s.color = UIColor(red: 0.478, green: 0.894, blue: 1.0, alpha: 1.0)
        s.hidesWhenStopped = true
        return s
    }()

    private let controlsBar = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
    private let playPauseButton = UIButton(type: .system)
    private let elapsedLabel = UILabel()
    private let bufferProgressView: UIProgressView = {
        let p = UIProgressView(progressViewStyle: .default)
        p.progressTintColor = UIColor.white.withAlphaComponent(0.36)
        p.trackTintColor = UIColor.white.withAlphaComponent(0.16)
        p.progress = 0
        p.isUserInteractionEnabled = false
        p.layer.cornerRadius = 1.5
        p.clipsToBounds = true
        return p
    }()
    private let scrubber = UISlider()
    private let remainingLabel = UILabel()
    private let muteButton = UIButton(type: .system)
    private let errorLabel: UILabel = {
        let l = UILabel()
        l.font = .systemFont(ofSize: 13, weight: .medium)
        l.textColor = .white.withAlphaComponent(0.85)
        l.textAlignment = .center
        l.numberOfLines = 2
        l.isHidden = true
        return l
    }()

    private var dismissPan: UIPanGestureRecognizer?
    private var swipeUpRecognizer: UISwipeGestureRecognizer?
    private var singleTapRecognizer: UITapGestureRecognizer?

    private var player: AVPlayer?
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var itemStatusObservation: NSKeyValueObservation?
    private var readyForDisplayObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var resignObserver: NSObjectProtocol?
    private var resolveTask: Task<Void, Never>?
    private var thumbTask: Task<Void, Never>?
    private var deferredCacheTask: Task<Void, Never>?
    private var snapshotTask: Task<Void, Never>?

    private var isVisibleOnScreen = false
    private var isMuted = true
    private var userPaused = false
    private var isScrubbing = false
    private var wasPlayingBeforeScrub = false
    private var isSeekInFlight = false
    private var pendingSeekSeconds: Double?
    private var lastRequestedSeekSeconds: Double = -1
    private var durationSeconds: Double = 0
    private var controlsHidden = false
    private var isPlayingLocalFile = false
    private var currentLocalURL: URL?
    private var pendingLocalUpgradeURL: URL?
    private var activeRemoteOrder: DownloadOrder?
    private var dismissSnapshotImage: UIImage?
    private var openStartedAt: Date = Date()
    private var loggedFirstFrame = false
    private var hasAutoRetriedRemote = false

    var displayedImage: UIImage? {
        dismissSnapshotImage ?? posterView.image
    }

    func currentImageFrame(in targetView: UIView) -> CGRect {
        let videoRect = playerHost.playerLayer.videoRect
        if videoRect.width > 1, videoRect.height > 1 {
            return playerHost.convert(videoRect, to: targetView)
        }
        if let img = posterView.image, img.size.width > 0, img.size.height > 0 {
            let bounds = mediaContainer.bounds
            let scale = min(bounds.width / img.size.width, bounds.height / img.size.height)
            let fitted = CGSize(width: img.size.width * scale, height: img.size.height * scale)
            let local = CGRect(
                x: (bounds.width - fitted.width) * 0.5,
                y: (bounds.height - fitted.height) * 0.5,
                width: fitted.width,
                height: fitted.height
            )
            return mediaContainer.convert(local, to: targetView)
        }
        return mediaContainer.convert(mediaContainer.bounds, to: targetView)
    }

    init(item: CloudItem, callbacks: ViewerPageCallbacks) {
        self.item = item
        self.callbacks = callbacks
        super.init(nibName: nil, bundle: nil)

        if let dur = item.parsedMetadata?.duration, dur > 0 {
            self.durationSeconds = dur
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        mediaContainer.frame = view.bounds
        mediaContainer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        mediaContainer.backgroundColor = .clear
        view.addSubview(mediaContainer)

        posterView.frame = mediaContainer.bounds
        posterView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        mediaContainer.addSubview(posterView)

        playerHost.frame = mediaContainer.bounds
        playerHost.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        playerHost.playerLayer.videoGravity = .resizeAspect
        playerHost.backgroundColor = .clear
        mediaContainer.addSubview(playerHost)

        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])

        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(errorLabel)
        NSLayoutConstraint.activate([
            errorLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            errorLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            errorLabel.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
            errorLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24),
        ])

        setupControlsBar()
        setupGestures()
        loadPosterThumbnail()
        preparePlayerIfNeeded()

        resignObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.player?.pause()
                self?.updatePlayPauseIcon()
            }
        }
    }

    func ensurePlaybackStartedIfActive() {
        isVisibleOnScreen = true
        preparePlayerIfNeeded()
        if let player, !userPaused, player.rate < 0.01 {
            applyAudioSession(muted: isMuted)
            player.play()
            updatePlayPauseIcon()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        ensurePlaybackStartedIfActive()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        isVisibleOnScreen = false
        player?.pause()
        deferredCacheTask?.cancel()
        deferredCacheTask = nil
        updatePlayPauseIcon()
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        if parent == nil {
            tearDownPlayer()
        }
    }

    private func setupControlsBar() {
        controlsBar.translatesAutoresizingMaskIntoConstraints = false
        controlsBar.layer.cornerRadius = 22
        controlsBar.clipsToBounds = true
        controlsBar.layer.borderWidth = 0.8
        controlsBar.layer.borderColor = UIColor.white.withAlphaComponent(0.18).cgColor
        view.addSubview(controlsBar)

        playPauseButton.tintColor = .white
        playPauseButton.translatesAutoresizingMaskIntoConstraints = false
        playPauseButton.addTarget(self, action: #selector(handlePlayPauseTap), for: .touchUpInside)
        updatePlayPauseIcon()

        elapsedLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        elapsedLabel.textColor = .white.withAlphaComponent(0.9)
        elapsedLabel.text = "0:00"
        elapsedLabel.translatesAutoresizingMaskIntoConstraints = false

        scrubber.minimumValue = 0
        scrubber.maximumValue = Float(max(durationSeconds, 0.1))
        scrubber.value = 0
        scrubber.isContinuous = true
        scrubber.minimumTrackTintColor = UIColor(red: 0.478, green: 0.894, blue: 1.0, alpha: 1.0)
        scrubber.maximumTrackTintColor = .clear
        let thumbConfig = UIImage.SymbolConfiguration(pointSize: 12, weight: .bold)
        scrubber.setThumbImage(UIImage(systemName: "circle.fill", withConfiguration: thumbConfig)?.withTintColor(.white, renderingMode: .alwaysOriginal), for: .normal)
        scrubber.translatesAutoresizingMaskIntoConstraints = false
        scrubber.addTarget(self, action: #selector(handleScrubBegan), for: .touchDown)
        scrubber.addTarget(self, action: #selector(handleScrubChanged), for: .valueChanged)
        scrubber.addTarget(self, action: #selector(handleScrubEnded), for: [.touchUpInside, .touchUpOutside, .touchCancel])

        bufferProgressView.translatesAutoresizingMaskIntoConstraints = false

        remainingLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        remainingLabel.textColor = .white.withAlphaComponent(0.75)
        remainingLabel.text = CloudItem.formatDuration(durationSeconds)
        remainingLabel.translatesAutoresizingMaskIntoConstraints = false

        muteButton.tintColor = .white
        muteButton.translatesAutoresizingMaskIntoConstraints = false
        muteButton.addTarget(self, action: #selector(handleMuteTap), for: .touchUpInside)
        updateMuteIcon()

        let content = controlsBar.contentView
        content.addSubview(playPauseButton)
        content.addSubview(elapsedLabel)
        content.addSubview(bufferProgressView)
        content.addSubview(scrubber)
        content.addSubview(remainingLabel)
        content.addSubview(muteButton)

        NSLayoutConstraint.activate([
            controlsBar.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 14),
            controlsBar.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -14),
            controlsBar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -14),
            controlsBar.heightAnchor.constraint(equalToConstant: 46),

            playPauseButton.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 8),
            playPauseButton.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            playPauseButton.widthAnchor.constraint(equalToConstant: 34),
            playPauseButton.heightAnchor.constraint(equalToConstant: 34),

            elapsedLabel.leadingAnchor.constraint(equalTo: playPauseButton.trailingAnchor, constant: 4),
            elapsedLabel.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            elapsedLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 32),

            scrubber.leadingAnchor.constraint(equalTo: elapsedLabel.trailingAnchor, constant: 8),
            scrubber.centerYAnchor.constraint(equalTo: content.centerYAnchor),

            bufferProgressView.leadingAnchor.constraint(equalTo: scrubber.leadingAnchor, constant: 2),
            bufferProgressView.trailingAnchor.constraint(equalTo: scrubber.trailingAnchor, constant: -2),
            bufferProgressView.centerYAnchor.constraint(equalTo: scrubber.centerYAnchor),
            bufferProgressView.heightAnchor.constraint(equalToConstant: 3),

            remainingLabel.leadingAnchor.constraint(equalTo: scrubber.trailingAnchor, constant: 8),
            remainingLabel.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            remainingLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 32),

            muteButton.leadingAnchor.constraint(equalTo: remainingLabel.trailingAnchor, constant: 4),
            muteButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -8),
            muteButton.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            muteButton.widthAnchor.constraint(equalToConstant: 34),
            muteButton.heightAnchor.constraint(equalToConstant: 34),
        ])
    }

    private func setupGestures() {
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.delegate = self
        view.addGestureRecognizer(singleTap)
        self.singleTapRecognizer = singleTap

        let swipeUp = UISwipeGestureRecognizer(target: self, action: #selector(handleSwipeUp))
        swipeUp.direction = .up
        swipeUp.delegate = self
        view.addGestureRecognizer(swipeUp)
        self.swipeUpRecognizer = swipeUp

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleDismissPan(_:)))
        pan.delegate = self
        view.addGestureRecognizer(pan)
        self.dismissPan = pan
    }

    private func loadPosterThumbnail() {
        if let thumb = BlobCache.shared.bestMemoryImage(for: item.displaySHA) {
            posterView.image = thumb
            return
        }
        let displaySHA = item.displaySHA
        thumbTask = Task { [weak self] in
            guard let img = await BlobCache.shared.loadThumbnail(
                sha256: displaySHA,
                bucket: .hi,
                clientProvider: { FLDSMDFRClient() }
            ) else { return }
            guard let self, !Task.isCancelled else { return }
            self.posterView.image = img
        }
    }

    private func preparePlayerIfNeeded(forceOrderUp: Bool = false) {
        guard player == nil, resolveTask == nil else { return }
        errorLabel.isHidden = true
        openStartedAt = Date()
        loggedFirstFrame = false

        if let local = BlobCache.shared.cachedVideoFileURL(sha256: item.blobSHA256, ext: item.fileExtension) {
            installPlayer(source: .localFile(local), mimeType: item.mimeType)
            return
        }

        spinner.startAnimating()

        let sha = item.blobSHA256
        let ext = item.fileExtension
        let size = item.sizeBytes
        let mime = item.mimeType
        let client = callbacks.makeClient()

        resolveTask = Task { [weak self] in
            defer { self?.resolveTask = nil }
            do {
                let source = try await BlobCache.shared.resolveVideoPlayback(
                    sha256: sha,
                    ext: ext,
                    sizeBytes: size,
                    forceOrderUp: forceOrderUp,
                    client: client
                )
                guard let self, !Task.isCancelled else { return }
                self.installPlayer(source: source, mimeType: mime)
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.spinner.stopAnimating()
                self.errorLabel.text = "Unable to load video.\nTap to retry."
                self.errorLabel.isHidden = false
            }
        }
    }

    private func installPlayer(source: BlobCache.VideoPlaybackSource, mimeType: String) {
        let asset: AVURLAsset
        switch source {
        case .localFile(let url):
            isPlayingLocalFile = true
            currentLocalURL = url
            activeRemoteOrder = nil
            asset = AVURLAsset(url: url)
        case .remoteStream(let order):
            isPlayingLocalFile = false
            currentLocalURL = nil
            activeRemoteOrder = order
            guard let url = URL(string: order.downloadURL) else {
                spinner.stopAnimating()
                return
            }
            var options: [String: Any] = [:]
            if let headers = order.headers, !headers.isEmpty {
                options["AVURLAssetHTTPHeaderFieldsKey"] = headers
            }
            let effectiveMime: String
            if !mimeType.isEmpty && mimeType != "application/octet-stream" {
                effectiveMime = mimeType
            } else {
                switch item.fileExtension.lowercased() {
                case "mp4": effectiveMime = "video/mp4"
                case "m4v": effectiveMime = "video/x-m4v"
                default: effectiveMime = "video/quicktime"
                }
            }
            options[AVURLAssetOverrideMIMETypeKey] = effectiveMime
            asset = AVURLAsset(url: url, options: options)
        }

        let playerItem = AVPlayerItem(asset: asset)
        playerItem.preferredForwardBufferDuration = isPlayingLocalFile ? 0 : 2.5
        bufferProgressView.progress = isPlayingLocalFile ? 1.0 : 0.0

        let avPlayer = AVPlayer(playerItem: playerItem)
        avPlayer.isMuted = isMuted
        avPlayer.automaticallyWaitsToMinimizeStalling = true
        self.player = avPlayer
        playerHost.playerLayer.player = avPlayer

        readyForDisplayObservation = playerHost.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            let ready = layer.isReadyForDisplay
            Task { @MainActor [weak self] in
                guard let self, ready else { return }
                self.posterView.isHidden = true
                if !self.isPlayingLocalFile, let current = self.player?.currentItem, current.preferredForwardBufferDuration < 10 {
                    current.preferredForwardBufferDuration = 10
                }
                if !self.loggedFirstFrame {
                    self.loggedFirstFrame = true
                    let ms = Int(Date().timeIntervalSince(self.openStartedAt) * 1000)
                    let mode = self.isPlayingLocalFile ? "local" : "remote"
                    print(String(format: "[Barely Video Play] %@ — firstFrame in %dms (%.1f MB)", mode, ms, Double(self.item.sizeBytes) / 1e6))
                }
                self.scheduleDeferredCacheIfEligible()
            }
        }

        statusObservation = avPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch p.timeControlStatus {
                case .playing:
                    self.spinner.stopAnimating()
                    if self.playerHost.playerLayer.isReadyForDisplay {
                        self.posterView.isHidden = true
                    }
                    self.scheduleDeferredCacheIfEligible()
                case .waitingToPlayAtSpecifiedRate:
                    if !self.isScrubbing {
                        self.spinner.startAnimating()
                    }
                case .paused:
                    self.spinner.stopAnimating()
                @unknown default:
                    break
                }
                self.updatePlayPauseIcon()
            }
        }

        attachItemObservers(to: playerItem)

        timeObserver = avPlayer.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.1, preferredTimescale: 600),
            queue: .main
        ) { [weak self] cmTime in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.updateBufferedProgress()
                guard !self.isScrubbing else { return }
                let sec = cmTime.seconds
                guard sec.isFinite && sec >= 0 else { return }
                if self.durationSeconds > 0 {
                    self.scrubber.value = Float(min(sec, self.durationSeconds))
                }
                self.elapsedLabel.text = CloudItem.formatDuration(sec)
            }
        }

        if isVisibleOnScreen && !userPaused {
            applyAudioSession(muted: isMuted)
            avPlayer.play()
        }
        updatePlayPauseIcon()
    }

    private func attachItemObservers(to playerItem: AVPlayerItem) {
        itemStatusObservation?.invalidate()
        itemStatusObservation = playerItem.observe(\.status, options: [.new]) { [weak self] item, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if item.status == .readyToPlay {
                    let dur = item.duration.seconds
                    if dur.isFinite && dur > 0 {
                        self.durationSeconds = dur
                        self.scrubber.maximumValue = Float(dur)
                        self.remainingLabel.text = CloudItem.formatDuration(dur)
                    }
                } else if item.status == .failed {
                    if !self.isPlayingLocalFile && !self.hasAutoRetriedRemote {
                        self.hasAutoRetriedRemote = true
                        self.retryWithFreshOrder()
                        return
                    }
                    self.spinner.stopAnimating()
                    self.errorLabel.text = "Playback failed.\nTap to retry."
                    self.errorLabel.isHidden = false
                }
            }
        }

        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let player = self.player else { return }
                let shouldResume = self.isVisibleOnScreen && !self.userPaused
                if self.upgradeToLocalFileIfReady(seekTo: .zero, autoPlay: shouldResume) {
                    return
                }
                player.seek(to: .zero) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.isVisibleOnScreen, !self.userPaused else { return }
                        self.player?.play()
                    }
                }
            }
        }
    }

    private func updateBufferedProgress() {
        if isPlayingLocalFile || pendingLocalUpgradeURL != nil {
            if bufferProgressView.progress < 1.0 {
                bufferProgressView.setProgress(1.0, animated: false)
            }
            return
        }
        guard durationSeconds > 0,
              let ranges = player?.currentItem?.loadedTimeRanges,
              !ranges.isEmpty else { return }
        var maxEnd: Double = 0
        for value in ranges {
            let r = value.timeRangeValue
            let end = (r.start + r.duration).seconds
            if end.isFinite && end > maxEnd {
                maxEnd = end
            }
        }
        let frac = Float(min(1.0, max(0.0, maxEnd / durationSeconds)))
        if abs(frac - bufferProgressView.progress) > 0.01 {
            bufferProgressView.setProgress(frac, animated: false)
        }
    }

    private func scheduleDeferredCacheIfEligible() {
        guard !isPlayingLocalFile,
              pendingLocalUpgradeURL == nil,
              deferredCacheTask == nil,
              isVisibleOnScreen,
              let order = activeRemoteOrder,
              item.sizeBytes > 0,
              item.sizeBytes <= BlobCache.backgroundCacheVideoLimit else { return }

        let sha = item.blobSHA256
        let ext = item.fileExtension
        let size = item.sizeBytes
        let client = callbacks.makeClient()

        deferredCacheTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled else { return }
            let cachedURL = await BlobCache.shared.cacheVideoDeferred(
                sha256: sha,
                ext: ext,
                sizeBytes: size,
                order: order,
                client: client
            )
            guard let self, !Task.isCancelled, let cachedURL else { return }
            self.pendingLocalUpgradeURL = cachedURL
        }
    }

    @discardableResult
    private func upgradeToLocalFileIfReady(seekTo target: CMTime, autoPlay: Bool) -> Bool {
        guard !isPlayingLocalFile, let localURL = pendingLocalUpgradeURL, let player else {
            return false
        }
        pendingLocalUpgradeURL = nil
        isPlayingLocalFile = true
        currentLocalURL = localURL
        activeRemoteOrder = nil

        let localItem = AVPlayerItem(asset: AVURLAsset(url: localURL))
        localItem.preferredForwardBufferDuration = 0
        attachItemObservers(to: localItem)
        player.replaceCurrentItem(with: localItem)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if autoPlay && self.isVisibleOnScreen && !self.userPaused {
                    self.player?.play()
                }
                self.updatePlayPauseIcon()
            }
        }
        return true
    }

    private func retryWithFreshOrder() {
        let sha = item.blobSHA256
        tearDownPlayer()
        posterView.isHidden = false
        errorLabel.isHidden = true
        Task { [weak self] in
            await BlobCache.shared.invalidateVideoOrder(sha256: sha)
            guard let self else { return }
            self.preparePlayerIfNeeded(forceOrderUp: true)
        }
    }

    private func capturePausedFrameIfLocal() {
        snapshotTask?.cancel()
        dismissSnapshotImage = nil
        guard let localURL = currentLocalURL ?? pendingLocalUpgradeURL,
              let currentTime = player?.currentTime(),
              currentTime.isNumeric else { return }

        snapshotTask = Task { [weak self] in
            let asset = AVURLAsset(url: localURL)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 1080, height: 1080)
            gen.requestedTimeToleranceBefore = CMTime(seconds: 0.2, preferredTimescale: 600)
            gen.requestedTimeToleranceAfter = CMTime(seconds: 0.2, preferredTimescale: 600)
            guard let (cg, _) = try? await gen.image(at: currentTime), !Task.isCancelled else { return }
            self?.dismissSnapshotImage = UIImage(cgImage: cg)
        }
    }

    private func tearDownPlayer() {
        resolveTask?.cancel()
        resolveTask = nil
        thumbTask?.cancel()
        thumbTask = nil
        deferredCacheTask?.cancel()
        deferredCacheTask = nil
        snapshotTask?.cancel()
        snapshotTask = nil
        if let obs = timeObserver, let player {
            player.removeTimeObserver(obs)
        }
        timeObserver = nil
        statusObservation?.invalidate()
        statusObservation = nil
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        readyForDisplayObservation?.invalidate()
        readyForDisplayObservation = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        playerHost.playerLayer.player = nil
        player = nil
    }

    private func applyAudioSession(muted: Bool) {
        let session = AVAudioSession.sharedInstance()
        do {
            if muted {
                try session.setCategory(.ambient, options: .mixWithOthers)
            } else {
                try session.setCategory(.playback, mode: .moviePlayback)
            }
            try session.setActive(true)
        } catch {
            // Best-effort audio session configuration.
        }
    }

    private func updatePlayPauseIcon() {
        let playing = (player?.rate ?? 0) > 0.01 || player?.timeControlStatus == .waitingToPlayAtSpecifiedRate
        let name = playing ? "pause.fill" : "play.fill"
        let cfg = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        playPauseButton.setImage(UIImage(systemName: name, withConfiguration: cfg), for: .normal)
    }

    private func updateMuteIcon() {
        let name = isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill"
        let cfg = UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
        muteButton.setImage(UIImage(systemName: name, withConfiguration: cfg), for: .normal)
    }

    @objc private func handlePlayPauseTap() {
        guard let player else {
            preparePlayerIfNeeded()
            return
        }
        if player.rate > 0.01 {
            userPaused = true
            player.pause()
        } else {
            userPaused = false
            applyAudioSession(muted: isMuted)
            player.play()
        }
        updatePlayPauseIcon()
    }

    @objc private func handleMuteTap() {
        isMuted.toggle()
        applyAudioSession(muted: isMuted)
        player?.isMuted = isMuted
        updateMuteIcon()
    }

    @objc private func handleScrubBegan() {
        isScrubbing = true
        lastRequestedSeekSeconds = Double(scrubber.value)
        wasPlayingBeforeScrub = (player?.rate ?? 0) > 0.01
        player?.pause()
        let curCM = CMTime(seconds: Double(scrubber.value), preferredTimescale: 600)
        if upgradeToLocalFileIfReady(seekTo: curCM, autoPlay: false) {
            bufferProgressView.progress = 1.0
        } else if !isPlayingLocalFile {
            deferredCacheTask?.cancel()
            deferredCacheTask = nil
        }
        updatePlayPauseIcon()
    }

    @objc private func handleScrubChanged() {
        let sec = Double(scrubber.value)
        elapsedLabel.text = CloudItem.formatDuration(sec)
        let remoteMinDelta = min(0.35, max(0.12, durationSeconds * 0.015))
        if !isPlayingLocalFile && abs(sec - lastRequestedSeekSeconds) < remoteMinDelta {
            return
        }
        lastRequestedSeekSeconds = sec
        requestSmoothSeek(to: sec)
    }

    @objc private func handleScrubEnded() {
        let target = Double(scrubber.value)
        isScrubbing = false
        pendingSeekSeconds = nil
        isSeekInFlight = false
        lastRequestedSeekSeconds = target
        guard let player else { return }
        let cm = CMTime(seconds: target, preferredTimescale: 600)
        let shouldResume = wasPlayingBeforeScrub && !userPaused && isVisibleOnScreen
        if upgradeToLocalFileIfReady(seekTo: cm, autoPlay: shouldResume) {
            bufferProgressView.progress = 1.0
            return
        }
        if !isPlayingLocalFile {
            spinner.startAnimating()
        }
        let endTol = isPlayingLocalFile ? CMTime.zero : CMTime(seconds: 0.1, preferredTimescale: 600)
        player.seek(to: cm, toleranceBefore: endTol, toleranceAfter: endTol) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, finished, !self.isScrubbing else { return }
                self.spinner.stopAnimating()
                if self.wasPlayingBeforeScrub && !self.userPaused && self.isVisibleOnScreen {
                    self.player?.play()
                }
                self.scheduleDeferredCacheIfEligible()
                self.updatePlayPauseIcon()
            }
        }
    }

    private func requestSmoothSeek(to seconds: Double) {
        pendingSeekSeconds = seconds
        guard !isSeekInFlight, let player else { return }
        pumpPendingSeek(player: player)
    }

    private func pumpPendingSeek(player: AVPlayer) {
        guard isScrubbing, let target = pendingSeekSeconds else {
            isSeekInFlight = false
            return
        }
        pendingSeekSeconds = nil
        isSeekInFlight = true
        let cm = CMTime(seconds: target, preferredTimescale: 600)
        let remoteTolSec = min(1.5, max(0.6, durationSeconds * 0.01))
        let tol = isPlayingLocalFile
            ? CMTime(seconds: 0.2, preferredTimescale: 600)
            : CMTime(seconds: remoteTolSec, preferredTimescale: 600)
        player.seek(to: cm, toleranceBefore: tol, toleranceAfter: tol) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isScrubbing else {
                    self?.isSeekInFlight = false
                    self?.pendingSeekSeconds = nil
                    return
                }
                if let activePlayer = self.player, self.pendingSeekSeconds != nil {
                    self.pumpPendingSeek(player: activePlayer)
                } else {
                    self.isSeekInFlight = false
                }
            }
        }
    }

    @objc private func handleSingleTap() {
        if !errorLabel.isHidden || player?.currentItem?.status == .failed {
            hasAutoRetriedRemote = false
            retryWithFreshOrder()
            return
        }
        if player == nil && resolveTask == nil {
            preparePlayerIfNeeded()
        }
        controlsHidden.toggle()
        UIView.animate(withDuration: 0.18) {
            self.controlsBar.alpha = self.controlsHidden ? 0 : 1
        }
        callbacks.onSingleTap()
    }

    @objc private func handleSwipeUp() {
        callbacks.onSwipeUpInfo()
    }

    @objc private func handleDismissPan(_ r: UIPanGestureRecognizer) {
        let translation = r.translation(in: view)
        let velocity = r.velocity(in: view)

        switch r.state {
        case .began:
            player?.pause()
            capturePausedFrameIfLocal()
            callbacks.onDismissDragBegan(item.id)

        case .changed:
            let dy = max(0, translation.y)
            let progress = min(1.0, dy / 260.0)
            let scale = 1.0 - progress * 0.34
            mediaContainer.transform = CGAffineTransform(translationX: translation.x * 0.85, y: dy)
                .scaledBy(x: scale, y: scale)
            controlsBar.alpha = controlsHidden ? 0 : max(0, 1.0 - progress * 2.5)
            callbacks.onDismissDragProgress(progress)

        case .ended, .cancelled:
            let shouldDismiss = r.state == .ended && (translation.y > 75 || velocity.y > 480)
            if shouldDismiss {
                controlsBar.alpha = 0
                callbacks.onRequestHeroDismiss(self, velocity.y)
            } else {
                snapshotTask?.cancel()
                dismissSnapshotImage = nil
                UIView.animate(withDuration: 0.26, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0.4) {
                    self.mediaContainer.transform = .identity
                    self.controlsBar.alpha = self.controlsHidden ? 0 : 1
                }
                if !userPaused {
                    player?.play()
                }
                callbacks.onDismissDragCancelled()
            }

        default:
            break
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if let touchedView = touch.view, touchedView.isDescendant(of: controlsBar) {
            return false
        }
        return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        return true
    }
}
