import SwiftUI

/// What the journal takes on this iPhone, as one bar, and the two ways to give some back.
/// Both are asked for, never automatic the first time. See ADR-026.
struct StorageView: View {
    let storage: StorageCoordinator
    @State private var confirmingShrink = false
    @State private var confirmingCleanup = false

    private struct Slice: Identifiable {
        let id: String
        let label: String
        let detail: String?
        let bytes: Int
        let color: Color
        let symbol: String
    }

    var body: some View {
        List {
            Section {
                if let usage = storage.usage {
                    summary(usage)
                } else {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Measuring\u{2026}").foregroundStyle(Brand.muted)
                    }
                }
            }

            videosSection

            if let usage = storage.usage, usage.importCopies > 0 || storage.cleaning != .idle {
                importCopiesSection(usage)
            }
        }
        .scrollContentBackground(.hidden)
        .background(Brand.ground)
        .navigationTitle("Storage")
        .navigationBarTitleDisplayMode(.inline)
        .task { await storage.measure() }
    }

    // MARK: - Summary

    private func slices(_ usage: StorageCoordinator.Usage) -> [Slice] {
        [
            Slice(id: "videos", label: "Videos", detail: count(usage.videoCount, "video"), bytes: usage.videos,
                  color: Brand.Mode.video, symbol: "video.fill"),
            Slice(id: "photos", label: "Photos", detail: count(usage.photoCount, "photo"), bytes: usage.photos,
                  color: Brand.Mode.photo, symbol: "photo.fill"),
            Slice(id: "recordings", label: "Recordings", detail: nil, bytes: usage.recordings,
                  color: Brand.Mode.voice, symbol: "waveform"),
            Slice(id: "copies", label: "Import folder in Files", detail: count(usage.importCopyCount, "photo or video", "photos and videos"), bytes: usage.importCopies,
                  color: Brand.Mode.extra, symbol: "doc.on.doc.fill"),
            Slice(id: "other", label: "Search and entries", detail: nil, bytes: usage.other,
                  color: Color(uiColor: .systemGray), symbol: "magnifyingglass"),
        ].filter { $0.bytes > 0 }
    }

    private func summary(_ usage: StorageCoordinator.Usage) -> some View {
        let parts = slices(usage)
        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(StorageCoordinator.size(usage.total))
                    .font(Type.display(30, .bold))
                    .foregroundStyle(Brand.ink)
                    .contentTransition(.numericText())
                Text("used by DumpNotes on this iPhone")
                    .font(Type.caption(13))
                    .foregroundStyle(Brand.muted)
            }
            GeometryReader { geometry in
                HStack(spacing: 2) {
                    ForEach(parts) { part in
                        part.color
                            .frame(width: max(3, geometry.size.width * CGFloat(part.bytes) / CGFloat(max(usage.total, 1)) - 2))
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 5))
            }
            .frame(height: 14)
            .animation(.easeInOut(duration: 0.4), value: usage)

            VStack(spacing: 10) {
                ForEach(parts) { part in
                    HStack(spacing: 10) {
                        Image(systemName: part.symbol)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 24, height: 24)
                            .background(part.color, in: RoundedRectangle(cornerRadius: 6))
                        VStack(alignment: .leading, spacing: 0) {
                            Text(part.label).font(Type.label(15, .medium)).foregroundStyle(Brand.ink)
                            if let detail = part.detail {
                                Text(detail).font(Type.caption(12)).foregroundStyle(Brand.muted)
                            }
                        }
                        Spacer()
                        Text(StorageCoordinator.size(part.bytes))
                            .font(Type.label(15, .medium))
                            .monospacedDigit()
                            .foregroundStyle(Brand.muted)
                    }
                }
            }
        }
        .padding(.vertical, 6)
    }

    // MARK: - Videos

    @ViewBuilder
    private var videosSection: some View {
        Section {
            switch storage.shrinking {
            case .idle:
                if storage.videosToCheck > 0 {
                    Button {
                        confirmingShrink = true
                    } label: {
                        Label("Shrink \(storage.videosToCheck.formatted()) \(storage.videosToCheck == 1 ? "video" : "videos")",
                              systemImage: "arrow.down.right.and.arrow.up.left")
                    }
                    .disabled(storage.isWorking)
                    .confirmationDialog("Shrink your videos?", isPresented: $confirmingShrink, titleVisibility: .visible) {
                        Button("Shrink videos") { Task { await storage.shrinkAll() } }
                    } message: {
                        Text("Each video is saved again at 1080p, replacing the full-size original once the smaller copy has been checked. Videos already in your Photos library stay there at full size.")
                    }
                } else {
                    Label("Videos are already compact", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(Brand.reached)
                }
            case .running(let done, let total, let freed):
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView(value: Double(done), total: Double(max(total, 1)))
                    Text("\(done.formatted()) of \(total.formatted()) videos \u{00B7} \(StorageCoordinator.size(freed)) freed")
                        .font(Type.caption(13))
                        .monospacedDigit()
                        .foregroundStyle(Brand.muted)
                }
                Button("Stop", role: .destructive) { storage.stop() }
            case .finished(let shrunk, let freed, let interrupted):
                Label(shrunk == 0 ? (interrupted ? "Couldn\u{2019}t shrink videos just now" : "Nothing needed shrinking")
                      : "Freed \(StorageCoordinator.size(freed)) from \(shrunk.formatted()) \(shrunk == 1 ? "video" : "videos")",
                      systemImage: interrupted ? "pause.circle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(interrupted ? Brand.waiting : Brand.reached)
                if interrupted {
                    Text("It paused when videos couldn\u{2019}t be saved again, which happens when iPhone stops it in the background. Every video is as it was. Tap below with DumpNotes open to carry on.")
                        .font(Type.caption(13))
                        .foregroundStyle(Brand.muted)
                }
                if storage.videosToCheck > 0 {
                    Button("Shrink the rest (\(storage.videosToCheck.formatted()))") { Task { await storage.shrinkAll() } }
                }
            }
        } header: {
            Text("Videos")
        } footer: {
            switch storage.shrinking {
            case .running:
                Text("Keep DumpNotes open and your iPhone plugged in. It can take an hour or more, and the screen stays on until it\u{2019}s done.")
            default:
                Text("Videos were kept exactly as your camera recorded them, often in 4K. Saving them at 1080p, the size iPhone records by default, often frees most of their space. New videos are shrunk as they arrive once you've done this.")
            }
        }
    }

    // MARK: - Import copies

    @ViewBuilder
    private func importCopiesSection(_ usage: StorageCoordinator.Usage) -> some View {
        Section {
            switch storage.cleaning {
            case .idle:
                Button(role: .destructive) {
                    confirmingCleanup = true
                } label: {
                    Label("Remove import copies", systemImage: "doc.on.doc")
                }
                .disabled(storage.isWorking)
                .confirmationDialog("Remove import copies?", isPresented: $confirmingCleanup, titleVisibility: .visible) {
                    Button("Remove copies", role: .destructive) { Task { await storage.removeImportCopies() } }
                } message: {
                    Text("Only files with an identical copy in your journal are removed. Your entries and their photos aren\u{2019}t touched.")
                }
            case .checking(let done, let total):
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView(value: Double(done), total: Double(max(total, 1)))
                    Text("Checking \(done.formatted()) of \(total.formatted()) files")
                        .font(Type.caption(13))
                        .monospacedDigit()
                        .foregroundStyle(Brand.muted)
                }
            case .finished(let files, let bytes, let kept):
                Label("Removed \(files.formatted()) \(files == 1 ? "copy" : "copies"), \(StorageCoordinator.size(bytes))",
                      systemImage: "checkmark.circle.fill")
                    .foregroundStyle(Brand.reached)
                if kept > 0 {
                    Text("\(kept.formatted()) \(kept == 1 ? "file has" : "files have") no copy in your journal, so \(kept == 1 ? "it stays" : "they stay").")
                        .font(Type.caption(13))
                        .foregroundStyle(Brand.muted)
                }
            }
        } header: {
            Text("Import copies")
        } footer: {
            Text("The journal folder copied in over the cable is still in Files, under On My iPhone \u{203A} DumpNotes, after its photos and videos were imported. Because iPhone can share space between identical files, removing them may free less than \(StorageCoordinator.size(usage.importCopies)).")
        }
    }

    private func count(_ n: Int, _ noun: String, _ plural: String? = nil) -> String? {
        n == 0 ? nil : "\(n.formatted()) \(n == 1 ? noun : plural ?? noun + "s")"
    }
}
