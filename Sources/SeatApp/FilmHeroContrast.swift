import AppKit

/// A title, its supporting copy and the next section share the same colour
/// field. Adapt the sampled picture itself, never the pixels of the wordmark.
struct FilmHeroContrast: Equatable {
    let isLight: Bool
    let limit: Double
    let hasOpposingLetters: Bool

    init(isLight: Bool, ink: PosterCache.LogoInk? = nil) {
        self.isLight = ink.map { !$0.isLight } ?? isLight
        hasOpposingLetters = ink?.hasOpposingLetters == true
        if self.isLight {
            let minimum = ink?.fieldLimit ?? 0
            let brightness = minimum <= 0.0031308 ? 12.92 * minimum : 1.055 * pow(minimum, 1 / 2.4) - 0.055
            limit = max(DetailArtworkAppearance.minimumLightBrightness, brightness)
        } else {
            limit = min(DetailArtworkAppearance.maximumDarkLuminance, ink?.fieldLimit ?? 1)
        }
    }

    func color(_ sample: SeatChromeRGB) -> SeatChromeRGB {
        let brightness = 0.2126 * sample.red + 0.7152 * sample.green + 0.0722 * sample.blue
        if hasOpposingLetters {
            // At 4.5:1, black and white share only luminances 0.175...0.183.
            // Keep a little of the picture's chroma around sRGB 117/255,
            // accounting for the field's truncation to 8 bits per channel.
            func channel(_ value: Double) -> Double { 117.65 / 255 + (value - brightness) * 0.10 }
            return SeatChromeRGB(red: channel(sample.red), green: channel(sample.green), blue: channel(sample.blue))
        }
        if isLight {
            // A weighted sRGB floor also protects interpolated colours.
            guard brightness < limit else { return sample }
            let white = (limit - brightness) / (1 - brightness)
            return SeatChromeRGB(red: sample.red + (1 - sample.red) * white,
                                 green: sample.green + (1 - sample.green) * white,
                                 blue: sample.blue + (1 - sample.blue) * white)
        }
        // Preserve hue while keeping even pale parts under the luminance
        // ceiling. Open near-black areas only as far as the ink allows.
        let dark = sample.limitingLuminance(to: limit)
        let floor = 0.095 * max(0, 1 - max(dark.red, dark.green, dark.blue) / 0.32)
        guard floor > 0 else { return dark }
        return SeatChromeRGB(red: dark.red + floor, green: dark.green + floor, blue: dark.blue + floor)
            .limitingLuminance(to: limit)
    }
}

/// The same picture can temporarily have two different wordmarks when
/// Detail supplies a new logo tag before the upgraded picture arrives.
final class FilmHeroPalette: Equatable {
    private let samples: ArtworkColorSamples
    let original: DetailArtworkAppearance
    @MainActor private var prepared: [(contrast: FilmHeroContrast, field: DetailArtworkAppearance)] = []

    init(samples: ArtworkColorSamples, original: DetailArtworkAppearance) {
        self.samples = samples
        self.original = original
    }
    static func == (lhs: FilmHeroPalette, rhs: FilmHeroPalette) -> Bool { lhs === rhs }

    @MainActor func reading(_ appearance: DetailArtworkAppearance, contrast: FilmHeroContrast) -> DetailArtworkAppearance {
        var result = original
        if contrast != FilmHeroContrast(isLight: original.isLight) {
            if let cached = prepared.first(where: { $0.contrast == contrast }) {
                result = cached.field
            } else {
                guard let image = samples.image(mapping: contrast.color) else { return appearance }
                let text = FilmHeroContrast(isLight: contrast.isLight)
                result = DetailArtworkAppearance(colorField: image, isLight: contrast.isLight,
                    titleBand: samples.titleBand(darkInk: contrast.isLight), heroHeading: contrast.color(samples.headingColor))
                if text != contrast {
                    result.supportingField = original.isLight == contrast.isLight
                        ? original.colorField : samples.image(mapping: text.color)
                }
                // Cache the value before attaching this palette, so the two
                // small prepared images cannot keep their owner alive.
                if prepared.count == 2 { prepared.removeFirst() }
                prepared.append((contrast, result))
            }
        }
        result.blurredBackground = appearance.blurredBackground
        result.heroPalette = self
        return result
    }
}
