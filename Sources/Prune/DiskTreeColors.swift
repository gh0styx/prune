import SwiftUI

extension NodeKind {
    var color: Color {
        switch self {
        case .folder: Theme.blue
        case .app, .bundle: Theme.violet
        case .video, .audio, .image: Theme.pink
        case .archive, .diskImage: Theme.amber
        case .code: Theme.teal
        case .document: Theme.cyan
        case .other, .smallFiles, .system: Theme.gray
        }
    }

    private static let mapPalette: [Color] = [Theme.blue, Theme.violet, Theme.teal, Theme.amber, Theme.pink, Theme.cyan, Theme.green, Theme.red]

    /// The map and list share the original sibling index, regardless of file type.
    func tint(_ index: Int) -> Color {
        let palette = Self.mapPalette
        let base = palette[index % palette.count]
        let cycle = (index / palette.count) % 6
        guard cycle > 0 else { return base }
        let alternate = palette[(index + 1) % palette.count]
        return base.mix(with: alternate, by: Double(cycle) / 7)
    }
}
