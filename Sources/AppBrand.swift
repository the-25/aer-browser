import SwiftUI

extension AppBrand {
    @MainActor private static let images: [String: NSImage] = {
        var result = [String: NSImage]()
        for bird in Bird.allCases {
            for palette in Palette.allCases {
                let brand = AppBrand(bird: bird, palette: palette)
                let resource = brand == AppBrand() ? "aer-icon" : brand.name
                if let url = Bundle.main.url(forResource: resource, withExtension: "svg") {
                    result[brand.name] = NSImage(contentsOf: url)
                }
            }
        }
        return result
    }()

    @MainActor var image: NSImage? { Self.images[name] }

    @MainActor func applyDockIcon() {
        guard let image else {
            NSApp.applicationIconImage = nil
            return
        }
        // Match the optical inset of the bundled macOS icon.
        NSApp.applicationIconImage = NSImage(size: NSSize(width: 512, height: 512), flipped: false) { rect in
            let shadow = NSShadow()
            shadow.shadowBlurRadius = 17
            shadow.shadowOffset = NSSize(width: 0, height: -11)
            shadow.shadowColor = .black.withAlphaComponent(0.34)
            shadow.set()
            image.draw(in: rect.insetBy(dx: 49, dy: 49))
            return true
        }
    }
}

struct AppIconPicker: View {
    @AppStorage(AppBrand.key) private var selection = AppBrand().name

    private func select(_ brand: AppBrand) {
        selection = brand.name
        brand.applyDockIcon()
    }

    var body: some View {
        let current = AppBrand.resolve(selection)
        HStack(spacing: 10) {
            Picker(AerL10n.string("Icon color"), selection: Binding(
                get: { current.palette },
                set: { select(AppBrand(bird: current.bird, palette: $0)) }
            )) {
                ForEach(AppBrand.Palette.allCases, id: \.self) { palette in
                    Text(AerL10n.string(palette.title)).tag(palette)
                }
            }
            .labelsHidden()
            .accessibilityIdentifier("aer-icon-palette")
            ForEach(AppBrand.Bird.allCases, id: \.self) { bird in
                let option = AppBrand(bird: bird, palette: current.palette)
                let selected = current == option
                Button { select(option) } label: {
                    if let image = option.image {
                        Image(nsImage: image).resizable().frame(width: 38, height: 38)
                            .padding(3)
                            .overlay(RoundedRectangle(cornerRadius: 11)
                                .strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 2))
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AerL10n.string(bird.title))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help(AerL10n.string(bird.title))
            }
        }
    }
}
