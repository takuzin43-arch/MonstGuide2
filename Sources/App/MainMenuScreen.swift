import UIKit
import ReplayKit
import PhotosUI

class ViewController: UIViewController {

    private let pipGuide = PiPGuideController()
    private let previewBox = UIView()
    private let shotToggleButton = UIButton(type: .system)

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        setupUI()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        pipGuide.displayLayer.frame = previewBox.bounds
    }

    private func setupUI() {
        previewBox.translatesAutoresizingMaskIntoConstraints = false
        previewBox.backgroundColor = UIColor(red: 0.07, green: 0.09, blue: 0.13, alpha: 1)
        previewBox.layer.cornerRadius = 12
        previewBox.clipsToBounds = true
        previewBox.layer.addSublayer(pipGuide.displayLayer)
        view.addSubview(previewBox)

        let broadcastPicker = RPSystemBroadcastPickerView()
        broadcastPicker.translatesAutoresizingMaskIntoConstraints = false
        broadcastPicker.showsMicrophoneButton = false
        if let pluginsURL = Bundle.main.builtInPlugInsURL,
           let appexURL = (try? FileManager.default.contentsOfDirectory(at: pluginsURL, includingPropertiesForKeys: nil))?
               .first(where: { $0.pathExtension == "appex" }),
           let extBundleId = Bundle(url: appexURL)?.bundleIdentifier {
            broadcastPicker.preferredExtension = extBundleId
        }
        view.addSubview(broadcastPicker)

        let broadcastLabel = UILabel()
        broadcastLabel.translatesAutoresizingMaskIntoConstraints = false
        broadcastLabel.text = "① 録画アイコンからブロードキャスト開始"
        broadcastLabel.font = .systemFont(ofSize: 13, weight: .medium)
        broadcastLabel.textColor = .secondaryLabel
        broadcastLabel.numberOfLines = 0
        view.addSubview(broadcastLabel)

        shotToggleButton.translatesAutoresizingMaskIntoConstraints = false
        shotToggleButton.setTitle("現在の撃種：反射（タップで切替）", for: .normal)
        shotToggleButton.titleLabel?.font = .boldSystemFont(ofSize: 15)
        shotToggleButton.backgroundColor = .secondarySystemBackground
        shotToggleButton.layer.cornerRadius = 10
        shotToggleButton.addTarget(self, action: #selector(didTapToggleShot), for: .touchUpInside)
        view.addSubview(shotToggleButton)

        let calibrateButton = UIButton(type: .system)
        calibrateButton.translatesAutoresizingMaskIntoConstraints = false
        calibrateButton.setTitle("壁・ボール半径をスクショで校正（誤差補正）", for: .normal)
        calibrateButton.titleLabel?.font = .boldSystemFont(ofSize: 14)
        calibrateButton.setTitleColor(.systemGreen, for: .normal)
        calibrateButton.backgroundColor = .secondarySystemBackground
        calibrateButton.layer.cornerRadius = 10
        calibrateButton.addTarget(self, action: #selector(didTapCalibrate), for: .touchUpInside)
        view.addSubview(calibrateButton)

        let pipButton = UIButton(type: .system)
        pipButton.translatesAutoresizingMaskIntoConstraints = false
        pipButton.setTitle("② PiPガイドを起動してモンストへ", for: .normal)
        pipButton.titleLabel?.font = .boldSystemFont(ofSize: 16)
        pipButton.setTitleColor(.white, for: .normal)
        pipButton.backgroundColor = .systemBlue
        pipButton.layer.cornerRadius = 12
        pipButton.addTarget(self, action: #selector(didTapStartPiP), for: .touchUpInside)
        view.addSubview(pipButton)

        let statusLabel = UILabel()
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.text = "AppGroup: \(AppGroupStore.suiteName)"
        statusLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        statusLabel.textColor = .tertiaryLabel
        statusLabel.textAlignment = .center
        view.addSubview(statusLabel)

        NSLayoutConstraint.activate([
            previewBox.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
            previewBox.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            previewBox.widthAnchor.constraint(equalToConstant: 220),
            previewBox.heightAnchor.constraint(equalToConstant: 300),

            broadcastPicker.topAnchor.constraint(equalTo: previewBox.bottomAnchor, constant: 18),
            broadcastPicker.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 28),
            broadcastPicker.widthAnchor.constraint(equalToConstant: 52),
            broadcastPicker.heightAnchor.constraint(equalToConstant: 52),

            broadcastLabel.centerYAnchor.constraint(equalTo: broadcastPicker.centerYAnchor),
            broadcastLabel.leadingAnchor.constraint(equalTo: broadcastPicker.trailingAnchor, constant: 12),
            broadcastLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),

            shotToggleButton.topAnchor.constraint(equalTo: broadcastPicker.bottomAnchor, constant: 14),
            shotToggleButton.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 28),
            shotToggleButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -28),
            shotToggleButton.heightAnchor.constraint(equalToConstant: 44),

            calibrateButton.topAnchor.constraint(equalTo: shotToggleButton.bottomAnchor, constant: 10),
            calibrateButton.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 28),
            calibrateButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -28),
            calibrateButton.heightAnchor.constraint(equalToConstant: 44),

            pipButton.topAnchor.constraint(equalTo: calibrateButton.bottomAnchor, constant: 12),
            pipButton.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 28),
            pipButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -28),
            pipButton.heightAnchor.constraint(equalToConstant: 50),

            statusLabel.topAnchor.constraint(equalTo: pipButton.bottomAnchor, constant: 14),
            statusLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            statusLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20)
        ])
    }

    @objc private func didTapToggleShot() {
        pipGuide.toggleShotType()
        let title = (pipGuide.shotType == .reflect)
            ? "現在の撃種：反射（タップで切替）"
            : "現在の撃種：貫通（タップで切替）"
        shotToggleButton.setTitle(title, for: .normal)
    }

    @objc private func didTapCalibrate() {
        let vc = CalibrationViewController()
        vc.onSaved = { [weak self] in
            self?.pipGuide.renderFrame(arrow: AppGroupStore.loadArrow())
        }
        vc.modalPresentationStyle = .fullScreen
        present(vc, animated: true)
    }

    @objc private func didTapStartPiP() {
        pipGuide.startPiP()
    }
}

// MARK: - スクショ合わせ込み校正画面
final class CalibrationViewController: UIViewController, PHPickerViewControllerDelegate {

    var onSaved: (() -> Void)?

    private var cal = AppGroupStore.loadCalibration()
    private let imageView = UIImageView()
    private let wallLayer = CAShapeLayer()
    private let ballLayer = CAShapeLayer()
    private var sampleBallNorm = CGPoint(x: 0.5, y: 0.5)

    private var sliders: [(UISlider, UILabel, String)] = []

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        setupLayout()
        updateOverlay()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateOverlay()
    }

    private func setupLayout() {
        let topBar = UIStackView()
        topBar.translatesAutoresizingMaskIntoConstraints = false
        topBar.axis = .horizontal
        topBar.distribution = .equalSpacing

        let closeBtn = UIButton(type: .system)
        closeBtn.setTitle("キャンセル", for: .normal)
        closeBtn.addTarget(self, action: #selector(didTapClose), for: .touchUpInside)

        let pickBtn = UIButton(type: .system)
        pickBtn.setTitle("スクショ読込", for: .normal)
        pickBtn.titleLabel?.font = .boldSystemFont(ofSize: 15)
        pickBtn.addTarget(self, action: #selector(didTapPickImage), for: .touchUpInside)

        let saveBtn = UIButton(type: .system)
        saveBtn.setTitle("保存", for: .normal)
        saveBtn.titleLabel?.font = .boldSystemFont(ofSize: 16)
        saveBtn.addTarget(self, action: #selector(didTapSave), for: .touchUpInside)

        topBar.addArrangedSubview(closeBtn)
        topBar.addArrangedSubview(pickBtn)
        topBar.addArrangedSubview(saveBtn)
        view.addSubview(topBar)

        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.contentMode = .scaleAspectFit
        imageView.backgroundColor = UIColor(white: 0.1, alpha: 1)
        imageView.isUserInteractionEnabled = true
        view.addSubview(imageView)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleBallDrag(_:)))
        imageView.addGestureRecognizer(pan)

        wallLayer.strokeColor = UIColor.systemGreen.cgColor
        wallLayer.fillColor = UIColor.clear.cgColor
        wallLayer.lineWidth = 2.0
        imageView.layer.addSublayer(wallLayer)

        ballLayer.strokeColor = UIColor.systemOrange.cgColor
        ballLayer.fillColor = UIColor.systemOrange.withAlphaComponent(0.28).cgColor
        ballLayer.lineWidth = 2.0
        imageView.layer.addSublayer(ballLayer)

        let controlsStack = UIStackView()
        controlsStack.translatesAutoresizingMaskIntoConstraints = false
        controlsStack.axis = .vertical
        controlsStack.spacing = 6
        view.addSubview(controlsStack)

        let hint = UILabel()
        hint.text = "緑枠を4辺の壁に合わせ、オレンジ円を自キャラにドラッグして半径を一致させてください"
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabel
        hint.numberOfLines = 0
        controlsStack.addArrangedSubview(hint)

        let specs: [(String, Float, Float, Float)] = [
            ("左壁", 0.00, 0.20, Float(cal.left)),
            ("右壁", 0.80, 1.00, Float(cal.right)),
            ("上壁", 0.05, 0.35, Float(cal.top)),
            ("下壁", 0.60, 0.92, Float(cal.bottom)),
            ("ボール半径", 0.025, 0.070, Float(cal.ballRadiusNorm)),
            ("始点補正", -0.080, 0.040, Float(cal.originOffsetNorm))
        ]

        for (index, spec) in specs.enumerated() {
            let row = UIStackView()
            row.axis = .horizontal
            row.spacing = 8

            let lbl = UILabel()
            lbl.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
            lbl.widthAnchor.constraint(equalToConstant: 118).isActive = true

            let s = UISlider()
            s.minimumValue = spec.1
            s.maximumValue = spec.2
            s.value = spec.3
            s.tag = index
            s.addTarget(self, action: #selector(sliderChanged(_:)), for: .valueChanged)

            row.addArrangedSubview(lbl)
            row.addArrangedSubview(s)
            controlsStack.addArrangedSubview(row)
            sliders.append((s, lbl, spec.0))
        }
        refreshLabels()

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 6),
            topBar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            topBar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            topBar.heightAnchor.constraint(equalToConstant: 36),

            imageView.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 6),
            imageView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            imageView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            imageView.bottomAnchor.constraint(equalTo: controlsStack.topAnchor, constant: -8),

            controlsStack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            controlsStack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            controlsStack.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8)
        ])
    }

    private func imageRectInView() -> CGRect {
        guard let img = imageView.image, img.size.width > 0, img.size.height > 0 else {
            return imageView.bounds
        }
        let vs = imageView.bounds.size
        let scale = min(vs.width / img.size.width, vs.height / img.size.height)
        let w = img.size.width * scale
        let h = img.size.height * scale
        return CGRect(x: (vs.width - w) * 0.5, y: (vs.height - h) * 0.5, width: w, height: h)
    }

    private func updateOverlay() {
        let imgRect = imageRectInView()
        let wallRect = CGRect(
            x: imgRect.minX + imgRect.width * cal.left,
            y: imgRect.minY + imgRect.height * cal.top,
            width: imgRect.width * cal.width,
            height: imgRect.height * cal.height
        )
        wallLayer.path = UIBezierPath(rect: wallRect).cgPath

        let r = wallRect.width * cal.ballRadiusNorm
        let cx = wallRect.minX + wallRect.width * sampleBallNorm.x
        let cy = wallRect.minY + wallRect.height * sampleBallNorm.y
        ballLayer.path = UIBezierPath(ovalIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)).cgPath
    }

    private func refreshLabels() {
        for (s, lbl, name) in sliders {
            lbl.text = String(format: "%@: %.3f", name, s.value)
        }
    }

    @objc private func sliderChanged(_ sender: UISlider) {
        let v = CGFloat(sender.value)
        switch sender.tag {
        case 0: cal.left = v
        case 1: cal.right = v
        case 2: cal.top = v
        case 3: cal.bottom = v
        case 4: cal.ballRadiusNorm = v
        case 5: cal.originOffsetNorm = v
        default: break
        }
        refreshLabels()
        updateOverlay()
    }

    @objc private func handleBallDrag(_ gesture: UIPanGestureRecognizer) {
        let loc = gesture.location(in: imageView)
        let imgRect = imageRectInView()
        let wallRect = CGRect(
            x: imgRect.minX + imgRect.width * cal.left,
            y: imgRect.minY + imgRect.height * cal.top,
            width: imgRect.width * cal.width,
            height: imgRect.height * cal.height
        )
        guard wallRect.width > 1, wallRect.height > 1 else { return }
        sampleBallNorm = CGPoint(
            x: min(max((loc.x - wallRect.minX) / wallRect.width, 0.05), 0.95),
            y: min(max((loc.y - wallRect.minY) / wallRect.height, 0.05), 0.95)
        )
        updateOverlay()
    }

    @objc private func didTapPickImage() {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 1
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        present(picker, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard let provider = results.first?.itemProvider,
              provider.canLoadObject(ofClass: UIImage.self) else { return }
        provider.loadObject(ofClass: UIImage.self) { [weak self] obj, _ in
            guard let img = obj as? UIImage else { return }
            DispatchQueue.main.async {
                self?.imageView.image = img
                self?.updateOverlay()
            }
        }
    }

    @objc private func didTapSave() {
        AppGroupStore.saveCalibration(cal)
        onSaved?()
        dismiss(animated: true)
    }

    @objc private func didTapClose() {
        dismiss(animated: true)
    }
}
