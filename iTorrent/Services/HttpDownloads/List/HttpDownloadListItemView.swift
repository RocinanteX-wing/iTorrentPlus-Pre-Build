//
//  HttpDownloadListItemView.swift
//  iTorrent+
//
//  The list cell for an HTTP/HTTPS download. Same structure and registration as TorrentListItemView, plus a type badge
//  and the "Not encrypted" warning for plain http:// links.
//

import MvvmFoundation
import SwiftUI

struct HttpDownloadListItemView: MvvmSwiftUICellProtocol {
    typealias ViewModel = HttpDownloadListItemViewModel

    @ObservedObject var viewModel: HttpDownloadListItemViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(viewModel.title)
                .foregroundStyle(.primary)
                .font(.subheadline.weight(.semibold))
            HStack(spacing: 8) {
                Text("HTTP")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                if viewModel.isInsecure {
                    Label("Not encrypted", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.orange)
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(String(viewModel.progressText))
                    .foregroundStyle(Color.secondary)
                Text(String(viewModel.statusText))
                    .foregroundStyle(statusColor)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .font(.footnote)
            ProgressView(value: viewModel.progress)
        }
        // Without this the separator lines up with the text of the "Not encrypted" label, further in than other rows.
        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        .swipeActions {
            Button(role: .destructive) {
                viewModel.confirmRemove()
            } label: {
                Image(systemName: "trash")
            }
        }
    }

    private var statusColor: Color {
        switch viewModel.problem {
        case .none: return Color.secondary
        case .attention: return Color.orange
        case .failed: return Color.red
        }
    }

    static let registration: UICollectionView.CellRegistration<UICollectionViewListCell, ViewModel> = .init { cell, _, itemIdentifier in
        cell.contentConfiguration = UIHostingConfiguration {
            Self(viewModel: itemIdentifier)
        }

        var config: UIBackgroundConfiguration
        if #available(iOS 18.0, visionOS 2.0, *) {
            config = .listCell()
        } else {
            config = .listPlainCell()
        }

        config.backgroundColorTransformer = .init { color in
            guard !cell.isHighlighted, !cell.isSelected
            else { return color }

            return .clear
        }
        cell.backgroundConfiguration = config
        cell.accessories = [.disclosureIndicator(displayed: .whenNotEditing), .multiselect(displayed: .whenEditing)]
    }
}
