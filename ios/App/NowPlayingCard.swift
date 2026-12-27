import SwiftUI
import UIKit

struct NowPlayingCard: View {
    let info: NowPlayingDetail
    let fetchedAt: Date

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let data = info.artworkData, let image = UIImage(data: data) {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: "music.note")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.quaternary)
                }
            }
            .frame(width: 60, height: 60)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 3) {
                Text(info.title ?? "").font(.headline).lineLimit(1)
                if let artist = info.artist {
                    Text(artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                HStack(spacing: 4) {
                    Image(systemName: info.playing == true ? "play.fill" : "pause.fill")
                    Text(info.playing == true ? (info.app ?? "Playing") : "Paused\(info.app.map { " · \($0)" } ?? "")")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if let duration = info.duration, duration > 0 {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let running = info.playing == true ? context.date.timeIntervalSince(fetchedAt) : 0
                        ProgressView(value: min(duration, max(0, (info.elapsed ?? 0) + running)), total: duration)
                            .tint(.secondary)
                    }
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}
