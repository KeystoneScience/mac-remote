import Observation
import SwiftUI
import UIKit

/// Live view of the Mac's built-in camera. The Mac runs the camera only while this is open
/// (its green camera light shows it's on).
struct CameraView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var stream = MJPEGStream()

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let image = stream.image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                }
                if stream.image == nil, stream.error == nil {
                    ProgressView("Starting Mac camera…")
                        .tint(.white)
                        .foregroundStyle(.white)
                }
                if let error = stream.error {
                    VStack(spacing: 12) {
                        Image(systemName: "video.slash.fill").font(.largeTitle)
                        Text(error).multilineTextAlignment(.center)
                        Button("Try again") { stream.start() }
                            .buttonStyle(.borderedProminent)
                    }
                    .foregroundStyle(.white)
                    .padding(24)
                    .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 16))
                    .padding()
                }
            }
            .overlay(alignment: .bottom) {
                if stream.image != nil, stream.error == nil {
                    Label("Live · \(stream.fps) fps", systemImage: "circle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.red.opacity(0.8), in: Capsule())
                        .padding(.bottom, 16)
                }
            }
            .navigationTitle("Mac Webcam")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.black, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                if let image = stream.image {
                    ToolbarItem(placement: .primaryAction) {
                        let frame = Image(uiImage: image)
                        ShareLink(item: frame, preview: SharePreview("Mac webcam", image: frame))
                    }
                }
            }
        }
        .onAppear { stream.start() }
        .onDisappear { stream.stop() }
    }
}

/// Reads the Mac's multipart/x-mixed-replace JPEG stream.
@Observable
final class MJPEGStream: NSObject, URLSessionDataDelegate {
    private(set) var image: UIImage?
    private(set) var error: String?
    private(set) var fps = 0

    // Delegate-queue state.
    @ObservationIgnored private var session: URLSession?
    @ObservationIgnored private var buffer = Data()
    @ObservationIgnored private var errorBody = Data()
    @ObservationIgnored private var statusCode = 0
    @ObservationIgnored private var frameTimes: [Date] = []

    func start() {
        stop()
        error = nil
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15   // max gap between frames
        config.timeoutIntervalForResource = 60 * 60
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
        self.session = session
        session.dataTask(with: MacRemote.makeRequest("camera/stream", timeout: 15)).resume()
    }

    func stop() {
        session?.invalidateAndCancel()
        session = nil
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        buffer = Data()
        errorBody = Data()
        frameTimes = []
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard statusCode == 200 else {
            errorBody.append(data)
            return
        }
        buffer.append(data)
        parseFrames()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if (error as? URLError)?.code == .cancelled { return }
        let message: String
        if statusCode != 200, statusCode != 0 {
            message = MacRemote.errorMessage(code: statusCode, body: errorBody)
        } else if let error {
            message = MacRemote.describe(error)
        } else {
            message = "The stream ended."
        }
        DispatchQueue.main.async { self.error = message }
    }

    /// Each part: "--frame\r\nContent-Type: image/jpeg\r\nContent-Length: N\r\n\r\n<N bytes>\r\n"
    private func parseFrames() {
        let separator = Data("\r\n\r\n".utf8)
        var latest: UIImage?
        while let headerEnd = buffer.range(of: separator) {
            let header = String(decoding: buffer[buffer.startIndex..<headerEnd.lowerBound], as: UTF8.self)
            guard let lengthLine = header.split(separator: "\r\n").first(where: {
                $0.lowercased().hasPrefix("content-length:")
            }), let length = Int(lengthLine.split(separator: ":")[1].trimmingCharacters(in: .whitespaces))
            else {
                buffer.removeSubrange(buffer.startIndex..<headerEnd.upperBound)
                continue
            }
            let start = headerEnd.upperBound
            guard buffer.endIndex - start >= length else { break }
            latest = UIImage(data: buffer[start..<(start + length)]) ?? latest
            buffer.removeSubrange(buffer.startIndex..<(start + length))
            frameTimes.append(Date())
        }
        if buffer.count > 8_000_000 { buffer = Data() }  // garbage guard
        guard let latest else { return }
        let now = Date()
        frameTimes.removeAll { now.timeIntervalSince($0) > 1 }
        let fps = frameTimes.count
        DispatchQueue.main.async {
            self.image = latest
            self.fps = fps
            self.error = nil
        }
    }
}
