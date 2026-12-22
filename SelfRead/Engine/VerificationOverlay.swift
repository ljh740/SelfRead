import UIKit
import WebKit

/// 独立的浮层窗口，确保验证页面显示在所有界面（包括 sheet）之上。
final class OverlayWindow: UIWindow {}

@MainActor
final class VerificationOverlay {
    private var window: OverlayWindow?
    private var controller: VerificationViewController?

    func present(webView: WKWebView, in scene: UIWindowScene, manualTitle: String?, onClose: @escaping () -> Void) {
        let controller = controller ?? VerificationViewController()
        self.controller = controller
        controller.onClose = onClose
        controller.loadViewIfNeeded()
        controller.configure(manualTitle: manualTitle)

        let window = window ?? OverlayWindow(windowScene: scene)
        self.window = window
        window.windowLevel = .alert + 1
        window.backgroundColor = .clear
        window.rootViewController = controller
        window.isHidden = false

        controller.embed(webView)
    }

    func dismiss() {
        window?.isHidden = true
    }
}

final class VerificationViewController: UIViewController {
    var onClose: (() -> Void)?

    private let card = UIView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let webContainer = UIView()
    private let closeButton = UIButton(configuration: .glass())

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor.black.withAlphaComponent(0.45)

        card.backgroundColor = .systemBackground
        card.layer.cornerRadius = 28
        card.layer.cornerCurve = .continuous
        card.clipsToBounds = true

        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.textAlignment = .center
        subtitleLabel.font = .preferredFont(forTextStyle: .footnote)
        subtitleLabel.textColor = .secondaryLabel
        subtitleLabel.textAlignment = .center
        subtitleLabel.numberOfLines = 0

        webContainer.backgroundColor = .secondarySystemBackground
        webContainer.layer.cornerRadius = 16
        webContainer.clipsToBounds = true

        closeButton.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .primaryActionTriggered)

        let header = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        header.axis = .vertical
        header.spacing = 4

        let stack = UIStackView(arrangedSubviews: [header, webContainer, closeButton])
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        card.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(card)

        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 12),
            card.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -12),
            card.topAnchor.constraint(equalTo: guide.topAnchor, constant: 12),
            card.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -12),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16),
            closeButton.heightAnchor.constraint(equalToConstant: 48),
        ])
    }

    /// manualTitle 为网站名时表示用户主动打开，为 nil 时表示请求被拦截
    func configure(manualTitle: String?) {
        let manual = manualTitle != nil
        titleLabel.text = manualTitle ?? "需要完成网站验证"
        subtitleLabel.text = manual
            ? "这里是网站原始页面，可用于手动完成安全验证。"
            : "网站开启了 Cloudflare 安全检查，请按页面提示完成验证，通过后会自动继续。"
        var config = closeButton.configuration ?? .glass()
        config.title = manual ? "关闭" : "取消"
        closeButton.configuration = config
    }

    func embed(_ webView: WKWebView) {
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.frame = webContainer.bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.alpha = 1
        webView.isHidden = false
        webView.isUserInteractionEnabled = true
        webContainer.addSubview(webView)
    }
}
