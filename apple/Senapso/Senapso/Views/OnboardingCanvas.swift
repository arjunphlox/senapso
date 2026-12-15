import SwiftUI
import ImageIO

/// The right side of onboarding (the top on iPhone): a small canvas of demo saves around
/// the Senapso card, showing what each step says (Arjun, Dec 15 2026).
/// 1. The library, zoomed in on the card.  2. Empty, waiting for a folder (then the real count).
/// 3. Three saves fly onto the card one by one, the count ticks up, then the canvas zooms
///    out to show them among the rest; it repeats.  4. The card waits for your own drop.
/// 5. Zoomed out, as the panel slides away.
/// The demo pictures are drawn by `SampleCoverGenerator` (code, no files) and are never
/// written to any folder or the store. With Reduce Motion nothing flies or zooms.
struct OnboardingCanvas: View {
    let step: Int
    /// The real library's count (step 2 on), for the card.
    let libraryCount: Int
    let stacked: Bool
    var dropTargeted = false
    var firstSave = false

    @Environment(\.appTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var zoom: CGFloat = 0.62
    /// How many demo saves are on the canvas (in placing order).
    @State private var shown = OnboardingDemo.covers.count
    @State private var count = OnboardingDemo.covers.count
    /// The save flying onto the card right now, and how far along it is (0 to 1).
    @State private var flying: Int?
    @State private var flyT: CGFloat = 0
    @State private var loop: Task<Void, Never>?

    private var columns: Int { stacked ? 4 : 6 }

    var body: some View {
        GeometryReader { geo in
            let world = OnboardingDemo.layout(columns: columns)
            // Centre the world on the Senapso card, so zooming keeps the card in place.
            let card = world.card
            ZStack(alignment: .topLeading) {
                ForEach(world.placed.indices, id: \.self) { i in
                    let p = world.placed[i]
                    OnboardingDemoCover(image: OnboardingDemo.covers[p.cover].image)
                        .frame(width: p.rect.width, height: p.rect.height)
                        .position(x: p.rect.midX, y: p.rect.midY)
                        .opacity(i < shown ? 1 : 0)
                        .scaleEffect(i < shown ? 1 : 0.9)
                }
                // The demo steps (1, 3, 5) count the demo saves; 2 and 4 count the real library.
                OnboardingSenapsoCard(count: step == 1 || step == 3 ? libraryCount : count,
                                      waiting: step == 3 && !firstSave,
                                      targeted: dropTargeted)
                    .frame(width: card.width, height: card.height)
                    .position(x: card.midX, y: card.midY)
            }
            .frame(width: world.size.width, height: world.size.height, alignment: .topLeading)
            .scaleEffect(zoom, anchor: UnitPoint(x: card.midX / world.size.width, y: card.midY / world.size.height))
            .offset(x: geo.size.width / 2 - card.midX, y: geo.size.height / 2 - card.midY)
            .overlay(alignment: .topLeading) {
                if let f = flying {
                    // From the right edge to the card's middle, shrinking into it.
                    let from = CGPoint(x: geo.size.width * 0.86, y: geo.size.height * (0.22 + 0.24 * CGFloat(f)))
                    let to = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
                    OnboardingDemoCover(image: OnboardingDemo.flyers[f].image)
                        .frame(width: 120, height: 150)
                        .shadow(color: .black.opacity(0.45), radius: 18, y: 10)
                        .scaleEffect(1 - 0.85 * flyT)
                        .rotationEffect(.degrees(6 * (1 - flyT)))
                        .opacity(flyT > 0.9 ? 0 : 1)
                        .position(x: from.x + (to.x - from.x) * flyT, y: from.y + (to.y - from.y) * flyT)
                }
            }
        }
        .background(theme.background)
        .onAppear { apply(step) }
        .onChange(of: step) { _, s in apply(s) }
        .onDisappear { loop?.cancel() }
    }

    private func animate(_ seconds: Double, _ change: () -> Void) {
        if reduceMotion { change() } else { withAnimation(.smooth(duration: seconds), change) }
    }

    private func apply(_ s: Int) {
        loop?.cancel(); loop = nil
        flying = nil; flyT = 0
        let all = OnboardingDemo.covers.count
        switch s {
        case 0: animate(0.9) { zoom = 0.62; shown = all; count = all }
        case 1: animate(0.9) { zoom = 0.8; shown = 0 }
        case 2:
            if reduceMotion { zoom = 0.5; shown = all; count = all; return }
            loop = Task { @MainActor in await saveLoop() }
        case 3: animate(0.9) { zoom = 0.85; shown = 0 }
        default: animate(1.2) { zoom = 0.5; shown = all; count = all }
        }
    }

    /// Step 3's demo: three saves land on the card, then the canvas zooms out. Repeats.
    private func saveLoop() async {
        let all = OnboardingDemo.covers.count
        while !Task.isCancelled {
            animate(0.6) { zoom = 1; shown = 0; count = 0 }
            try? await Task.sleep(for: .milliseconds(700))
            for f in OnboardingDemo.flyers.indices {
                guard !Task.isCancelled else { return }
                flyT = 0; flying = f
                try? await Task.sleep(for: .milliseconds(50))
                withAnimation(.easeInOut(duration: 1.0)) { flyT = 1 }
                try? await Task.sleep(for: .milliseconds(1000))
                guard !Task.isCancelled else { return }
                flying = nil
                withAnimation(.smooth(duration: 0.3)) { count += 1; shown += 1 }
                try? await Task.sleep(for: .milliseconds(350))
            }
            guard !Task.isCancelled else { return }
            // Zoom out: the new saves among the rest of the library.
            withAnimation(.smooth(duration: 1.2)) { zoom = 0.45; shown = all; count = all }
            try? await Task.sleep(for: .milliseconds(3600))
        }
    }
}

/// The Senapso card as the canvas draws it (`TimeGridView.drawSenapsoTitle`, Figma "Senapso
/// Card" 135:93): the accent with its own ink, the count top-left, a tagline top-right, the
/// dotted wordmark across the bottom at the full inner width. Card units: 200 across the
/// longer side, padding 6, text 4.8.
struct OnboardingSenapsoCard: View {
    let count: Int
    /// "Try it": a dashed line inside the card says drop here.
    var waiting = false
    var targeted = false
    @Environment(\.appTheme) private var theme

    var body: some View {
        GeometryReader { geo in
            let u = max(geo.size.width, geo.size.height) / 200
            let ink = theme.accentContrast
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 6 * u, style: .continuous).fill(theme.accentColor)
                if waiting || targeted {
                    RoundedRectangle(cornerRadius: 4 * u, style: .continuous)
                        .strokeBorder(ink.opacity(targeted ? 0.9 : 0.5), style: StrokeStyle(lineWidth: max(1.5, 0.6 * u), dash: [3 * u, 2 * u]))
                        .padding(3 * u)
                }
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .top) {
                        Text("\(count)").contentTransition(.numericText())
                        Spacer(minLength: 4)
                        Text(waiting || targeted ? "Drop here" : "Think in constellations")
                    }
                    .font(.karst(size: max(9, 4.8 * u)))
                    .foregroundStyle(ink)
                    Spacer(minLength: 0)
                    let w = geo.size.width - 12 * u
                    SenapsoWordmark()
                        .fill(ink)
                        .frame(width: w, height: w * SenapsoWordmark.aspect)
                }
                .padding(6 * u)
            }
            .scaleEffect(targeted ? 1.03 : 1)
            .animation(.smooth(duration: 0.25), value: targeted)
        }
    }
}

/// One demo save: its picture, cropped to the card.
struct OnboardingDemoCover: View {
    let image: CGImage?
    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 2).resizable().scaledToFill()
            } else {
                Color.gray.opacity(0.3)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

/// The demo library: generated pictures, laid out once per column count.
@MainActor
enum OnboardingDemo {
    struct Cover { let image: CGImage?; let aspect: CGFloat }
    struct Placed { let cover: Int; let rect: CGRect }
    struct World { let placed: [Placed]; let card: CGRect; let size: CGSize }

    static let column: CGFloat = 160
    static let gap: CGFloat = 14

    /// The saves around the card, and the three that fly in (step 3).
    static let covers: [Cover] = (0..<22).map { make(seed: $0 * 7919 + 13) }
    static let flyers: [Cover] = (0..<3).map { make(seed: $0 * 104_729 + 71) }

    private static func make(seed: Int) -> Cover {
        guard let c = SampleCoverGenerator.cover(seed: seed, width: 320),
              let src = CGImageSourceCreateWithData(c.data as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return Cover(image: nil, aspect: 1) }
        return Cover(image: img, aspect: CGFloat(c.width) / CGFloat(max(1, c.height)))
    }

    private static var cache: [Int: World] = [:]

    /// A masonry: one row of saves, the card over the middle two columns (Figma's 378 x 666
    /// shape), then the rest into the shortest column first. The canvas reveals saves in
    /// this order, so the first few always sit nearest the card.
    static func layout(columns: Int) -> World {
        if let w = cache[columns] { return w }
        var heights = [CGFloat](repeating: 0, count: columns)
        var placed: [Placed] = []
        func put(_ i: Int, col: Int) {
            let h = column / covers[i].aspect
            placed.append(Placed(cover: i, rect: CGRect(x: CGFloat(col) * (column + gap), y: heights[col], width: column, height: h)))
            heights[col] += h + gap
        }
        var next = 0
        for col in 0..<columns where next < covers.count { put(next, col: col); next += 1 }
        let c0 = columns / 2 - 1
        let top = max(heights[c0], heights[c0 + 1])
        let cardW = column * 2 + gap
        let card = CGRect(x: CGFloat(c0) * (column + gap), y: top, width: cardW, height: cardW * 666 / 378)
        heights[c0] = card.maxY + gap; heights[c0 + 1] = card.maxY + gap
        while next < covers.count {
            let col = heights.indices.min { heights[$0] < heights[$1] } ?? 0
            put(next, col: col); next += 1
        }
        // Nearest the card first.
        placed.sort { hypot($0.rect.midX - card.midX, $0.rect.midY - card.midY) < hypot($1.rect.midX - card.midX, $1.rect.midY - card.midY) }
        let world = World(placed: placed, card: card,
                          size: CGSize(width: CGFloat(columns) * (column + gap) - gap, height: (heights.max() ?? 0) - gap))
        cache[columns] = world
        return world
    }
}
