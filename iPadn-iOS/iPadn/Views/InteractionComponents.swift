import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import UIKit

private struct ActionConfirmationModifier: ViewModifier {
    @Binding var isPresented: Bool
    let title: LocalizedStringKey
    let message: LocalizedStringKey?
    let detail: String?
    let confirmTitle: LocalizedStringKey
    let destructive: Bool
    let action: () -> Void
    @State private var presentationToken = 0

    func body(content: Content) -> some View {
        let alertBinding = Binding<Bool>(
            get: { isPresented },
            set: { newValue in
                guard !newValue else { return }
                let token = presentationToken
                // Defer clearing the caller's binding by one main-actor turn so bindings backed
                // by optional state (`deleting != nil`) stay populated while the confirm button's
                // action closure runs, even if SwiftUI clears `isPresented` before firing it.
                Task { @MainActor in
                    if presentationToken == token && isPresented {
                        isPresented = false
                    }
                }
            }
        )
        content
            .compatibleOnChange(of: isPresented) { shown in
                if shown { presentationToken += 1 }
            }
            .alert(title, isPresented: alertBinding) {
                Button("取消", role: .cancel) {
                    presentationToken += 1
                    isPresented = false
                }
                Button(confirmTitle, role: destructive ? .destructive : nil) {
                    presentationToken += 1
                    if destructive { UX.tapLight() }
                    action()
                    isPresented = false
                }
            } message: {
                alertMessage
            }
    }

    @ViewBuilder
    private var alertMessage: some View {
        let trimmedDetail = detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let message, !trimmedDetail.isEmpty {
            Text(message) + Text(verbatim: "\n\n" + trimmedDetail)
        } else if let message {
            Text(message)
        } else if !trimmedDetail.isEmpty {
            Text(verbatim: trimmedDetail)
        }
    }
}
extension View {
    func actionConfirmation(isPresented: Binding<Bool>, title: LocalizedStringKey, message: LocalizedStringKey? = nil, detail: String? = nil, confirmTitle: LocalizedStringKey, destructive: Bool = true, action: @escaping () -> Void) -> some View {
        modifier(ActionConfirmationModifier(isPresented: isPresented, title: title, message: message, detail: detail, confirmTitle: confirmTitle, destructive: destructive, action: action))
    }
}

struct PackageDocumentPicker: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    let completion: (Result<[URL], Error>) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }

    func updateUIViewController(_ host: UIViewController, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard isPresented, coordinator.picker == nil else { return }
        // Providers disagree about the IPA UTI. Allow files here, then validate the
        // extension and archive contents in the import service instead of disabling IPAs.
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data, .archive], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.shouldShowFileExtensions = true
        picker.delegate = coordinator
        coordinator.picker = picker
        DispatchQueue.main.async {
            guard coordinator.parent.isPresented, let root = host.view.window?.rootViewController else {
                coordinator.finish(.failure(ToolError.message(AppText.text("无法打开文件选择器，请重试。"))))
                return
            }
            var presenter = root
            while let next = presenter.presentedViewController { presenter = next }
            guard !presenter.isBeingDismissed, !(presenter is UIAlertController),
                  presenter.viewIfLoaded?.window != nil else {
                coordinator.finish(.failure(ToolError.message(AppText.text("无法打开文件选择器，请重试。"))))
                return
            }
            presenter.present(picker, animated: true)
            picker.presentationController?.delegate = coordinator
        }
    }

    @MainActor final class Coordinator: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
        var parent: PackageDocumentPicker
        var picker: UIDocumentPickerViewController?
        init(_ parent: PackageDocumentPicker) { self.parent = parent }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard controller === picker else { return }
            finish(.success(urls))
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            if controller === picker { finish(nil) }
        }
        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            if presentationController.presentedViewController === picker { finish(nil) }
        }
        func finish(_ result: Result<[URL], Error>?) {
            guard let controller = picker else { return }
            picker = nil
            parent.isPresented = false
            guard let result else { return }
            // Defer opening details / dismissing the host sheet until UIKit is done.
            let complete = parent.completion
            Task { @MainActor in
                for _ in 0..<40 {
                    guard controller.presentingViewController != nil else { break }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                complete(result)
            }
        }
    }
}

/// UIKit `UIDocumentPickerViewController(..., asCopy: true)` wrapper used across
/// all import flows (pairing files, PKCS#12 certificates, and backups).
/// SwiftUI's `.fileImporter` always opens in-place (`asCopy: false`), which silently
/// fails to respond to taps in self-signed, enterprise-signed, and LiveContainer installs.
struct DocumentImportPicker: UIViewControllerRepresentable {
    let contentTypes: [UTType]
    var allowsMultipleSelection: Bool = false
    let onComplete: ([URL]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onComplete: onComplete) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: true)
        picker.allowsMultipleSelection = allowsMultipleSelection
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        picker.presentationController?.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
        private let onComplete: ([URL]) -> Void
        private var finished = false

        init(onComplete: @escaping ([URL]) -> Void) { self.onComplete = onComplete }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard !finished else { return }
            finished = true
            onComplete(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            guard !finished else { return }
            finished = true
            onComplete([])
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            guard !finished else { return }
            finished = true
            onComplete([])
        }
    }
}

/// Safely reads bytes from a picked or externally shared file URL (supporting
/// both `asCopy: true` local inbox copies and security-scoped FileProvider URLs),
/// and cleans up transient `tmp` / `Documents/Inbox` copies after reading.
enum DocumentImportReader {
    private struct SizeLimitExceeded: Error {}

    nonisolated static func readData(from url: URL, maxBytes: Int, tooLargeError: Error, cleanupCopy: Bool = true) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
            if cleanupCopy { cleanupImportedCopyIfTemporary(url) }
        }

        func readChecked(_ target: URL) throws -> Data {
            let values = try target.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey, .fileSizeKey])
            guard values.isSymbolicLink != true,
                  values.isDirectory != true,
                  values.isRegularFile == true else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            if let fileSize = values.fileSize, fileSize > maxBytes {
                throw SizeLimitExceeded()
            }
            let handle = try FileHandle(forReadingFrom: target)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
            if data.count > maxBytes {
                throw SizeLimitExceeded()
            }
            return data
        }

        var coordinatorError: NSError?
        var readResult: Result<Data, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinatorError) { coordinatedURL in
            readResult = Result { try readChecked(coordinatedURL) }
        }
        if let readResult {
            switch readResult {
            case .success(let data):
                return data
            case .failure(is SizeLimitExceeded):
                throw tooLargeError
            case .failure:
                // Fall back to direct read if coordinated read failed on a local tmp/Inbox copy.
                do {
                    return try readChecked(url)
                } catch is SizeLimitExceeded {
                    throw tooLargeError
                } catch {
                    throw error
                }
            }
        }
        do {
            return try readChecked(url)
        } catch is SizeLimitExceeded {
            throw tooLargeError
        } catch {
            if let coordinatorError { throw coordinatorError }
            throw error
        }
    }

    nonisolated static func cleanupImportedCopyIfTemporary(_ url: URL) {
        guard url.isFileURL else { return }
        let name = url.lastPathComponent
        guard !name.isEmpty, name != ".", name != ".." else { return }
        // Never follow or remove symlinks pointing outside transient import folders.
        if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true { return }
        let fm = FileManager()
        let resolvedParent = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
        let resolvedFile = url.resolvingSymlinksInPath().standardizedFileURL.path
        let parentCheck = resolvedParent.hasSuffix("/") ? resolvedParent : resolvedParent + "/"

        func isInside(_ root: URL) -> Bool {
            let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
            let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
            return resolvedFile.hasPrefix(prefix) && (resolvedParent == rootPath || parentCheck.hasPrefix(prefix))
        }

        if isInside(fm.temporaryDirectory) {
            try? fm.removeItem(at: url)
            return
        }
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            let inbox = docs.appendingPathComponent("Inbox", isDirectory: true)
            if isInside(inbox) {
                try? fm.removeItem(at: url)
            }
        }
    }
}

/// Coordinates sequential modal/alert presentations after dismissing UIKit pickers
/// so iOS never silently drops an alert or full-screen cover mid-transition.
@MainActor
enum ModalPresentationGate {
    static var hasActiveModal: Bool {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?
            .rootViewController?
            .presentedViewController != nil
    }

    static func waitUntilDismissed(initialDelayNs: UInt64 = 160_000_000, maxPolls: Int = 24) async {
        try? await Task.sleep(nanoseconds: initialDelayNs)
        for _ in 0..<maxPolls {
            if Task.isCancelled { return }
            if !hasActiveModal { break }
            try? await Task.sleep(nanoseconds: 60_000_000)
        }
    }
}

/// Out-of-process UIKit photo picker (`PHPickerViewController`, iOS 14+).
/// Returns the selected `NSItemProvider` immediately so the sheet dismisses right away
/// without blocking open during iCloud downloads.
struct PhotoLibraryImagePicker: UIViewControllerRepresentable {
    let onPick: (NSItemProvider?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 1
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        private let onPick: (NSItemProvider?) -> Void
        private var finished = false

        init(onPick: @escaping (NSItemProvider?) -> Void) { self.onPick = onPick }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard !finished else { return }
            finished = true
            let provider = results.first?.itemProvider
            Task { @MainActor [onPick] in
                onPick(provider)
            }
        }
    }

    private struct TooLargeMarker: Error {}

    private struct UncheckedProviderBox: @unchecked Sendable {
        let provider: NSItemProvider
    }

    /// Reads image bytes from a picked `NSItemProvider`, preferring `loadFileRepresentation`
    /// so files exceeding `maxBytes` are rejected before allocating memory.
    nonisolated static func loadImageData(
        from provider: NSItemProvider,
        maxBytes: Int = 25 * 1024 * 1024,
        tooLargeError: Error,
        unreadableError: Error
    ) async throws -> Data {
        let typeID = UTType.image.identifier
        let providerBox = UncheckedProviderBox(provider: provider)
        return try await withCheckedThrowingContinuation { continuation in
            let lock = NSLock()
            var resumed = false
            func finish(_ result: Result<Data, Error>) {
                lock.lock()
                defer { lock.unlock() }
                guard !resumed else { return }
                resumed = true
                continuation.resume(with: result)
            }

            providerBox.provider.loadFileRepresentation(forTypeIdentifier: typeID) { url, fileError in
                if let url {
                    do {
                        let data = try DocumentImportReader.readData(
                            from: url,
                            maxBytes: maxBytes,
                            tooLargeError: TooLargeMarker(),
                            cleanupCopy: false
                        )
                        if !data.isEmpty {
                            finish(.success(data))
                            return
                        }
                    } catch is TooLargeMarker {
                        finish(.failure(tooLargeError))
                        return
                    } catch {
                        // Fall through to `loadDataRepresentation`.
                    }
                }
                providerBox.provider.loadDataRepresentation(forTypeIdentifier: typeID) { data, dataError in
                    if let data, !data.isEmpty {
                        if data.count > maxBytes {
                            finish(.failure(tooLargeError))
                        } else {
                            finish(.success(data))
                        }
                    } else {
                        finish(.failure(dataError ?? fileError ?? unreadableError))
                    }
                }
            }
        }
    }
}

/// Interactive circular avatar crop / pan / pinch-zoom editor presented full-screen
/// so downward panning never fights SwiftUI's interactive sheet dismiss gesture.
struct AvatarCropView: UIViewControllerRepresentable {
    let image: UIImage
    let hasTransparency: Bool
    let onCancel: () -> Void
    let onConfirm: @MainActor (CGRect) async -> Void

    func makeUIViewController(context: Context) -> AvatarCropViewController {
        AvatarCropViewController(
            image: image,
            hasTransparency: hasTransparency,
            onCancel: onCancel,
            onConfirm: onConfirm
        )
    }

    func updateUIViewController(_ uiViewController: AvatarCropViewController, context: Context) {}
}

final class AvatarCropViewController: UIViewController, UIScrollViewDelegate {
    private static let maxZoomFactor: CGFloat = 5.0
    private static let doubleTapZoomFactor: CGFloat = 2.2

    private let image: UIImage
    private let hasTransparency: Bool
    private let onCancel: () -> Void
    private let onConfirm: @MainActor (CGRect) async -> Void

    private let alphaBackdropView = UIView()
    private let scrollView = UIScrollView()
    private let imageView = UIImageView()
    private let overlayView = CropMaskOverlayView()

    private let titleLabel = UILabel()
    private let bottomBar = UIView()
    private let zoomOutIcon = UIImageView()
    private let zoomInIcon = UIImageView()
    private let zoomSlider = UISlider()
    private let zoomValueLabel = UILabel()
    private let cancelButton = UIButton(type: .system)
    private let resetButton = UIButton(type: .system)
    private let confirmButton = UIButton(type: .system)
    private let spinner = UIActivityIndicatorView(style: .medium)

    private var cropRect: CGRect = .zero
    private var baseScale: CGFloat = 1
    private var hasConfiguredInitialZoom = false
    private var lastLayoutSize: CGSize = .zero
    private var lastSafeInsets: UIEdgeInsets = .zero
    private var isAdjustingSlider = false
    private var isSaving = false

    init(
        image: UIImage,
        hasTransparency: Bool,
        onCancel: @escaping () -> Void,
        onConfirm: @escaping @MainActor (CGRect) async -> Void
    ) {
        self.image = image
        self.hasTransparency = hasTransparency
        self.onCancel = onCancel
        self.onConfirm = onConfirm
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        if hasTransparency {
            alphaBackdropView.backgroundColor = UIColor(white: 0.16, alpha: 1)
            alphaBackdropView.isUserInteractionEnabled = false
            view.addSubview(alphaBackdropView)
        }

        scrollView.delegate = self
        scrollView.backgroundColor = .clear
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.bounces = true
        scrollView.bouncesZoom = true
        scrollView.decelerationRate = .normal
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.clipsToBounds = true
        view.addSubview(scrollView)

        imageView.image = image
        imageView.contentMode = .scaleToFill
        imageView.frame = CGRect(origin: .zero, size: image.size)
        imageView.isUserInteractionEnabled = true
        scrollView.addSubview(imageView)
        scrollView.contentSize = image.size

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        overlayView.isUserInteractionEnabled = false
        view.addSubview(overlayView)

        titleLabel.text = AppText.text("移动和缩放")
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = .white
        titleLabel.textAlignment = .center
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(titleLabel)

        configureBottomControls()
        view.accessibilityIdentifier = "avatar.crop-view"
    }

    private func configureBottomControls() {
        bottomBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bottomBar)

        let iconConfig = UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        zoomOutIcon.image = UIImage(systemName: "minus.magnifyingglass", withConfiguration: iconConfig)
        zoomOutIcon.tintColor = UIColor.white.withAlphaComponent(0.72)
        zoomOutIcon.contentMode = .scaleAspectFit
        zoomOutIcon.setContentHuggingPriority(.required, for: .horizontal)

        zoomInIcon.image = UIImage(systemName: "plus.magnifyingglass", withConfiguration: iconConfig)
        zoomInIcon.tintColor = UIColor.white.withAlphaComponent(0.72)
        zoomInIcon.contentMode = .scaleAspectFit
        zoomInIcon.setContentHuggingPriority(.required, for: .horizontal)

        zoomSlider.minimumValue = 0
        zoomSlider.maximumValue = 1
        zoomSlider.value = 0
        zoomSlider.minimumTrackTintColor = .white
        zoomSlider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.28)
        zoomSlider.accessibilityLabel = AppText.text("缩放比例")
        zoomSlider.accessibilityIdentifier = "avatar.crop-slider"
        zoomSlider.addTarget(self, action: #selector(sliderTouchDown), for: .touchDown)
        zoomSlider.addTarget(self, action: #selector(sliderChanged(_:)), for: .valueChanged)
        zoomSlider.addTarget(self, action: #selector(sliderTouchUp), for: [.touchUpInside, .touchUpOutside, .touchCancel])

        zoomValueLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        zoomValueLabel.textColor = UIColor.white.withAlphaComponent(0.75)
        zoomValueLabel.textAlignment = .center
        zoomValueLabel.text = "1.0×"
        zoomValueLabel.translatesAutoresizingMaskIntoConstraints = false

        let sliderRow = UIStackView(arrangedSubviews: [zoomOutIcon, zoomSlider, zoomInIcon])
        sliderRow.axis = .horizontal
        sliderRow.alignment = .center
        sliderRow.spacing = 12
        sliderRow.translatesAutoresizingMaskIntoConstraints = false

        var cancelConfig = UIButton.Configuration.plain()
        cancelConfig.baseForegroundColor = .white
        cancelConfig.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 4, bottom: 10, trailing: 12)
        cancelConfig.attributedTitle = AttributedString(
            AppText.text("取消"),
            attributes: AttributeContainer([.font: UIFont.preferredFont(forTextStyle: .body)])
        )
        cancelButton.configuration = cancelConfig
        cancelButton.accessibilityIdentifier = "avatar.crop-cancel"
        cancelButton.addTarget(self, action: #selector(cancelTapped), for: .touchUpInside)

        var resetConfig = UIButton.Configuration.plain()
        resetConfig.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16)
        resetConfig.background.backgroundColor = UIColor.white.withAlphaComponent(0.16)
        resetConfig.cornerStyle = .capsule
        resetConfig.attributedTitle = AttributedString(
            AppText.text("还原"),
            attributes: AttributeContainer([.font: UIFont.preferredFont(forTextStyle: .subheadline)])
        )
        resetButton.configuration = resetConfig
        resetButton.configurationUpdateHandler = { button in
            var updated = button.configuration ?? UIButton.Configuration.plain()
            let active = button.isEnabled
            updated.baseForegroundColor = UIColor.white.withAlphaComponent(active ? 0.94 : 0.45)
            updated.background.backgroundColor = UIColor.white.withAlphaComponent(active ? 0.22 : 0.11)
            button.configuration = updated
        }
        resetButton.isEnabled = false
        resetButton.accessibilityIdentifier = "avatar.crop-reset"
        resetButton.addTarget(self, action: #selector(resetTapped), for: .touchUpInside)

        var confirmConfig = UIButton.Configuration.plain()
        confirmConfig.baseForegroundColor = .white
        confirmConfig.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 4)
        let confirmFont = UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: 17, weight: .semibold))
        confirmConfig.attributedTitle = AttributedString(
            AppText.text("使用"),
            attributes: AttributeContainer([.font: confirmFont])
        )
        confirmButton.configuration = confirmConfig
        confirmButton.accessibilityIdentifier = "avatar.crop-confirm"
        confirmButton.addTarget(self, action: #selector(confirmTapped), for: .touchUpInside)

        spinner.color = .white
        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false

        let buttonsBar = UIView()
        buttonsBar.translatesAutoresizingMaskIntoConstraints = false
        cancelButton.translatesAutoresizingMaskIntoConstraints = false
        resetButton.translatesAutoresizingMaskIntoConstraints = false
        confirmButton.translatesAutoresizingMaskIntoConstraints = false
        buttonsBar.addSubview(cancelButton)
        buttonsBar.addSubview(resetButton)
        buttonsBar.addSubview(confirmButton)
        buttonsBar.addSubview(spinner)

        bottomBar.addSubview(zoomValueLabel)
        bottomBar.addSubview(sliderRow)
        bottomBar.addSubview(buttonsBar)

        let guide = view.safeAreaLayoutGuide
        let bottomBarFillLeading = bottomBar.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 20)
        bottomBarFillLeading.priority = .defaultHigh
        let bottomBarFillTrailing = bottomBar.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -20)
        bottomBarFillTrailing.priority = .defaultHigh
        let resetCenterX = resetButton.centerXAnchor.constraint(equalTo: buttonsBar.centerXAnchor)
        resetCenterX.priority = .defaultHigh
        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: guide.topAnchor, constant: 12),
            titleLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: guide.leadingAnchor, constant: 20),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: guide.trailingAnchor, constant: -20),

            bottomBar.centerXAnchor.constraint(equalTo: guide.centerXAnchor),
            bottomBar.widthAnchor.constraint(lessThanOrEqualToConstant: 480),
            bottomBar.leadingAnchor.constraint(greaterThanOrEqualTo: guide.leadingAnchor, constant: 20),
            bottomBar.trailingAnchor.constraint(lessThanOrEqualTo: guide.trailingAnchor, constant: -20),
            bottomBarFillLeading,
            bottomBarFillTrailing,
            bottomBar.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -8),

            zoomValueLabel.topAnchor.constraint(equalTo: bottomBar.topAnchor),
            zoomValueLabel.centerXAnchor.constraint(equalTo: bottomBar.centerXAnchor),

            sliderRow.topAnchor.constraint(equalTo: zoomValueLabel.bottomAnchor, constant: 4),
            sliderRow.leadingAnchor.constraint(equalTo: bottomBar.leadingAnchor, constant: 8),
            sliderRow.trailingAnchor.constraint(equalTo: bottomBar.trailingAnchor, constant: -8),

            buttonsBar.topAnchor.constraint(equalTo: sliderRow.bottomAnchor, constant: 16),
            buttonsBar.leadingAnchor.constraint(equalTo: bottomBar.leadingAnchor),
            buttonsBar.trailingAnchor.constraint(equalTo: bottomBar.trailingAnchor),
            buttonsBar.bottomAnchor.constraint(equalTo: bottomBar.bottomAnchor),
            buttonsBar.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),

            cancelButton.leadingAnchor.constraint(equalTo: buttonsBar.leadingAnchor),
            cancelButton.centerYAnchor.constraint(equalTo: buttonsBar.centerYAnchor),
            cancelButton.topAnchor.constraint(greaterThanOrEqualTo: buttonsBar.topAnchor),
            cancelButton.bottomAnchor.constraint(lessThanOrEqualTo: buttonsBar.bottomAnchor),

            resetCenterX,
            resetButton.centerYAnchor.constraint(equalTo: buttonsBar.centerYAnchor),
            resetButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            resetButton.leadingAnchor.constraint(greaterThanOrEqualTo: cancelButton.trailingAnchor, constant: 12),

            confirmButton.trailingAnchor.constraint(equalTo: buttonsBar.trailingAnchor),
            confirmButton.leadingAnchor.constraint(greaterThanOrEqualTo: resetButton.trailingAnchor, constant: 12),
            confirmButton.centerYAnchor.constraint(equalTo: buttonsBar.centerYAnchor),
            confirmButton.topAnchor.constraint(greaterThanOrEqualTo: buttonsBar.topAnchor),
            confirmButton.bottomAnchor.constraint(lessThanOrEqualTo: buttonsBar.bottomAnchor),

            spinner.centerXAnchor.constraint(equalTo: confirmButton.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: confirmButton.centerYAnchor)
        ])
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bounds = view.bounds
        let safe = view.safeAreaInsets
        guard bounds.width > 0, bounds.height > 0 else { return }
        guard bounds.size != lastLayoutSize || safe != lastSafeInsets else { return }

        let preservedRelZoom: CGFloat
        let preservedCenter: CGPoint
        if hasConfiguredInitialZoom, baseScale > 0, cropRect.width > 0 {
            preservedRelZoom = max(1, scrollView.zoomScale / baseScale)
            preservedCenter = view.convert(CGPoint(x: cropRect.midX, y: cropRect.midY), to: imageView)
        } else {
            preservedRelZoom = 1
            preservedCenter = CGPoint(x: image.size.width * 0.5, y: image.size.height * 0.5)
        }

        lastLayoutSize = bounds.size
        lastSafeInsets = safe

        scrollView.frame = bounds
        overlayView.frame = bounds

        let topLimit = max(safe.top + 52, titleLabel.frame.maxY + 16)
        let bottomHeight = bottomBar.frame.height > 0 ? (bounds.height - bottomBar.frame.minY + 16) : (safe.bottom + 140)
        let available = CGRect(
            x: safe.left + 20,
            y: topLimit,
            width: max(120, bounds.width - safe.left - safe.right - 40),
            height: max(120, bounds.height - topLimit - bottomHeight)
        )
        let diameter = min(available.width, available.height, 440)
        cropRect = CGRect(
            x: available.midX - diameter * 0.5,
            y: available.midY - diameter * 0.5,
            width: diameter,
            height: diameter
        )
        overlayView.cropRect = cropRect

        if hasTransparency {
            alphaBackdropView.frame = cropRect
            alphaBackdropView.layer.cornerRadius = diameter * 0.5
            alphaBackdropView.clipsToBounds = true
        }

        let imgW = max(image.size.width, 1)
        let imgH = max(image.size.height, 1)
        baseScale = max(diameter / imgW, diameter / imgH)
        scrollView.minimumZoomScale = baseScale
        scrollView.maximumZoomScale = baseScale * Self.maxZoomFactor
        scrollView.contentInset = UIEdgeInsets(
            top: cropRect.minY,
            left: cropRect.minX,
            bottom: max(0, bounds.height - cropRect.maxY),
            right: max(0, bounds.width - cropRect.maxX)
        )

        let targetScale = min(scrollView.maximumZoomScale, max(scrollView.minimumZoomScale, baseScale * preservedRelZoom))
        scrollView.zoomScale = targetScale
        scrollView.contentOffset = clampedOffset(centering: preservedCenter, at: targetScale)
        hasConfiguredInitialZoom = true
        syncZoomControls()
    }

    private func clampedOffset(centering imagePoint: CGPoint, at scale: CGFloat) -> CGPoint {
        let minX = -cropRect.minX
        let maxX = max(minX, image.size.width * scale - cropRect.maxX)
        let minY = -cropRect.minY
        let maxY = max(minY, image.size.height * scale - cropRect.maxY)
        let rawX = imagePoint.x * scale - cropRect.midX
        let rawY = imagePoint.y * scale - cropRect.midY
        return CGPoint(
            x: min(maxX, max(minX, rawX)),
            y: min(maxY, max(minY, rawY))
        )
    }

    private func defaultCenteredOffset() -> CGPoint {
        clampedOffset(
            centering: CGPoint(x: image.size.width * 0.5, y: image.size.height * 0.5),
            at: baseScale
        )
    }

    private func syncZoomControls() {
        guard baseScale > 0 else { return }
        let factor = max(1, min(Self.maxZoomFactor, scrollView.zoomScale / baseScale))
        if !isAdjustingSlider {
            let t = Float(log(factor) / log(Self.maxZoomFactor))
            zoomSlider.setValue(max(0, min(1, t)), animated: false)
        }
        zoomValueLabel.text = String(format: "%.1f×", factor)
        let defaultOffset = defaultCenteredOffset()
        let moved = abs(scrollView.contentOffset.x - defaultOffset.x) > 1.5
            || abs(scrollView.contentOffset.y - defaultOffset.y) > 1.5
        let zoomed = factor > 1.02
        let shouldEnableReset = (moved || zoomed) && !isSaving
        if resetButton.isEnabled != shouldEnableReset {
            resetButton.isEnabled = shouldEnableReset
            resetButton.setNeedsUpdateConfiguration()
        }
    }

    private func currentCropRectInImage() -> CGRect {
        let raw = view.convert(cropRect, to: imageView)
        let imgW = image.size.width
        let imgH = image.size.height
        let side = max(1, min(raw.width, raw.height, imgW, imgH))
        let originX = min(max(0, raw.midX - side * 0.5), max(0, imgW - side))
        let originY = min(max(0, raw.midY - side * 0.5), max(0, imgH - side))
        return CGRect(x: originX, y: originY, width: side, height: side)
    }

    // MARK: Actions

    @objc private func sliderTouchDown() {
        isAdjustingSlider = true
        overlayView.setInteracting(true)
    }

    @objc private func sliderChanged(_ sender: UISlider) {
        guard baseScale > 0 else { return }
        let centerInImage = view.convert(CGPoint(x: cropRect.midX, y: cropRect.midY), to: imageView)
        let factor = pow(Self.maxZoomFactor, CGFloat(sender.value))
        let newScale = min(scrollView.maximumZoomScale, max(scrollView.minimumZoomScale, baseScale * factor))
        scrollView.zoomScale = newScale
        scrollView.contentOffset = clampedOffset(centering: centerInImage, at: newScale)
        syncZoomControls()
    }

    @objc private func sliderTouchUp() {
        isAdjustingSlider = false
        overlayView.setInteracting(false)
        syncZoomControls()
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        guard !isSaving, baseScale > 0 else { return }
        let currentFactor = scrollView.zoomScale / baseScale
        let targetScale: CGFloat
        let targetPoint: CGPoint
        if currentFactor > 1.08 {
            targetScale = baseScale
            targetPoint = CGPoint(x: image.size.width * 0.5, y: image.size.height * 0.5)
        } else {
            targetScale = min(scrollView.maximumZoomScale, baseScale * Self.doubleTapZoomFactor)
            targetPoint = gesture.location(in: imageView)
        }
        let targetOffset = clampedOffset(centering: targetPoint, at: targetScale)
        UIView.animate(withDuration: 0.28, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
            self.scrollView.zoomScale = targetScale
            self.scrollView.contentOffset = targetOffset
        } completion: { _ in
            self.syncZoomControls()
        }
    }

    @objc private func resetTapped() {
        guard !isSaving, baseScale > 0 else { return }
        let targetOffset = defaultCenteredOffset()
        UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
            self.scrollView.zoomScale = self.baseScale
            self.scrollView.contentOffset = targetOffset
        } completion: { _ in
            self.syncZoomControls()
        }
    }

    @objc private func cancelTapped() {
        guard !isSaving else { return }
        onCancel()
    }

    @objc private func confirmTapped() {
        guard !isSaving else { return }
        isSaving = true
        scrollView.isUserInteractionEnabled = false
        zoomSlider.isEnabled = false
        cancelButton.isEnabled = false
        resetButton.isEnabled = false
        confirmButton.alpha = 0
        confirmButton.isEnabled = false
        spinner.startAnimating()

        let rect = currentCropRectInImage()
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.onConfirm(rect)
            self.spinner.stopAnimating()
            self.isSaving = false
            self.scrollView.isUserInteractionEnabled = true
            self.zoomSlider.isEnabled = true
            self.cancelButton.isEnabled = true
            self.confirmButton.alpha = 1
            self.confirmButton.isEnabled = true
            self.syncZoomControls()
        }
    }

    // MARK: UIScrollViewDelegate

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        syncZoomControls()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if hasConfiguredInitialZoom { syncZoomControls() }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        overlayView.setInteracting(true)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { overlayView.setInteracting(false) }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        overlayView.setInteracting(false)
    }

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        overlayView.setInteracting(true)
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        overlayView.setInteracting(false)
        syncZoomControls()
    }
}

private final class CropMaskOverlayView: UIView {
    private let maskLayer = CAShapeLayer()
    private let topScrimLayer = CAGradientLayer()
    private let bottomScrimLayer = CAGradientLayer()
    private let gridLayer = CAShapeLayer()
    private let ringLayer = CAShapeLayer()

    var cropRect: CGRect = .zero {
        didSet { updatePaths() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear

        maskLayer.fillRule = .evenOdd
        maskLayer.fillColor = UIColor.black.withAlphaComponent(0.62).cgColor
        layer.addSublayer(maskLayer)

        topScrimLayer.colors = [UIColor.black.withAlphaComponent(0.55).cgColor, UIColor.clear.cgColor]
        topScrimLayer.startPoint = CGPoint(x: 0.5, y: 0)
        topScrimLayer.endPoint = CGPoint(x: 0.5, y: 1)
        layer.addSublayer(topScrimLayer)

        bottomScrimLayer.colors = [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.68).cgColor]
        bottomScrimLayer.startPoint = CGPoint(x: 0.5, y: 0)
        bottomScrimLayer.endPoint = CGPoint(x: 0.5, y: 1)
        layer.addSublayer(bottomScrimLayer)

        gridLayer.fillColor = UIColor.clear.cgColor
        gridLayer.strokeColor = UIColor.white.withAlphaComponent(0.28).cgColor
        gridLayer.lineWidth = 0.5
        gridLayer.opacity = 0
        layer.addSublayer(gridLayer)

        ringLayer.fillColor = UIColor.clear.cgColor
        ringLayer.strokeColor = UIColor.white.withAlphaComponent(0.68).cgColor
        ringLayer.lineWidth = 1.5
        layer.addSublayer(ringLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        maskLayer.frame = bounds
        let topLimit = max(72, safeAreaInsets.top + 36)
        let topScrimHeight = cropRect.minY > 0 ? min(cropRect.minY, topLimit) : topLimit
        topScrimLayer.frame = CGRect(x: 0, y: 0, width: bounds.width, height: topScrimHeight)
        let bottomStart = cropRect.maxY > 0 ? cropRect.maxY : max(0, bounds.height - 190)
        bottomScrimLayer.frame = CGRect(x: 0, y: bottomStart, width: bounds.width, height: max(0, bounds.height - bottomStart))
        gridLayer.frame = bounds
        ringLayer.frame = bounds
        updatePaths()
    }

    func setInteracting(_ active: Bool) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.18)
        gridLayer.opacity = active ? 1 : 0
        ringLayer.strokeColor = UIColor.white.withAlphaComponent(active ? 0.96 : 0.68).cgColor
        maskLayer.fillColor = UIColor.black.withAlphaComponent(active ? 0.48 : 0.62).cgColor
        CATransaction.commit()
    }

    private func updatePaths() {
        guard bounds.width > 0, bounds.height > 0, cropRect.width > 0 else { return }
        let topLimit = max(72, safeAreaInsets.top + 36)
        let topScrimHeight = min(cropRect.minY, max(72, safeAreaInsets.top + 36))
        topScrimLayer.frame = CGRect(x: 0, y: 0, width: bounds.width, height: topScrimHeight)
        bottomScrimLayer.frame = CGRect(x: 0, y: cropRect.maxY, width: bounds.width, height: max(0, bounds.height - cropRect.maxY))
        let outer = UIBezierPath(rect: bounds)
        let circle = UIBezierPath(ovalIn: cropRect)
        outer.append(circle)
        maskLayer.path = outer.cgPath
        ringLayer.path = circle.cgPath

        let clip = CAShapeLayer()
        clip.path = circle.cgPath
        gridLayer.mask = clip

        let grid = UIBezierPath()
        let thirdW = cropRect.width / 3
        let thirdH = cropRect.height / 3
        for i in 1...2 {
            let x = cropRect.minX + thirdW * CGFloat(i)
            grid.move(to: CGPoint(x: x, y: cropRect.minY))
            grid.addLine(to: CGPoint(x: x, y: cropRect.maxY))
            let y = cropRect.minY + thirdH * CGFloat(i)
            grid.move(to: CGPoint(x: cropRect.minX, y: y))
            grid.addLine(to: CGPoint(x: cropRect.maxX, y: y))
        }
        gridLayer.path = grid.cgPath
    }
}
