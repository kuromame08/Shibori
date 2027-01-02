import AVKit
import SwiftUI

@main
struct ShiboriApp: App {
    @StateObject private var camera = Camera(renderer: PreviewRenderer())
    @StateObject private var gimbal = Gimbal()

    var body: some Scene {
        WindowGroup {
            CameraScreen(camera: camera, gimbal: gimbal)
                .preferredColorScheme(.dark)
                .statusBarHidden()
                .persistentSystemOverlays(.hidden)
        }
    }
}

/// 映像表示。画面の向きをカメラへ伝え、音量ボタンとカメラコントロールで録画する。
struct PreviewView: UIViewRepresentable {
    let camera: Camera

    final class Host: UIView {
        var onAngle: ((CGFloat) -> Void)?

        // 横向きどうしの反転では大きさが変わらないため、向きの通知でも更新する
        func observeOrientation() {
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
            NotificationCenter.default.addObserver(self, selector: #selector(orientationChanged),
                                                   name: UIDevice.orientationDidChangeNotification, object: nil)
        }

        @objc private func orientationChanged() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.setNeedsLayout() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            subviews.forEach { $0.frame = bounds }
            switch window?.windowScene?.interfaceOrientation {
            case .landscapeRight: onAngle?(0)
            case .landscapeLeft: onAngle?(180)
            case .portrait: onAngle?(90)
            default: break
            }
        }
    }

    func makeUIView(context: Context) -> Host {
        let host = Host()
        host.backgroundColor = .black
        host.observeOrientation()
        host.addSubview(camera.renderer.view)
        host.onAngle = { [weak camera] in camera?.setInterfaceAngle($0) }
        host.addInteraction(AVCaptureEventInteraction { [weak camera] event in
            if event.phase == .ended { camera?.pressRecordButton(.phone) }
        })
        return host
    }

    func updateUIView(_ view: Host, context: Context) {}
}
