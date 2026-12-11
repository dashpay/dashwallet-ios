//
//  QRCaptureView.swift
//  DashWallet
//
//  Copyright © 2024 Dash Core Group. All rights reserved.
//
//  Licensed under the MIT License (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//  https://opensource.org/licenses/MIT
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

import AVFoundation
import os
import SwiftUI

private let logger = AppLogger(category: "qr-capture-view")

/// UIView whose backing layer is an AVCaptureVideoPreviewLayer.
class QRCapturePreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

    var previewLayer: AVCaptureVideoPreviewLayer {
        guard let preview = layer as? AVCaptureVideoPreviewLayer else {
            preconditionFailure("Expected AVCaptureVideoPreviewLayer, got \(type(of: layer))")
        }
        return preview
    }
}

/// SwiftUI bridge for an AVCaptureSession that detects QR codes.
///
/// Detection is continuous: every frame's decoded QR strings are delivered
/// (there may be several codes in view at once) and the consumer decides
/// when to stop listening — pausing/resuming lives in `QRScannerViewModel`,
/// not here.
struct QRCaptureView: UIViewRepresentable {
    let onQRCodesDetected: ([String]) -> Void
    let onCameraUnavailable: () -> Void
    @Binding var torchOn: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(onQRCodesDetected: onQRCodesDetected, onCameraUnavailable: onCameraUnavailable)
    }

    func makeUIView(context: Context) -> QRCapturePreviewView {
        let view = QRCapturePreviewView()
        view.previewLayer.videoGravity = .resizeAspectFill
        context.coordinator.setup(previewLayer: view.previewLayer)
        return view
    }

    func updateUIView(_ uiView: QRCapturePreviewView, context: Context) {
        context.coordinator.setTorch(on: torchOn)
    }

    static func dismantleUIView(_ uiView: QRCapturePreviewView, coordinator: Coordinator) {
        coordinator.stopSession()
    }

    // MARK: - Coordinator

    class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        private let onQRCodesDetected: ([String]) -> Void
        private let onCameraUnavailable: () -> Void
        private var captureSession: AVCaptureSession?
        private var metadataOutput: AVCaptureMetadataOutput?
        private let sessionQueue = DispatchQueue(label: "org.dash.wallet.qr-capture")
        /// Set by `stopSession()` before it returns, read on `sessionQueue`: a
        /// setup or start still queued when the scanner is dismissed must not
        /// turn the camera on, even for the moment before the stop runs.
        private let stopped = OSAllocatedUnfairLock(initialState: false)
        private var isStopped: Bool { stopped.withLock { $0 } }
        /// Set by `stopSession()` on the main thread: a camera failure that
        /// lands after the scanner is gone (a permission denied while the
        /// prompt was up) must not show an alert over whatever is left.
        private var isDismissed = false

        init(onQRCodesDetected: @escaping ([String]) -> Void, onCameraUnavailable: @escaping () -> Void) {
            self.onQRCodesDetected = onQRCodesDetected
            self.onCameraUnavailable = onCameraUnavailable
        }

        deinit {
            // Nil out the delegate immediately to prevent callbacks to a deallocated coordinator.
            // AVCaptureMetadataOutput does not retain its delegate — without this, the session
            // can deliver metadata to a dangling pointer between deinit and session.stopRunning().
            metadataOutput?.setMetadataObjectsDelegate(nil, queue: nil)
            let session = captureSession
            sessionQueue.async {
                session?.stopRunning()
            }
        }

        func setup(previewLayer: AVCaptureVideoPreviewLayer) {
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized:
                configureAndStart(previewLayer: previewLayer)
            case .notDetermined:
                // The OS permission dialog resigns the app active; these
                // notifications keep the auto-lock from engaging over it.
                NotificationCenter.default.post(name: Notification.Name.willRequestOSPermission, object: nil)
                AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                    DispatchQueue.main.async {
                        NotificationCenter.default.post(name: Notification.Name.didRequestOSPermission, object: nil)
                    }
                    if granted {
                        self?.configureAndStart(previewLayer: previewLayer)
                    } else {
                        self?.reportCameraUnavailable()
                    }
                }
            default:
                reportCameraUnavailable()
            }
        }

        func stopSession() {
            // The output is installed on `sessionQueue`, so it is detached
            // there too, after any setup already queued. The block retains
            // the coordinator until the delegate is cleared, and `isDismissed`
            // drops metadata already queued on main.
            isDismissed = true
            stopped.withLock { $0 = true }
            sessionQueue.async {
                self.metadataOutput?.setMetadataObjectsDelegate(nil, queue: nil)
                self.metadataOutput = nil
                self.captureSession?.stopRunning()
                self.captureSession = nil
            }
        }

        func setTorch(on: Bool) {
            guard let device = AVCaptureDevice.default(for: .video), device.hasTorch else { return }
            do {
                try device.lockForConfiguration()
                device.torchMode = on ? .on : .off
                device.unlockForConfiguration()
            } catch {
                #if DEBUG
                logger.error("QR Scanner: Torch toggle failed: \(error)")
                #endif
            }
        }

        // MARK: - AVCaptureMetadataOutputObjectsDelegate

        func metadataOutput(_ output: AVCaptureMetadataOutput,
                            didOutput metadataObjects: [AVMetadataObject],
                            from connection: AVCaptureConnection) {
            guard !isDismissed else { return }
            let values = metadataObjects.compactMap { object -> String? in
                guard let code = object as? AVMetadataMachineReadableCodeObject,
                      code.type == .qr,
                      let value = code.stringValue,
                      !value.isEmpty else { return nil }
                return value
            }
            guard !values.isEmpty else { return }
            onQRCodesDetected(values)
        }

        // MARK: - Private

        private func reportCameraUnavailable() {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isDismissed else { return }
                self.onCameraUnavailable()
            }
        }

        private func configureAndStart(previewLayer: AVCaptureVideoPreviewLayer) {
            sessionQueue.async { [weak self] in
                guard let self, !self.isStopped else { return }

                let session = AVCaptureSession()

                guard let device = AVCaptureDevice.default(for: .video) else {
                    self.reportCameraUnavailable()
                    return
                }

                do {
                    let input = try AVCaptureDeviceInput(device: device)
                    guard session.canAddInput(input) else {
                        self.reportCameraUnavailable()
                        return
                    }
                    session.addInput(input)
                } catch {
                    self.reportCameraUnavailable()
                    return
                }

                let output = AVCaptureMetadataOutput()
                guard session.canAddOutput(output) else {
                    self.reportCameraUnavailable()
                    return
                }
                session.addOutput(output)
                guard output.availableMetadataObjectTypes.contains(.qr) else {
                    self.reportCameraUnavailable()
                    return
                }
                output.setMetadataObjectsDelegate(self, queue: .main)
                output.metadataObjectTypes = [.qr]

                self.metadataOutput = output

                self.captureSession = session

                // Assigning the preview layer's session commits a
                // configuration transaction on the main thread
                // (`-[AVCaptureSession commitConfiguration]`), while
                // `startRunning()` mutates the same session on `sessionQueue`.
                // Running the two concurrently races the session's internal
                // configuration lock and AVFoundation throws from
                // `startRunning` — an uncaught ObjC exception that aborts the
                // app (reported as "Crash when tapping the Scan icon on Dex").
                // Serialize them: assign the preview session on main, then hop
                // back to `sessionQueue` to start, so they never overlap.
                DispatchQueue.main.async {
                    guard !self.isDismissed else { return }
                    previewLayer.session = session
                    self.sessionQueue.async {
                        guard !self.isStopped else { return }
                        session.startRunning()
                    }
                }
            }
        }
    }
}
