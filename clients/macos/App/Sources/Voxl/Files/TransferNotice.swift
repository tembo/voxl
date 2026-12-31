import SwiftUI
import VoxlKit

/// Says quietly what's on its way, and how the last transfer ended.
struct TransferNotice: View {
    let transfers: Transfers
    let directions: Set<Transfers.Direction>
    /// Leaves more of a small window to the name.
    var isCompact = false

    var body: some View {
        if let job = transfers.current(directions) {
            HStack(spacing: 10) {
                Image(systemName: symbol(job)).accessibilityHidden(true)
                switch job.phase {
                case .waiting, .running:
                    Text(title(job)).lineLimit(1).truncationMode(.middle)
                    TransferProgress(job: job, isCompact: isCompact)
                case .done(let message, let file):
                    Text(message).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    if let file {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }.controlSize(.small)
                    }
                case .failed(let message):
                    Text(message).lineLimit(4).fixedSize(horizontal: false, vertical: true)
                }
                Button(job.isActive ? "Cancel" : "Dismiss", systemImage: "xmark.circle.fill") { transfers.cancel(job) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help(job.isActive ? "Cancel" : "Dismiss")
                    .accessibilityLabel(job.isActive ? "Cancel" : "Dismiss")
            }
            .font(.callout)
        }
    }

    private func symbol(_ job: Transfers.Job) -> String {
        switch job.phase {
        case .waiting, .running: job.direction == .upload ? "arrow.up.circle" : "arrow.down.circle"
        case .done: "checkmark.circle"
        case .failed: "exclamationmark.triangle"
        }
    }

    private func title(_ job: Transfers.Job) -> String {
        let more = transfers.waiting(behind: job)
        return (job.direction == .upload ? "Sending \(job.title)" : "Saving “\(job.title)”") + (more > 0 ? " and \(more) more" : "")
    }
}

/// Looks at the numbers a few times a second, however fast they change.
private struct TransferProgress: View {
    let job: Transfers.Job
    let isCompact: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            let done = job.meter.done.formatted(.byteCount(style: .file))
            HStack(spacing: 10) {
                if job.phase == .running, let fraction = job.meter.fraction, let total = job.meter.total {
                    ProgressView(value: fraction).frame(width: isCompact ? 60 : 110)
                    Text("\(Int(fraction * 100))%" + (isCompact ? "" : " of \(total.formatted(.byteCount(style: .file)))"))
                } else {
                    ProgressView().controlSize(.small)
                    if job.phase == .running { Text(done) }
                }
            }
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .fixedSize()
        }
    }
}

/// Over a machine's picture: the notice, and a thin line around the picture while files are
/// dragged over it.
struct TransferOverlay: View {
    let session: MachineSession
    let model: AppModel

    var body: some View {
        let transfers = session.transfers
        ZStack(alignment: .bottom) {
            if let hint = transfers.dropHint {
                RoundedRectangle(cornerRadius: MainWindow.cornerRadius, style: .continuous)
                    .strokeBorder(Color(white: 0.88), lineWidth: 2)
                    .allowsHitTesting(false)
                capsule { Text(hint) }.allowsHitTesting(false)
            } else if transfers.current(directions) != nil {
                capsule { TransferNotice(transfers: transfers, directions: directions) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }

    /// The Files panel shows downloads itself while it's open.
    private var directions: Set<Transfers.Direction> { model.isShowingFiles ? [.upload] : [.upload, .download] }

    private func capsule(@ViewBuilder _ content: () -> some View) -> some View {
        content()
            .font(.callout.weight(.medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 17, style: .continuous))
            .frame(maxWidth: 560)
            .padding(16)
    }
}
