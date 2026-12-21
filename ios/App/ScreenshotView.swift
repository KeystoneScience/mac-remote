import SwiftUI
import UIKit

struct ScreenshotView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var error: String?
    @State private var loading = false
    @State private var zoom: CGFloat = 1
    @GestureState private var pinch: CGFloat = 1

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                ZStack {
                    Color.black.ignoresSafeArea()
                    if let image {
                        ScrollView([.horizontal, .vertical], showsIndicators: false) {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFit()
                                .frame(width: geometry.size.width * min(max(zoom * pinch, 1), 5))
                        }
                        .defaultScrollAnchor(.center)
                        .gesture(
                            MagnifyGesture()
                                .updating($pinch) { value, state, _ in state = value.magnification }
                                .onEnded { value in zoom = min(max(zoom * value.magnification, 1), 5) }
                        )
                        .onTapGesture(count: 2) { withAnimation { zoom = zoom > 1 ? 1 : 2.5 } }
                    }
                    if loading, image == nil {
                        ProgressView("Capturing Mac screen…").tint(.white).foregroundStyle(.white)
                    }
                    if let error {
                        VStack(spacing: 12) {
                            Image(systemName: "rectangle.dashed.badge.record").font(.largeTitle)
                            Text(error).multilineTextAlignment(.center)
                        }
                        .foregroundStyle(.white)
                        .padding(24)
                        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 16))
                        .padding()
                    }
                }
            }
            .navigationTitle("Mac Screen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.black, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    if let image {
                        let shot = Image(uiImage: image)
                        ShareLink(item: shot, preview: SharePreview("Mac screenshot", image: shot))
                    }
                    Button { Task { await load() } } label: {
                        if loading { ProgressView() } else { Image(systemName: "arrow.clockwise") }
                    }
                    .disabled(loading)
                }
            }
            .task { await load() }
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let data = try await MacRemote.screenshot()
            guard let shot = UIImage(data: data) else { throw MacRemoteError.message("Couldn't read the screenshot.") }
            image = shot
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}
