//
//  Created by Dash Core Group
//  Copyright © 2026 Dash Core Group. All rights reserved.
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
import SwiftUI
import UIKit

// MARK: - QRScanPreviewView

/// The camera picture under the payment scanner, and the outline of the code
/// it found.
///
/// The one part of the scanner that has to stay a `UIView`: the live picture
/// is an `AVCaptureVideoPreviewLayer`, and SwiftUI has no view for it.
///
/// Two layers, as before. The preview layer shows the session live. The
/// sample-buffer layer above it shows the same frames, fed by
/// `DWCaptureSessionManager` through `QRScanFrameRenderer`; while a code is
/// being handled it stops taking frames, so the picture freezes on the code
/// with its outline drawn on it — green while it is being read, red when it
/// is not a Dash payment.
final class QRScanPreviewView: UIView {
    private let previewLayer = AVCaptureVideoPreviewLayer()
    private let frameRenderer = QRScanFrameRenderer()
    private var codeLayer: CAShapeLayer?
    /// The code being shown, kept so its outline can be drawn once the
    /// picture can place it.
    private var shownCode: QRCodeObject?

    /// Receives the camera's frames on the capture queue. The manager holds
    /// its frame delegate weakly; this view keeps it alive.
    var frameDelegate: DWCaptureSessionFrameDelegate { frameRenderer }

    override init(frame: CGRect) {
        super.init(frame: frame)

        backgroundColor = .black

        previewLayer.videoGravity = .resizeAspectFill
        layer.addSublayer(previewLayer)

        layer.addSublayer(frameRenderer.displayLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        previewLayer.frame = bounds
        frameRenderer.displayLayer.frame = bounds
        drawOutlineIfNeeded()
    }

    func connect(_ session: AVCaptureSession) {
        previewLayer.session = session
        // A code found before the session was attached could not be placed
        // yet; the next layout pass draws its outline.
        setNeedsLayout()
    }

    func disconnect() {
        previewLayer.session = nil
    }

    /// Freezes the picture on a found code and outlines it, or clears both.
    func show(_ code: QRCodeObject?) {
        frameRenderer.pausesFrames = code != nil
        shownCode = code

        guard let code else {
            codeLayer?.removeFromSuperlayer()
            codeLayer = nil
            return
        }

        drawOutlineIfNeeded()
        colorOutline(for: code)
    }

    /// Adds the shown code's outline, once the preview layer can map the
    /// code's corners into the picture. Until then nothing is cached, so a
    /// later call can still draw it.
    private func drawOutlineIfNeeded() {
        guard codeLayer == nil, let code = shownCode, let path = outline(of: code) else { return }

        let shape = CAShapeLayer()
        shape.path = path
        shape.lineJoin = .round
        shape.lineWidth = 4
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frameRenderer.displayLayer.addSublayer(shape)
        CATransaction.commit()
        codeLayer = shape
        colorOutline(for: code)
    }

    /// Green while the code is being read, red when it can't be paid.
    private func colorOutline(for code: QRCodeObject) {
        let color: UIColor
        switch code.type {
        case .paymentRequestFailed, .invalid:
            color = UIColor(Color.dash.red)
        default:
            color = UIColor(Color.dash.green)
        }
        codeLayer?.strokeColor = color.withAlphaComponent(0.7).cgColor
        codeLayer?.fillColor = color.withAlphaComponent(0.3).cgColor
    }

    private func outline(of code: QRCodeObject) -> CGPath? {
        guard let transformed = previewLayer.transformedMetadataObject(for: code.metadataObject)
            as? AVMetadataMachineReadableCodeObject,
            let first = transformed.corners.first else {
            return nil
        }
        let path = CGMutablePath()
        path.move(to: first)
        transformed.corners.dropFirst().forEach { path.addLine(to: $0) }
        path.closeSubpath()
        return path
    }
}

// MARK: - QRScanFrameRenderer

/// Feeds the camera's frames to the sample-buffer layer, on the capture
/// queue that delivers them, unless the picture is frozen on a code.
///
/// Kept apart from `QRScanPreviewView` so the frames never enter the view,
/// which belongs to the main actor; the view only sets `pausesFrames` and
/// lays the layer out.
final class QRScanFrameRenderer: NSObject, DWCaptureSessionFrameDelegate {
    let displayLayer = AVSampleBufferDisplayLayer()

    /// Set on main, read on the capture queue.
    private let pauseLock = NSLock()
    private var _pausesFrames = false
    var pausesFrames: Bool {
        get { pauseLock.lock(); defer { pauseLock.unlock() }; return _pausesFrames }
        set { pauseLock.lock(); _pausesFrames = newValue; pauseLock.unlock() }
    }

    override init() {
        super.init()
        displayLayer.videoGravity = .resizeAspectFill
        displayLayer.opacity = 0.95
    }

    func didOutputSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard !pausesFrames else { return }

        if displayLayer.status == .failed {
            displayLayer.flush()
        }
        displayLayer.enqueue(sampleBuffer)
    }
}

// MARK: - QRScanPreview

/// `QRScanPreviewView` for SwiftUI. The view itself is owned by
/// `QRScanViewModel`, which connects the capture session to it once the
/// camera has started — so it is handed in, not created here.
struct QRScanPreview: UIViewRepresentable {
    let view: QRScanPreviewView

    func makeUIView(context: Context) -> QRScanPreviewView { view }
    func updateUIView(_ uiView: QRScanPreviewView, context: Context) { }
}
