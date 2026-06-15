import SwiftData
import SwiftUI

/// The user's REAL scanned collection — grid backed by SwiftData.
/// Lives inside ProfileView as the "MY SCANS" section; feed/grid use the
/// rectified still (never a live 3D instance — CLAUDE.md rule).
struct MyScansSection: View {
    @Query(sort: \CardEntity.createdAt, order: .reverse)
    private var entities: [CardEntity]

    let onSelect: (CardEntity) -> Void

    private let columns = [
        GridItem(.flexible(), spacing: 4),
        GridItem(.flexible(), spacing: 4),
        GridItem(.flexible(), spacing: 4)
    ]

    var body: some View {
        if !self.entities.isEmpty {
            VStack(alignment: .leading, spacing: Spacing.m) {
                HStack(spacing: Spacing.s) {
                    EyebrowText("MY SCANS", color: .nobleOrange)
                    NoblePill("\(self.entities.count)", style: .filledOrange, size: 9)
                    Spacer()
                }
                .padding(.horizontal, Spacing.xl)

                LazyVGrid(columns: self.columns, spacing: 4) {
                    ForEach(self.entities) { entity in
                        ScanThumbnail(entity: entity)
                            .onTapGesture {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                self.onSelect(entity)
                            }
                    }
                }
                .padding(.horizontal, Spacing.xl)
            }
            .padding(.bottom, Spacing.l)
        }
    }
}

private struct ScanThumbnail: View {
    let entity: CardEntity

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            if let image = CardStore.loadImage(relativePath: entity.rectifiedFrontPath) {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(5.0 / 7.0, contentMode: .fill)
            } else {
                Rectangle()
                    .fill(Color.nobleSurface)
                    .aspectRatio(5.0 / 7.0, contentMode: .fill)
                    .overlay {
                        Image(systemName: "photo")
                            .foregroundStyle(Color.nobleMuted)
                    }
            }

            NoblePill("3D", style: .filledYellow, size: 8)
                .padding(6)
        }
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}
