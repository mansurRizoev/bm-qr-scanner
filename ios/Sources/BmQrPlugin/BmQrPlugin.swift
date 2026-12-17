import Foundation
import Capacitor
import AVFoundation
import UIKit
import Vision

@objc(BmQrPlugin)
public class BmQrPlugin: CAPPlugin {
    private var call: CAPPluginCall?
    private var qrViewController: QRViewController?
    private var language: String = "ru"

    @objc public func echo(_ call: CAPPluginCall) {
        self.call = call
        let value = call.getString("value") ?? "ru"
        language = value
        let fromGallery = call.getString("fromGallery") ?? "no"

        DispatchQueue.main.async {
            let vc = QRViewController()
            vc.delegate = self
            vc.language = value
            vc.fromGallery = fromGallery
            vc.modalPresentationStyle = .fullScreen
            
            if let presentationController = vc.presentationController {
                presentationController.delegate = self
            }

            self.qrViewController = vc
            self.bridge?.viewController?.present(vc, animated: true)
        }
    }
}

extension BmQrPlugin: QRViewControllerDelegate {
    func didScanQRCode(value: String) {
        call?.resolve(["result": value])
        qrViewController?.dismiss(animated: true)
        qrViewController = nil
        call = nil
    }

    func didCancelQRCode() {
        call?.reject("-1")
        qrViewController?.dismiss(animated: true)
        qrViewController = nil
        call = nil
    }
    
    func didFailWithError(message: String) {
        call?.reject(message)
        qrViewController?.dismiss(animated: true)
        qrViewController = nil
        call = nil
    }
}

extension BmQrPlugin: UIAdaptivePresentationControllerDelegate {
    public func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        if qrViewController != nil {
            didCancelQRCode()
        }
    }
}
protocol QRViewControllerDelegate: AnyObject {
    func didScanQRCode(value: String)
    func didCancelQRCode()
    func didFailWithError(message: String)
}

final class QRViewController: UIViewController,
                             AVCaptureMetadataOutputObjectsDelegate,
                             UIImagePickerControllerDelegate,
                             UINavigationControllerDelegate {

    weak var delegate: QRViewControllerDelegate?

    private var captureSession: AVCaptureSession?
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var videoDevice: AVCaptureDevice?
    // Все start/stop сессии идут через одну последовательную очередь, чтобы не было гонок.
    private let sessionQueue = DispatchQueue(label: "com.babilon.qrscanner.session")

    var language: String = "ru"
    var fromGallery: String = "no"

    private var isFlashOn = false
    private var isDismissed = false

    private var closeButton: UIButton!
    
    private func notifyError(_ message: String) {
        guard !isDismissed else { return }
        isDismissed = true
        releaseCamera()
        delegate?.didFailWithError(message: message)
    }
    
    private func notifyCancel() {
        guard !isDismissed else { return }
        isDismissed = true
        releaseCamera()
        delegate?.didCancelQRCode()
    }
    
    private func notifySuccess(_ value: String) {
        guard !isDismissed else { return }
        isDismissed = true
        releaseCamera()
        delegate?.didScanQRCode(value: value)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        // На случай, если контроллер уничтожен в обход notify*.
        if let session = captureSession {
            sessionQueue.async {
                if session.isRunning { session.stopRunning() }
            }
        }
    }

    // MARK: - Camera lifecycle

    /// Запускает превью, если экран сканера виден и приложение активно.
    private func startSession() {
        guard !isDismissed,
              let session = captureSession,
              presentedViewController == nil,
              UIApplication.shared.applicationState != .background else { return }
        sessionQueue.async {
            if !session.isRunning { session.startRunning() }
        }
    }

    /// Временная остановка (сворачивание, открытие галереи). Сессия сохраняется для быстрого возобновления.
    private func stopSession() {
        turnOffTorch()
        guard let session = captureSession else { return }
        sessionQueue.async {
            if session.isRunning { session.stopRunning() }
        }
    }

    /// Полное освобождение камеры при уходе со сканера.
    private func releaseCamera() {
        turnOffTorch()
        guard let session = captureSession else { return }
        captureSession = nil
        videoDevice = nil
        previewLayer?.session = nil
        sessionQueue.async {
            if session.isRunning { session.stopRunning() }
            session.beginConfiguration()
            session.inputs.forEach { session.removeInput($0) }
            session.outputs.forEach { session.removeOutput($0) }
            session.commitConfiguration()
        }
    }

    private func turnOffTorch() {
        if let device = videoDevice, device.hasTorch, device.torchMode != .off {
            do {
                try device.lockForConfiguration()
                device.torchMode = .off
                device.unlockForConfiguration()
            } catch {
                print("Error turning off flash: \(error)")
            }
        }
        if isFlashOn {
            isFlashOn = false
            flashButton?.setImage(UIImage(systemName: "bolt.slash.fill"), for: .normal)
        }
    }

    private func observeAppLifecycle() {
        let center = NotificationCenter.default
        // Сворачивание / переключатель приложений / входящий звонок.
        center.addObserver(self, selector: #selector(appWillResignActive),
                           name: UIApplication.willResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(appDidEnterBackground),
                           name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(appDidBecomeActive),
                           name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    @objc private func appWillResignActive() {
        stopSession()
    }

    @objc private func appDidEnterBackground() {
        stopSession()
    }

    @objc private func appDidBecomeActive() {
        guard viewIfLoaded?.window != nil else { return }
        startSession()
    }
    private var flashButton: UIButton!
    private var galleryButton: UIButton?
    private var overlayLayer: CAShapeLayer?
    private var borderLayer: CAShapeLayer?
    private var scanRect: CGRect = .zero

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        setupUI()
        observeAppLifecycle()
        checkCameraPermission()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        startSession()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if !isDismissed && (isBeingDismissed || isMovingFromParent) {
            notifyCancel()
        } else if isDismissed || isBeingDismissed {
            releaseCamera()
        } else {
            stopSession()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()

        previewLayer?.frame = view.layer.bounds

        closeButton.frame = CGRect(x: 20, y: 50, width: 40, height: 40)
        flashButton.frame = CGRect(x: view.bounds.width - 60, y: 50, width: 40, height: 40)

        if let galleryButton = galleryButton {
            galleryButton.frame = CGRect(x: 0, y: view.bounds.height - 100, width: 260, height: 44)
            galleryButton.center.x = view.center.x
        }

        overlayLayer?.removeFromSuperlayer()
        borderLayer?.removeFromSuperlayer()
        addScanOverlay()

        view.bringSubviewToFront(closeButton)
        view.bringSubviewToFront(flashButton)
        if let galleryButton = galleryButton {
            view.bringSubviewToFront(galleryButton)
        }
    }

    private func setupUI() {
        closeButton = UIButton(type: .system)
        closeButton.setImage(UIImage(systemName: "xmark"), for: .normal)
        closeButton.tintColor = .white
        closeButton.backgroundColor = UIColor.black.withAlphaComponent(0.5)
        closeButton.layer.cornerRadius = 20
        closeButton.addTarget(self, action: #selector(didTapClose), for: .touchUpInside)
        view.addSubview(closeButton)

        // Flash button
        flashButton = UIButton(type: .system)
        flashButton.setImage(UIImage(systemName: "bolt.slash.fill"), for: .normal)
        flashButton.tintColor = .white
        flashButton.backgroundColor = UIColor.black.withAlphaComponent(0.5)
        flashButton.layer.cornerRadius = 20
        flashButton.addTarget(self, action: #selector(didTapFlash), for: .touchUpInside)
        view.addSubview(flashButton)

        if fromGallery.lowercased() == "yes" {
            let btn = UIButton(type: .system)
            let lng = language.lowercased()
            if lng == "tj" {
                btn.setTitle("Боргирии QR аз галерея", for: .normal)
            } else if lng == "ru" {
                btn.setTitle("QR загрузить с галереи", for: .normal)
            } else {
                btn.setTitle("Scan QR from gallery", for: .normal)
            }
            btn.setTitleColor(.white, for: .normal)
            btn.backgroundColor = UIColor.black.withAlphaComponent(0.5)
            btn.layer.cornerRadius = 10
            btn.titleLabel?.font = UIFont.systemFont(ofSize: 16, weight: .medium)
            btn.addTarget(self, action: #selector(didTapGallery), for: .touchUpInside)
            view.addSubview(btn)
            galleryButton = btn
        }
    }

    private func checkCameraPermission() {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            setupCaptureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted {
                        self?.setupCaptureSession()
                    } else {
                        let message = self?.language.lowercased() == "tj" 
                            ? "Иҷозаи камера дода нашуд"
                            : self?.language.lowercased() == "ru"
                            ? "Разрешение на использование камеры не предоставлено"
                            : "Camera permission denied"
                        DispatchQueue.main.async { self?.notifyError(message) }
                    }
                }
            }
        case .denied, .restricted:
            let message = language.lowercased() == "tj" 
                ? "Иҷозаи камера дода нашуд"
                : language.lowercased() == "ru"
                ? "Разрешение на использование камеры не предоставлено"
                : "Camera permission denied"
            notifyError(message)
        @unknown default:
            notifyCancel()
        }
    }

    private func setupCaptureSession() {
        guard !isDismissed, captureSession == nil else { return }
        let session = AVCaptureSession()
        session.sessionPreset = .high
        captureSession = session

        guard let device = AVCaptureDevice.default(for: .video) else {
            let message = language.lowercased() == "tj" 
                ? "Камера дастрас нест"
                : language.lowercased() == "ru"
                ? "Камера недоступна"
                : "Camera unavailable"
            notifyError(message)
            return
        }
        videoDevice = device

        do {
            let input = try AVCaptureDeviceInput(device: device)
            if session.canAddInput(input) { 
                session.addInput(input) 
            } else {
                let message = language.lowercased() == "tj" 
                    ? "Хатоги дар илова кардани камера"
                    : language.lowercased() == "ru"
                    ? "Ошибка при добавлении камеры"
                    : "Error adding camera input"
                notifyError(message)
                return
            }
        } catch {
            let message = language.lowercased() == "tj" 
                ? "Хатоги дар илова кардани камера: \(error.localizedDescription)"
                : language.lowercased() == "ru"
                ? "Ошибка при добавлении камеры: \(error.localizedDescription)"
                : "Error adding camera input: \(error.localizedDescription)"
            notifyError(message)
            return
        }

        let metadataOutput = AVCaptureMetadataOutput()
        if session.canAddOutput(metadataOutput) {
            session.addOutput(metadataOutput)
            metadataOutput.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
            metadataOutput.metadataObjectTypes = [.qr]
        } else {
            let message = language.lowercased() == "tj" 
                ? "Хатоги дар илова кардани натиҷаи камера"
                : language.lowercased() == "ru"
                ? "Ошибка при добавлении вывода камеры"
                : "Error adding camera output"
            notifyError(message)
            return
        }

        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.frame = view.layer.bounds
        layer.videoGravity = .resizeAspectFill
        previewLayer = layer
        view.layer.insertSublayer(layer, at: 0)

        addScanOverlay()

        if let rect = previewLayer?.metadataOutputRectConverted(fromLayerRect: scanRect) {
            metadataOutput.rectOfInterest = rect
        }

        view.bringSubviewToFront(closeButton)
        view.bringSubviewToFront(flashButton)
        if let galleryButton = galleryButton {
            view.bringSubviewToFront(galleryButton)
        }

        startSession()
    }

    private func addScanOverlay() {
        guard view.bounds.width > 0, view.bounds.height > 0 else { return }

        let size: CGFloat = 260
        scanRect = CGRect(
            x: (view.bounds.width - size) / 2,
            y: (view.bounds.height - size) / 2,
            width: size,
            height: size
        )

        let path = UIBezierPath(rect: view.bounds)
        let hole = UIBezierPath(roundedRect: scanRect, cornerRadius: 16)
        path.append(hole)
        path.usesEvenOddFillRule = true

        let overlay = CAShapeLayer()
        overlay.path = path.cgPath
        overlay.fillRule = .evenOdd
        overlay.fillColor = UIColor.black.withAlphaComponent(0.6).cgColor
        view.layer.addSublayer(overlay)
        overlayLayer = overlay

        let border = CAShapeLayer()
        border.path = UIBezierPath(roundedRect: scanRect, cornerRadius: 16).cgPath
        border.strokeColor = UIColor.white.cgColor
        border.lineWidth = 2
        border.fillColor = UIColor.clear.cgColor
        view.layer.addSublayer(border)
        borderLayer = border
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput,
                        didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {

        guard let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let value = obj.stringValue else { return }

        // Делегат вызывается на main queue; notifySuccess освобождает камеру.
        notifySuccess(value)
    }

    @objc private func didTapClose() {
        notifyCancel()
    }

    @objc private func didTapFlash() {
        guard let device = videoDevice, device.hasTorch else { return }

        do {
            try device.lockForConfiguration()
            if isFlashOn {
                device.torchMode = .off
                flashButton.setImage(UIImage(systemName: "bolt.slash.fill"), for: .normal)
                isFlashOn = false
            } else {
                try device.setTorchModeOn(level: 1.0)
                flashButton.setImage(UIImage(systemName: "bolt.fill"), for: .normal)
                isFlashOn = true
            }
            device.unlockForConfiguration()
        } catch {
            print("Error toggling flash: \(error)")
        }
    }

    @objc private func didTapGallery() {
        let picker = UIImagePickerController()
        picker.delegate = self
        picker.sourceType = .photoLibrary
        picker.allowsEditing = false
        // fullScreen: при закрытии галереи гарантированно вызывается viewWillAppear сканера.
        picker.modalPresentationStyle = .fullScreen
        // Камера не нужна, пока открыта галерея.
        stopSession()
        present(picker, animated: true)
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        picker.dismiss(animated: true) { [weak self] in
            self?.startSession()
        }
    }

    func imagePickerController(_ picker: UIImagePickerController,
                               didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey : Any]) {
        picker.dismiss(animated: true)

        guard let image = info[.originalImage] as? UIImage else {
            let message = language.lowercased() == "tj" 
                ? "Хатоги дар боз кардани тасвир"
                : language.lowercased() == "ru"
                ? "Ошибка при открытии изображения"
                : "Error opening image"
            notifyError(message)
            return
        }
        scanQRFromImage(image)
    }

    private func scanQRFromImage(_ image: UIImage) {
        guard let cgImage = image.cgImage else {
            let message = language.lowercased() == "tj" 
                ? "Хатоги дар таҳияи тасвир"
                : language.lowercased() == "ru"
                ? "Ошибка при обработке изображения"
                : "Error processing image"
            notifyError(message)
            return
        }

        let request = VNDetectBarcodesRequest { [weak self] req, err in
            guard let self else { return }

            if let err {
                print("Error scanning QR: \(err)")
                let message = self.language.lowercased() == "tj" 
                    ? "Хатоги дар хондани QR код: \(err.localizedDescription)"
                    : self.language.lowercased() == "ru"
                    ? "Ошибка при чтении QR кода: \(err.localizedDescription)"
                    : "Error scanning QR code: \(err.localizedDescription)"
                DispatchQueue.main.async { self.notifyError(message) }
                return
            }

            guard let results = req.results as? [VNBarcodeObservation],
                  let first = results.first,
                  let payload = first.payloadStringValue else {
                let message = self.language.lowercased() == "tj" 
                    ? "QR код дар тасвир ёфт нашуд"
                    : self.language.lowercased() == "ru"
                    ? "QR код не найден в изображении"
                    : "QR code not found in image"
                DispatchQueue.main.async { self.notifyError(message) }
                return
            }

            DispatchQueue.main.async {
                self.notifySuccess(payload)
            }
        }

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            print("Error performing QR scan: \(error)")
            let message = language.lowercased() == "tj" 
                ? "Хатоги дар таҳияи QR код: \(error.localizedDescription)"
                : language.lowercased() == "ru"
                ? "Ошибка при обработке QR кода: \(error.localizedDescription)"
                : "Error processing QR code: \(error.localizedDescription)"
            notifyError(message)
        }
    }
}
