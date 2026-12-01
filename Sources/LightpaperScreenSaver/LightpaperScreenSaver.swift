import AppKit
import ImageIO
import ScreenSaver
import SQLite3
import Vision

private enum SourceKind: Sendable {
    case original
    case preview
}

private struct SourceDirectory: Sendable {
    let source: SourceKind
    let directory: URL
}

private struct TileItem: Sendable {
    let url: URL
    let pixelWidth: Int
    let pixelHeight: Int
    /// Capture time as `yyyyMMddHHmmss` (see `PhotoTimeline.times`); nil for photos
    /// drawn from the whole-library fallback pool, which has no dates.
    var captured: Int64? = nil
}

private final class CachedCGImage {
    let image: CGImage

    init(_ image: CGImage) {
        self.image = image
    }
}

private struct SkylineSegment {
    var x: CGFloat
    var y: CGFloat
    var width: CGFloat

    var maxX: CGFloat {
        x + width
    }
}

private let defaultImageLimit = 6000
private let previewImageLimit = 500
// Admits 640px renditions while still excluding the tiny 320px thumbnails.
private let minimumTileLongEdge = 560

// Photos sampled for one screen when there is no dated catalog and screens are
// drawn from the whole library at random.
private let photosPerScreen = 140
// The most photos of the timeline one screen walks through. A screen normally
// stops much sooner, once `keptTilesPerScreen` distinct photos have turned up;
// this bound only matters in a long burst of near-identical frames, which a
// screen then steps over in one go rather than stalling on.
private let sampleCandidateLimit = 240

// How many distinct photos (after near-duplicate removal) one screen of the story
// covers at most; the layout shows about `preferredPhotosPerScreen` of them, spread
// across the stretch, and the next screen carries on right after it. So this sets
// the pace of the story: on a real library a screen covers a day or a few of a
// trip, a busy day takes a few screens, and a quiet season is summarised in one.
// It is also the layout's choice — every row is filled from its own slice of
// these — so fewer would mean more cropping, and more would skip ever larger parts
// of the story (30 → 60 gains under one point of layout score while halving the
// share of the story shown). Vision analysis, the most expensive thing the saver
// does, walks only as far as it takes to find these.
private let keptTilesPerScreen = 30

// How many recently told months to remember, so a new story doesn't start where
// one has just been. Every month a story passes through is recorded, and a new
// story starts in a month picked at random from the rest; persisted, so it
// survives the view churn and process restarts of the screen-saver host.
private let recentMonthMemory = 40

// A story the saver was telling is picked up where it left off when the saver
// comes back within this long — a display waking, the host recreating its views,
// a second display joining — so the timeline carries on. After a longer break the
// next session tells a new story from a new random month.
private let storyResumeWindow: TimeInterval = 30 * 60

// A story ends at a natural pause: once it has run for `storyMinimumScreens`
// screens (~3 minutes), at the first gap in the photos of at least
// `storyBreakGap` — the end of a trip, a quiet spell — and the next story begins
// in another year. The gap it waits for halves with every `storyBreakHalving`
// further screens, so a story through a busy stretch still ends within ~15
// minutes, at a night's pause rather than mid-afternoon. Bounded stories also keep
// every year in rotation: an open-ended story always runs on into the recent
// years, which would then fill most of the screen time.
private let storyMinimumScreens = 12
private let storyBreakGap: Int64 = 7 * 86_400
private let storyBreakHalving = 6.0

// A screen is a page of the story, and a page ends at a pause of more than
// `pageBreakGap` in the photos once it has `pageMinimumPhotos` distinct photos to
// lay out — so a trip doesn't share a page with whatever came weeks later, while
// the sparse photos of a quiet season still do.
private let pageBreakGap: Int64 = 3 * 86_400
private let pageMinimumPhotos = 16
// The last page of a story stops at the pause that ends it once it has this many
// photos — about a screen's worth; with fewer, the story reads on past that pause.
private let lastPageMinimumPhotos = 10

// Only previews whose long edge is at least this many pixels are eligible, so
// enlarged mosaic tiles stay reasonably crisp. 640 covers most months.
private let minimumRenditionLongSide = 640.0

// Two tiles whose Vision feature prints are within this distance are treated as
// the same shot (a burst frame or near-identical look-alike of the same
// scene/subject) and are not placed on one screen together. Feature prints are a
// 768-dim on-device semantic embedding, so unlike a difference hash they group
// "same shoot, different pose" portraits — exactly the look-alikes that made
// dense months look repetitive. Tuned on real months: 0.7 cuts a one-shoot month
// (61 near-identical portraits) down to ~16 varied frames while a varied travel
// month still keeps ~26 distinct scenes, because a semantic threshold naturally
// prunes monotony harder than variety. Since the layout picks each screen from the
// whole de-duplicated buffer, pairs just above 0.7 still landed side by side; on 32
// real months nearly every kept pair at 0.70–0.75 was the same moment twice (same
// cat on the same bench, the same sunset reframed), while pairs from 0.75 up are
// different shots of a place or person. Higher = more aggressive removal.
private let nearDuplicateFeaturePrintDistance: Float = 0.75

// Two photos taken within `sameMomentSeconds` of each other are the same moment,
// and a story shows a moment once, so between them a looser distance counts as a
// look-alike. In capture order such pairs land side by side, where random sampling
// used to scatter them. On real story screens, shots minutes apart at 0.79–0.86
// were the same scene from a step to the side — the same lantern, the same house,
// a colour and a black-and-white edit of one frame — while from ~0.87 up they were
// an establishing shot and its detail, or a different subject: the pairs a story
// wants.
private let sameMomentSeconds: Int64 = 10 * 60
private let sameMomentFeaturePrintDistance: Float = 0.86
// More photos than this sharing one capture time, to the second, aren't a burst
// (30 fps for a whole second) but a batch given one date, so they aren't treated
// as one moment.
private let maxBurstPhotos = 30

// Privacy mode: a photo counts as "about a person" when a detected face or body
// box is at least this tall relative to the frame, so headshots and posed shots
// are dropped while scenery with a small, distant bystander is kept. Faces are
// smaller than bodies, so the face threshold is lower. Both are normalized
// (0..1) against image height. These start conservative ("prominent only") and
// are meant to be tuned on real months via LIGHTPAPER_HIDE_PEOPLE +
// LIGHTPAPER_FORCE_MONTH.
private let minimumProminentFaceHeightFraction: CGFloat = 0.14
private let minimumProminentBodyHeightFraction: CGFloat = 0.45

// Blurred photos (camera shake, a missed focus, a subject that moved) and frames
// that came out nearly black are skipped. Two on-device checks have to agree, on
// the photo at `blurAnalysisLongSide` pixels: Vision's image-quality model rates
// it below `blurryQualityScore` (on -1...1), and no part of it is sharp (see
// `sharpestRegion`). Neither works alone on a library like this. The model marks
// down good night cityscapes. Sharpness alone marks down shallow-focus portraits,
// whose only sharp part is a smooth face, along with mist, dunes and open water.
// On 3,538 real previews the pair caught 21 (0.6%): shake, motion blur, a missed
// focus or a black frame, plus a couple of shots that are soft by nature (steam,
// clouds). The model needs macOS 15, so on Sonoma nothing is skipped.
private let blurryQualityScore: Float = -0.25
private let blurrySharpness: Float = 800
private let blurAnalysisLongSide = 640
private let sharpnessGrid = 4

// About how many photos one screen should show, whatever its size: few enough
// that each is large, enough to read as a mosaic. The mosaic always uses a whole
// number of rows that exactly fills the screen (no gaps, no black bands); the row
// count is the one that, for photos of the sample's average shape, comes closest
// to this. So a month of portraits gets taller rows than a month of landscapes.
private let preferredPhotosPerScreen: CGFloat = 10

// How much of the timeline one screen lays out (the whole de-duplicated buffer),
// and the most photos `fitRow` will put in one row. Each row picks from its own
// slice of this, so it is built from photos whose combined aspect ratio matches
// the row almost exactly and fills the screen width with next to no cropping.
private let rowLookahead = keptTilesPerScreen
private let maxPhotosPerRow = 7

private final class LightpaperTiledView: NSView {
    /// In display order once laid out: the shown photos first, matching `tileFrames`.
    private var items: [TileItem]
    /// The same photos in capture order, which every layout is composed from — so a
    /// relayout (a new size or scale) reads in capture order too.
    private var timeline: [TileItem]
    private var tileFrames: [NSRect] = []
    private var laidOutWidth: CGFloat = 0
    private var laidOutViewportHeight: CGFloat = 0
    private var laidOutScale: CGFloat = 0
    private let imageCache = NSCache<NSURL, CachedCGImage>()
    // One clipping container layer per tile (holding the drifting image layer),
    // rebuilt whenever the layout changes. Tracked so the previous set can be
    // torn down before a rebuild.
    private var tileLayers: [CALayer] = []
    private var layoutGeneration = 0

    init(items: [TileItem]) {
        self.items = items
        self.timeline = items
        super.init(frame: NSRect(x: 0, y: 0, width: 1000, height: 1000))
        wantsLayer = true
        // Clear (not black) so that during a staggered reveal the previous gallery
        // shows through wherever a new tile hasn't faded in yet. Gaps still read as
        // black because the saver view's own layer is black (commonInit).
        layer?.backgroundColor = NSColor.clear.cgColor
        imageCache.countLimit = 240
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var isFlipped: Bool { true }

    /// Fades each tile container in on a staggered delay so the mosaic assembles
    /// in a diagonal wave (top-left first) rather than all at once. Purely
    /// opacity-based, so nothing moves. Total time ≈ `spread + perTile`.
    func revealTiles(perTile: CFTimeInterval = 0.8, spread: CFTimeInterval = 0.8) {
        guard !tileLayers.isEmpty else {
            return
        }

        // Order along a diagonal by each tile's top-left corner. The mosaic is a
        // justified layout (no clean grid), so derive the wave from frame geometry.
        let diagonals = tileLayers.map { $0.frame.minX + $0.frame.minY }
        let minD = diagonals.min() ?? 0
        let maxD = diagonals.max() ?? 0
        let range = max(maxD - minD, 1)

        let now = CACurrentMediaTime()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, layer) in tileLayers.enumerated() {
            let position = (diagonals[index] - minD) / range
            let jitter = CFTimeInterval.random(in: -0.06...0.06)
            let delay = max(0, CFTimeInterval(position) * spread + jitter)

            layer.opacity = 1
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = perTile
            fade.beginTime = now + delay
            fade.fillMode = .backwards
            fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(fade, forKey: "reveal")
        }
        CATransaction.commit()
    }

    func appendItems(_ newItems: [TileItem]) {
        guard !newItems.isEmpty else {
            return
        }
        items.append(contentsOf: newItems)
        timeline.append(contentsOf: newItems)
        invalidateTileLayout()
        needsLayout = true
        needsDisplay = true
    }

    var pageCount: Int {
        updateTileLayout()
        let height = viewportHeight()
        return max(Int(floor(frame.height / height)), 1)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsLayout = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        updateTileLayout()
    }

    /// Rebuilds the per-tile layer tree to match `tileFrames`: a clipping
    /// container per tile holding an aspect-fill image layer. Images decode
    /// off-main and their `contents` are assigned when ready. Called only when
    /// the layout actually changes.
    private func rebuildTileLayers() {
        guard let hostLayer = layer else {
            return
        }
        layoutGeneration += 1
        let generation = layoutGeneration
        let backing = max(window?.backingScaleFactor ?? laidOutScale, 1)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        tileLayers.forEach { $0.removeFromSuperlayer() }
        tileLayers.removeAll(keepingCapacity: true)

        for (index, frame) in tileFrames.enumerated() {
            let container = CALayer()
            container.frame = frame
            container.masksToBounds = true
            // Clear (not black): the aspect-fill image covers the whole container, so
            // the only time the background shows is before the image has decoded. Black
            // there made a freshly-revealed tile flash as a black box over the previous
            // screen during the staggered fade; clear lets the previous screen show
            // through until the photo lands.
            container.backgroundColor = NSColor.clear.cgColor

            let imageLayer = CALayer()
            imageLayer.frame = container.bounds
            imageLayer.contentsGravity = .resizeAspectFill
            imageLayer.contentsScale = backing
            imageLayer.masksToBounds = true
            container.addSublayer(imageLayer)

            hostLayer.addSublayer(container)
            tileLayers.append(container)

            let item = items[index]
            let maxPixelSize = Int(ceil(max(frame.width, frame.height) * backing))
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let cached = self?.cachedImage(for: item, maxPixelSize: maxPixelSize) else {
                    return
                }
                DispatchQueue.main.async { [weak self] in
                    // Skip if the layout was rebuilt while this decode was in flight.
                    guard let self, self.layoutGeneration == generation else {
                        return
                    }
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    imageLayer.contents = cached.image
                    CATransaction.commit()
                }
            }
        }

        CATransaction.commit()
    }

    private func updateTileLayout() {
        let availableWidth = max(enclosingScrollView?.contentView.bounds.width ?? bounds.width, 1)
        let availableHeight = viewportHeight()
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        guard tileFrames.isEmpty
                || abs(availableWidth - laidOutWidth) > 0.5
                || abs(availableHeight - laidOutViewportHeight) > 0.5
                || abs(scale - laidOutScale) > 0.01 else {
            return
        }

        laidOutWidth = availableWidth
        laidOutViewportHeight = availableHeight
        laidOutScale = scale
        tileFrames.removeAll(keepingCapacity: true)
        updateEditorialLayout(availableWidth: availableWidth, scale: scale)
    }

    private func invalidateTileLayout() {
        tileFrames.removeAll(keepingCapacity: true)
        laidOutWidth = 0
        laidOutViewportHeight = 0
        laidOutScale = 0
    }

    /// Full-bleed justified mosaic: a whole number of equal-height rows that exactly
    /// fills the viewport, no gutters. `timeline` is a stretch of the story, and the
    /// screen reads in capture order — top row first, each row left to right — with
    /// every row filled from its own consecutive slice of it by the photos whose
    /// combined aspect ratio best matches the row's, so tiles keep their natural
    /// shape. `items` becomes the displayed photos in display order, matching
    /// `tileFrames`, followed by the rest.
    private func updateEditorialLayout(availableWidth: CGFloat, scale: CGFloat) {
        let viewportHeight = viewportHeight()
        frame = NSRect(x: 0, y: 0, width: availableWidth, height: viewportHeight)
        guard !timeline.isEmpty else {
            rebuildTileLayers()
            return
        }

        // Estimate the row count from the sample's average shape (r rows hold
        // ≈ r² · W / (H · meanAspect) photos), then compose the screen at that count
        // and its neighbours and keep the one whose actual photo count is closest to
        // the preference — the estimate alone runs high when rows fill with portraits.
        let lookahead = timeline.prefix(rowLookahead)
        let meanAspect = lookahead.reduce(0) { $0 + aspect($1) } / CGFloat(lookahead.count)
        let estimate = Int((preferredPhotosPerScreen * viewportHeight * meanAspect / availableWidth).squareRoot().rounded())
        let candidates = (max(1, estimate - 1)...max(1, estimate + 1)).map {
            composeRows(count: $0, width: availableWidth, height: viewportHeight)
        }
        let rows = candidates.min { a, b in
            abs(log(CGFloat(a.flatMap { $0 }.count) / preferredPhotosPerScreen))
                < abs(log(CGFloat(b.flatMap { $0 }.count) / preferredPhotosPerScreen))
        } ?? []
        let shown = rows.flatMap { $0 }
        let shownURLs = Set(shown.map(\.url))
        items = shown + timeline.filter { !shownURLs.contains($0.url) }

        // Each row's natural justified height, scaled together so the rows sum to the
        // viewport exactly. Rows are already near-equal, so the scale (and the crop
        // it implies) is tiny. Edges are snapped to device pixels so no hairline of
        // background shows between tiles.
        let natural = rows.map { row in availableWidth / row.reduce(0) { $0 + aspect($1) } }
        let fill = viewportHeight / natural.reduce(0, +)
        var top: CGFloat = 0
        var cumulative: CGFloat = 0
        for (index, row) in rows.enumerated() {
            cumulative += natural[index] * fill
            let bottom = index == rows.count - 1 ? viewportHeight : snap(cumulative, scale: scale)
            appendRow(row, y: top, height: bottom - top, availableWidth: availableWidth, scale: scale)
            top = bottom
        }

        rebuildTileLayers()
    }

    /// `count` justified rows for a `width`×`height` screen, reading in capture
    /// order. The timeline buffer is cut into `count` consecutive stretches, one per
    /// row, so each row is later than the one above, and each row is filled with the
    /// photos of its stretch whose aspect ratios best sum to the row's, kept in
    /// capture order left to right. Where the cuts fall is chosen for the screen as
    /// a whole: each stretch may run from half to twice an even share of the buffer,
    /// and the cuts that let every row fill best win. So the screen still spans the
    /// whole buffer, while a row that would otherwise be stuck with a run of
    /// portraits can reach a little further for the landscape it needs.
    private func composeRows(count: Int, width: CGFloat, height: CGFloat) -> [[TileItem]] {
        let targetAspect = width / (height / CGFloat(count))
        let perRow = preferredPhotosPerScreen / CGFloat(count)
        let timeline = Array(self.timeline.prefix(rowLookahead))
        let aspects = timeline.map(aspect)
        let n = timeline.count
        let rowCount = min(count, n)
        guard rowCount > 0 else {
            return []
        }

        let share = Double(n) / Double(rowCount)
        let shortest = max(1, Int((share * 0.5).rounded(.down)))
        let longest = max(shortest, Int((share * 2).rounded(.up)))
        // Best fill of each stretch `start..<end`, keyed `start * (n + 1) + end`.
        // Seams are left out here — they depend on the row above, which isn't
        // decided yet — and scored when the chosen rows are filled for real below.
        var fits: [Int: CGFloat] = [:]
        func fitCost(_ start: Int, _ end: Int) -> CGFloat {
            let key = start * (n + 1) + end
            if let cost = fits[key] {
                return cost
            }
            let cost = fitRow(Array(aspects[start..<end]), target: targetAspect, perRow: perRow, avoiding: [], budget: 2_000).cost
            fits[key] = cost
            return cost
        }

        // total[r][end]: least summed cost of `r` rows covering `0..<end`, and where
        // the last of them starts.
        var total = [[CGFloat]](repeating: [CGFloat](repeating: .infinity, count: n + 1), count: rowCount + 1)
        var cut = [[Int]](repeating: [Int](repeating: 0, count: n + 1), count: rowCount + 1)
        total[0][0] = 0
        for row in 1...rowCount {
            for end in 1...n {
                guard end >= shortest else {
                    continue
                }
                for start in max(0, end - longest)...(end - shortest) where total[row - 1][start] < .infinity {
                    let value = total[row - 1][start] + fitCost(start, end)
                    if value < total[row][end] {
                        total[row][end] = value
                        cut[row][end] = start
                    }
                }
            }
        }
        var bounds = [n]
        if total[rowCount][n] < .infinity {
            for row in stride(from: rowCount, to: 0, by: -1) {
                bounds.insert(cut[row][bounds[0]], at: 0)
            }
        } else {
            bounds = (0...rowCount).map { n * $0 / rowCount }
        }

        var rows: [[TileItem]] = []
        var seams: [CGFloat] = []
        for row in 0..<rowCount {
            let stretch = Array(timeline[bounds[row]..<bounds[row + 1]])
            // `fitRow` returns ascending indices, which is capture order.
            let picked = fitRow(stretch.map(aspect), target: targetAspect, perRow: perRow, avoiding: seams)
                .picked.map { stretch[$0] }
            rows.append(picked)
            seams = seamPositions(picked.map(aspect))
        }
        return rows
    }

    /// Interior tile edges of a justified row, as fractions of its width.
    private func seamPositions(_ aspects: [CGFloat]) -> [CGFloat] {
        let total = aspects.reduce(0, +)
        var running: CGFloat = 0
        return aspects.dropLast().map { running += $0; return running / total }
    }

    private func aspect(_ item: TileItem) -> CGFloat {
        CGFloat(item.pixelWidth) / CGFloat(max(item.pixelHeight, 1))
    }

    private func snap(_ value: CGFloat, scale: CGFloat) -> CGFloat {
        (value * scale).rounded() / scale
    }

    /// Indices (ascending) into `aspects` of the photos (at most `maxPhotosPerRow`)
    /// that best fill a row of aspect `target`, in the order given. Mostly that is
    /// the aspect sum closest to the target (which is what keeps tiles uncropped); as
    /// lighter tie-breaks it prefers about `perRow` photos and tile edges that don't
    /// line up with the row above (`avoiding`), since stacked seams read as a rigid
    /// grid rather than a mosaic. Depth-first in the given order, replacing the best
    /// only on strict improvement, so ties keep the earlier photos. Also returns the
    /// winning cost, so rows can be compared.
    private func fitRow(
        _ aspects: [CGFloat],
        target: CGFloat,
        perRow: CGFloat,
        avoiding previousSeams: [CGFloat],
        budget searchBudget: Int = 20_000
    ) -> (picked: [Int], cost: CGFloat) {
        var best: [Int] = []
        var bestCost = CGFloat.greatestFiniteMagnitude
        var current: [Int] = []
        // Cost of each photo a row is off its share of `preferredPhotosPerScreen`,
        // relative to that share. Strong enough that a row doesn't fill with a band of
        // slim portraits between rows of wide landscapes just to dodge a seam.
        let countWeight: CGFloat = 0.1

        func cost(sum: CGFloat) -> CGFloat {
            var value = abs(sum - target) / target
            value += countWeight * abs(CGFloat(current.count) - perRow) / perRow
            // Only worth checking seams when this subset could still win.
            if !previousSeams.isEmpty, value < bestCost {
                let aligned = seamPositions(current.map { aspects[$0] }).filter { seam in
                    previousSeams.contains { abs($0 - seam) < 0.04 }
                }.count
                value += 0.04 * CGFloat(aligned)
            }
            return value
        }

        let widest = aspects.max() ?? 0
        // Exact-shape previews keep the search to at most a few thousand subsets, but a
        // library of custom crops (every photo a different shape) can explode it to
        // hundreds of thousands. A fixed budget bounds layout time on the main thread
        // and stays deterministic; by then such a varied pool has long since offered
        // a near-perfect fit.
        var budget = searchBudget

        func search(from start: Int, sum: CGFloat) {
            budget -= 1
            if !current.isEmpty {
                let value = cost(sum: sum)
                if value < bestCost {
                    bestCost = value
                    best = current
                }
            }
            // Photos past `perRow` only raise the count penalty, so the count that can
            // still beat the best is bounded; and if even that many of the widest
            // remaining photos can't get close enough to the target, no subset below
            // this one can win.
            let countLimit = min(
                CGFloat(maxPhotosPerRow),
                bestCost == .greatestFiniteMagnitude ? .greatestFiniteMagnitude : perRow + bestCost * perRow / countWeight
            )
            let slots = min(countLimit - CGFloat(current.count), CGFloat(aspects.count - start))
            guard budget > 0, slots >= 1, sum < target,
                  (target - (sum + slots * widest)) / target < bestCost else {
                return
            }
            // A photo with the same aspect ratio as one already tried at this position
            // leads to the same sums and seams as that earlier photo, which wins ties,
            // so its whole subtree can be skipped. Previews come in a handful of exact
            // shapes (3:2, 2:3, …), so this prunes most of the search.
            var tried: [CGFloat] = []
            for index in start..<aspects.count where !tried.contains(aspects[index]) {
                tried.append(aspects[index])
                current.append(index)
                search(from: index + 1, sum: sum + aspects[index])
                current.removeLast()
            }
        }

        search(from: 0, sum: 0)
        return (best, bestCost)
    }

    private func appendRow(_ row: [TileItem], y: CGFloat, height: CGFloat, availableWidth: CGFloat, scale: CGFloat) {
        let rowAspect = row.reduce(CGFloat(0)) { $0 + aspect($1) }
        var x: CGFloat = 0
        var cumulative: CGFloat = 0

        for (index, item) in row.enumerated() {
            cumulative += availableWidth * aspect(item) / rowAspect
            let right = index == row.count - 1 ? availableWidth : snap(cumulative, scale: scale)
            tileFrames.append(NSRect(x: x, y: y, width: right - x, height: height))
            x = right
        }
    }

    private func viewportHeight() -> CGFloat {
        max(enclosingScrollView?.contentView.bounds.height ?? bounds.height, 1)
    }

    private func cachedImage(for item: TileItem, maxPixelSize: Int) -> CachedCGImage? {
        let key = item.url as NSURL
        // Decode only as large as the tile needs, and never larger than the
        // image's own resolution — keeps decoding fast and memory bounded across
        // a dense screenful of tiles.
        let target = max(min(maxPixelSize, max(item.pixelWidth, item.pixelHeight)), 1)

        if let image = imageCache.object(forKey: key),
           max(image.image.width, image.image.height) >= Int(Double(target) * 0.9) {
            return image
        }

        guard let source = CGImageSourceCreateWithURL(item.url as CFURL, nil),
              let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: target,
                kCGImageSourceShouldCache: false
              ] as CFDictionary) else {
            return nil
        }

        let image = CachedCGImage(cgImage)
        imageCache.setObject(image, forKey: key)
        return image
    }
}

/// A self-running "indexing your library" placeholder: a centered mosaic of
/// pastel tiles that shimmer in a diagonal wave, with a caption beneath. Shown
/// while images are read off disk so the screen is never just black.
private final class IndexingAnimationView: NSView {
    private var tileLayers: [CALayer] = []
    private let captionLayer = CATextLayer()
    private let versionLayer = CATextLayer()
    private let columns = 7
    private let rows = 5

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor

        let scale = NSScreen.main?.backingScaleFactor ?? 2
        captionLayer.string = "Indexing your library…"
        captionLayer.alignmentMode = .center
        captionLayer.foregroundColor = NSColor(white: 0.78, alpha: 1).cgColor
        captionLayer.font = NSFont.systemFont(ofSize: 17, weight: .medium)
        captionLayer.fontSize = 17
        captionLayer.contentsScale = scale
        layer?.addSublayer(captionLayer)

        // Version line, so a running saver can be told apart from a stale cached
        // install. Reads from this bundle's Info.plist: short version + build, plus
        // the build time (shown in local time) and commit stamped by build-saver.sh.
        let info = Bundle(for: IndexingAnimationView.self).infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        var parts = ["Lightpaper \(short) (\(build))"]
        if let stamp = info?["LightpaperBuildDate"] as? String,
           let date = ISO8601DateFormatter().date(from: stamp) {
            parts.append("built " + date.formatted(date: .abbreviated, time: .shortened))
        }
        if let commit = info?["LightpaperCommit"] as? String {
            parts.append(commit)
        }
        versionLayer.string = parts.joined(separator: " · ")
        versionLayer.alignmentMode = .center
        versionLayer.foregroundColor = NSColor(white: 0.5, alpha: 1).cgColor
        versionLayer.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        versionLayer.fontSize = 12
        versionLayer.contentsScale = scale
        layer?.addSublayer(versionLayer)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func layout() {
        super.layout()
        rebuildTiles()
    }

    private func rebuildTiles() {
        guard let hostLayer = layer, bounds.width > 1, bounds.height > 1 else {
            return
        }

        tileLayers.forEach { $0.removeFromSuperlayer() }
        tileLayers.removeAll(keepingCapacity: true)

        let block = min(bounds.width, bounds.height) * 0.32
        let spacing = block * 0.06
        let tileSize = (block - spacing * CGFloat(columns - 1)) / CGFloat(columns)
        let gridWidth = tileSize * CGFloat(columns) + spacing * CGFloat(columns - 1)
        let gridHeight = tileSize * CGFloat(rows) + spacing * CGFloat(rows - 1)
        let originX = (bounds.width - gridWidth) / 2
        let originY = (bounds.height - gridHeight) / 2 + block * 0.12

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        for row in 0..<rows {
            for col in 0..<columns {
                let tile = CALayer()
                let x = originX + CGFloat(col) * (tileSize + spacing)
                let y = originY + CGFloat(row) * (tileSize + spacing)
                tile.frame = CGRect(x: x, y: y, width: tileSize, height: tileSize)
                tile.cornerRadius = tileSize * 0.18

                // Soft pastel gradient from cyan through violet to pink.
                let hue = (0.55 + CGFloat(col) / CGFloat(columns) * 0.5)
                    .truncatingRemainder(dividingBy: 1)
                tile.backgroundColor = NSColor(hue: hue, saturation: 0.45, brightness: 0.96, alpha: 1).cgColor
                tile.opacity = 0.18
                hostLayer.insertSublayer(tile, below: captionLayer)
                tileLayers.append(tile)

                let shimmer = CABasicAnimation(keyPath: "opacity")
                shimmer.fromValue = 0.16
                shimmer.toValue = 0.95
                shimmer.duration = 0.9
                shimmer.autoreverses = true
                shimmer.repeatCount = .infinity
                shimmer.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                shimmer.timeOffset = Double(col + row) * 0.16
                tile.add(shimmer, forKey: "shimmer")
            }
        }

        let captionHeight: CGFloat = 24
        let captionY = originY - block * 0.18 - captionHeight
        captionLayer.frame = CGRect(
            x: 0,
            y: captionY,
            width: bounds.width,
            height: captionHeight
        )

        let versionHeight: CGFloat = 18
        versionLayer.frame = CGRect(
            x: 0,
            y: captionY - versionHeight - 6,
            width: bounds.width,
            height: versionHeight
        )

        CATransaction.commit()
    }
}

@objc(LightpaperScreenSaverView)
public final class LightpaperScreenSaverView: ScreenSaverView {
    private var indexingView: IndexingAnimationView?
    private var currentGallery: NSScrollView?
    /// The story `currentGallery` belongs to (`StoryScreen.story`).
    private var shownStory: Int?
    private var timeline: PhotoTimeline?
    private var fallbackPool: [URL] = []
    private var isLoading = false
    private var isSwapping = false
    private var didStart = false
    private var indexingShownAt: Date?
    // Keep the indexing screen (which shows the version) up long enough to read,
    // even when the cached index loads almost instantly.
    private let minimumIndexingDuration: TimeInterval = 2.5
    // How long a screen stays up, from the moment it is presented.
    private var screenDwell: TimeInterval {
        isPreview ? 11 : 14
    }
    // How often the host calls `animateOneFrame`, which only checks the clock.
    // It has to be much shorter than the dwell: the host ticks at exactly this
    // interval, so with ticks a dwell apart, a screen that took any time at all to
    // prepare just missed the next tick and stayed up for two dwells.
    private let tickInterval: TimeInterval = 1
    // A screen that came back empty (everything filtered out) is retried after
    // this, rather than on the next tick, so a library that keeps coming back
    // empty doesn't keep the analysis busy.
    private let emptyScreenRetryDelay: TimeInterval = 5
    // Earliest time the next screen may start being prepared, set when a gallery
    // is actually presented, so the dwell is measured from presentation rather
    // than from when preparing began. Otherwise the saver would spend nearly all
    // its time preparing screens rather than resting on one — which is the whole
    // point when it is installed as a wallpaper and runs for days.
    private var nextSwapAllowedAt: Date = .distantPast

    public override init?(frame: NSRect, isPreview: Bool) {
        super.init(frame: frame, isPreview: isPreview)
        commonInit()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    public override var hasConfigureSheet: Bool {
        false
    }

    public override var configureSheet: NSWindow? {
        nil
    }

    public override func startAnimation() {
        super.startAnimation()
        if !didStart && !isLoading {
            didStart = true
            buildCatalog()
        }
    }

    public override func animateOneFrame() {
        guard Date() >= nextSwapAllowedAt else {
            return
        }
        showNextScreen(animated: true)
    }


    public override func layout() {
        super.layout()
        indexingView?.frame = bounds
        currentGallery?.frame = bounds
        currentGallery?.documentView?.layoutSubtreeIfNeeded()
    }

    private func commonInit() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        animationTimeInterval = tickInterval
    }

    private func buildCatalog() {
        isLoading = true
        showIndexingAnimation()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let index = CatalogStore.shared.load()
            let timeline = index.timeline
            let pool = index.fallbackPool

            DispatchQueue.main.async { [weak self] in
                guard let self else {
                    return
                }
                self.isLoading = false
                self.timeline = timeline
                self.fallbackPool = pool

                // Hold the indexing/version screen for a readable minimum even
                // when the index was ready immediately.
                let elapsed = self.indexingShownAt.map { Date().timeIntervalSince($0) } ?? 0
                let remaining = max(0, self.minimumIndexingDuration - elapsed)
                // Now that there is a timeline, a tick could turn the page too;
                // hold ticks off so the first screen comes from the call below.
                self.nextSwapAllowedAt = Date().addingTimeInterval(remaining + self.tickInterval)
                if remaining > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + remaining) { [weak self] in
                        self?.showNextScreen(animated: false)
                    }
                } else {
                    self.showNextScreen(animated: false)
                }
            }
        }
    }

    /// Prepares the next screen of the story — the stretch of the timeline right
    /// after the one last shown — and cross-fades it in. Without a dated catalog,
    /// screens are drawn from the whole library at random instead.
    private func showNextScreen(animated: Bool) {
        // A stopped view (the host may keep one around) mustn't turn the shared
        // story's pages for nobody.
        guard !isSwapping, isAnimating else {
            return
        }
        let timeline = self.timeline
        let sample = timeline == nil ? Array(fallbackPool.shuffled().prefix(photosPerScreen)) : []
        guard timeline != nil || !sample.isEmpty else {
            return
        }
        isSwapping = true

        let story = isPreview ? StoryTeller.preview : StoryTeller.shared
        story.queue.async { [weak self] in
            let hidePeople = hidePeopleEnabled()
            let screen = if let timeline {
                story.nextScreen(in: timeline, hidePeople: hidePeople)
            } else {
                StoryScreen(
                    items: deduplicateByLook(sample.compactMap(loadTileItem), hidePeople: hidePeople).kept,
                    story: nil
                )
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else {
                    return
                }
                self.isSwapping = false
                guard !screen.items.isEmpty else {
                    self.nextSwapAllowedAt = Date().addingTimeInterval(self.emptyScreenRetryDelay)
                    return
                }
                self.presentScreen(screen, animated: animated)
            }
        }
    }

    /// Shows the next screen. One from another story than the one on screen first
    /// lets the old mosaic fade to black and rests there a moment before the new
    /// one assembles, so the jump to another year reads as a new chapter rather
    /// than a glitch in the timeline. No text: the photos say when it is.
    private func presentScreen(_ screen: StoryScreen, animated: Bool) {
        let changesStory = screen.story != shownStory
        shownStory = screen.story
        guard changesStory, animated, let previous = currentGallery else {
            presentGallery(items: screen.items, animated: animated)
            return
        }
        let curtain: TimeInterval = 1.3
        nextSwapAllowedAt = Date().addingTimeInterval(curtain + screenDwell)
        currentGallery = nil
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.9
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            previous.animator().alphaValue = 0
        } completionHandler: {
            previous.removeFromSuperview()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + curtain) { [weak self] in
            self?.presentGallery(items: screen.items, animated: true)
        }
    }

    private func presentGallery(items: [TileItem], animated: Bool) {
        // Start the dwell clock from the moment a screen goes up, not from when
        // work began. The paths that bail out before presenting (no sample, or
        // everything filtered away) retry sooner instead of idling for a full
        // dwell on a blank screen.
        nextSwapAllowedAt = Date().addingTimeInterval(screenDwell)
        hideIndexingAnimation()

        let gallery = makeGallery(items: items)
        gallery.frame = bounds
        gallery.autoresizingMask = [.width, .height]
        addSubview(gallery)
        gallery.documentView?.layoutSubtreeIfNeeded()

        let previous = currentGallery
        currentGallery = gallery

        if animated, let tiledView = gallery.documentView as? LightpaperTiledView {
            // Assemble the new mosaic tile-by-tile in a diagonal wave. The new
            // gallery is transparent (makeGallery sets drawsBackground = false), so
            // the previous screen shows through and is replaced region-by-region as
            // tiles land. Remove the old gallery once the wave completes.
            let perTile: CFTimeInterval = 0.8
            let spread: CFTimeInterval = 0.8
            tiledView.revealTiles(perTile: perTile, spread: spread)
            // Remove the old gallery once the last tile has finished landing
            // (+ a small buffer to cover the per-tile jitter).
            DispatchQueue.main.asyncAfter(deadline: .now() + spread + perTile + 0.1) {
                previous?.removeFromSuperview()
            }
        } else {
            previous?.removeFromSuperview()
        }
    }

    private func makeGallery(items: [TileItem]) -> NSScrollView {
        let tiledView = LightpaperTiledView(items: items)
        let scrollView = NSScrollView(frame: bounds)
        // Transparent so a freshly-presented gallery reveals over (and replaces) the
        // previous screen during the staggered tile fade. Gaps read as black because
        // the saver view's own layer is black (commonInit).
        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear
        scrollView.contentView.drawsBackground = false
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.verticalScrollElasticity = .none
        scrollView.horizontalScrollElasticity = .none
        scrollView.documentView = tiledView
        return scrollView
    }

    private func showIndexingAnimation() {
        guard indexingView == nil else {
            return
        }
        let view = IndexingAnimationView(frame: bounds)
        view.autoresizingMask = [.width, .height]
        addSubview(view)
        indexingView = view
        indexingShownAt = Date()
    }

    private func hideIndexingAnimation() {
        guard let view = indexingView else {
            return
        }
        indexingView = nil
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.6
            view.animator().alphaValue = 0
        } completionHandler: {
            view.removeFromSuperview()
        }
    }
}

// MARK: - Lightroom catalog (timeline)

/// Every photo with a usable preview, in the order it was taken, read from the
/// Lightroom catalog. The capture date is not stored in the preview files
/// themselves (they are hash-named and EXIF-stripped), so it is recovered from the
/// `Managed Catalog.mcat` SQLite database and joined to on-disk previews via
/// `previews.db`.
///
/// Paths are held as `String`, not `URL`, and promoted to `URL` only for the
/// few hundred that are actually read for a screen. A Swift `URL` is a cluster of
/// five heap objects here (`URLParseInfo`, `_SwiftURL`, two lock buffers and a
/// `ResourceInfo`) totalling ~600 bytes against ~200 for the equivalent string,
/// so at library scale the representation is worth about 3× the whole index.
private struct PhotoTimeline {
    /// Preview paths, oldest first; photos from the same second are ordered by path.
    let paths: [String]
    /// When each photo in `paths` was taken, as the number `yyyyMMddHHmmss` in the
    /// local time of the shot (a zone offset, where Lightroom has one, is ignored):
    /// it sorts in time order and reads back as a date without any parsing.
    let times: [Int64]
    /// The capture months ("YYYY-MM"), oldest first, and the index in `paths` of
    /// each one's first photo.
    let months: [String]
    let monthStarts: [Int]

    init?(entries: [(time: Int64, path: String)]) {
        guard !entries.isEmpty else {
            return nil
        }
        let sorted = entries.sorted { ($0.time, $0.path) < ($1.time, $1.path) }
        paths = sorted.map(\.path)
        times = sorted.map(\.time)
        var months: [String] = []
        var starts: [Int] = []
        var month: Int64 = -1
        for (index, time) in times.enumerated() where time / 100_000_000 != month {
            month = time / 100_000_000
            months.append(monthName(of: time))
            starts.append(index)
        }
        self.months = months
        monthStarts = starts
    }

    /// Index of the first photo taken after the one at `time` and `path`, which
    /// need not still be in the library.
    func index(after time: Int64, path: String) -> Int {
        var low = 0
        var high = paths.count
        while low < high {
            let mid = (low + high) / 2
            if (times[mid], paths[mid]) <= (time, path) {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }
}

/// "YYYY-MM" for a `PhotoTimeline.times` value.
private func monthName(of time: Int64) -> String {
    let month = time / 100_000_000
    return String(format: "%04lld-%02lld", month / 100, month % 100)
}

/// The timeline, built at most once per process and shared by every saver view.
///
/// `legacyScreenSaver` hosts the saver for the whole login session and creates a
/// fresh view for each display, wake and wallpaper refresh — without reliably
/// releasing the previous ones. After two days of wallpaper use, 17 live
/// `LightpaperScreenSaverView` instances were observed in a single process. When
/// each one owned its own copy of the index that leak was multiplied by the size
/// of the library: 29,503 previews became 501,551 retained path objects and
/// ~300MB of the process's 452MB footprint.
///
/// Sharing one index makes a leaked view cost a pointer rather than a copy of the
/// library, and — because building it means a full SQLite pass over `previews.db`
/// and every asset row in the catalog — collapses that work from once per view to
/// once per process. The view leak itself belongs to the host and is not ours to
/// fix; this makes it cheap instead of ruinous.
private final class CatalogStore {
    struct Index {
        let timeline: PhotoTimeline?
        /// Whole-library random sampling, populated only when no timeline could be
        /// built or loaded, so the saver still shows something.
        let fallbackPool: [URL]
    }

    static let shared = CatalogStore()

    private let lock = NSLock()
    private var index: Index?

    /// Blocking, and safe to call from several views at once: the first caller
    /// builds the index while the rest wait on the lock and are handed the same
    /// result. Callers are already on a background queue.
    func load() -> Index {
        lock.lock()
        defer { lock.unlock() }

        if let index {
            return index
        }

        var timeline = buildTimeline(
            accounts: findCatalogAccounts(),
            minLongSide: minimumRenditionLongSide
        )

        if let timeline {
            // Persist the timeline whenever Lightroom's previews.db is readable,
            // so the story can still be told while it isn't.
            saveTimelineCache(timeline)
        } else {
            // previews.db is gone (Lightroom removes it while running). Reuse
            // the last timeline we saved.
            timeline = loadTimelineCache()
        }

        var pool: [URL] = []
        if timeline == nil {
            pool = collectCandidateURLs(
                from: collectSourceDirectories(),
                limit: defaultImageLimit,
                excluding: []
            )
        }

        let built = Index(timeline: timeline, fallbackPool: pool)
        index = built
        return built
    }
}

/// One screen of the story: its photos in capture order, and which story it
/// belongs to (`StoryTeller.story`; nil for photos drawn at random). A view
/// whose next screen belongs to another story than the one it last showed is
/// changing stories.
private struct StoryScreen {
    let items: [TileItem]
    let story: Int?
}

/// Tells the library as stories: starting from a month picked at random, each
/// screen shows the next stretch of photos in the order they were taken, until
/// the story comes to a natural pause (see `storyMinimumScreens`) or the newest
/// photo, and a new one begins somewhere else.
///
/// Shared by every saver view and persisted, for the same reasons as
/// `RecentMonthsStore`: the host recreates views on every wake and display change,
/// and a story that restarted each time would be no story at all. Two displays
/// tell one story between them, taking turns. All of it runs on `queue`, which
/// serialises the whole walk — reading, analysing, advancing — so two displays can
/// never both claim the same stretch.
private final class StoryTeller {
    static let shared = StoryTeller(persistent: true)
    /// For the System Settings thumbnail, which tells its own stories and leaves
    /// no trace: browsing the settings shouldn't turn the pages of the real one.
    static let preview = StoryTeller(persistent: false)

    /// Serial: one screen of the story is prepared at a time, whichever view asks.
    let queue = DispatchQueue(label: "dev.lightpaper.story", qos: .userInitiated)
    private let persistent: Bool

    private init(persistent: Bool) {
        self.persistent = persistent
    }

    /// The last photo the story has covered, when, and how many screens it has
    /// shown so far.
    private struct Position: Codable {
        let time: Int64
        let path: String
        let at: Date
        let screens: Int
    }

    private var loaded = false
    private var position: Position?
    /// Counts the stories begun in this process; see `StoryScreen.story`.
    private var story = 0
    /// How the previous screen's photos look, so a screen doesn't open on another
    /// frame of the moment the one before it ended with.
    private var previousLooks: [Look] = []
    private var forcedMonthPending = true
    private var isForced = false

    /// The next screen of the story — its photos in capture order, de-duplicated
    /// by look — and advances the story past them.
    func nextScreen(in timeline: PhotoTimeline, hidePeople: Bool) -> StoryScreen {
        dispatchPrecondition(condition: .onQueue(queue))
        loadIfNeeded()

        let start: Int
        let opensStory: Bool
        if let forced = forcedStart(in: timeline) {
            start = forced
            opensStory = true
        } else if let next = continuation(in: timeline) {
            start = next
            opensStory = false
        } else {
            start = beginStory(in: timeline)
            opensStory = true
        }
        if opensStory {
            story += 1
            previousLooks = []
        }

        let screens = (opensStory ? 0 : position?.screens ?? 0) + 1
        // A stretch that yields nothing to show — previews gone from the cache, or
        // nothing but portraits in privacy mode — is passed over, a few at most per
        // screen, so the story moves on instead of stalling there.
        var from = start
        var end = start
        var candidates: [TileItem] = []
        var timelineIndex: [Int] = []
        var result = Deduplicated()
        for _ in 0..<4 {
            end = min(from + sampleCandidateLimit, timeline.paths.count)
            candidates = []
            timelineIndex = []
            for index in from..<end {
                guard var item = loadTileItem(url: URL(fileURLWithPath: timeline.paths[index])) else {
                    continue
                }
                item.captured = timeline.times[index]
                candidates.append(item)
                timelineIndex.append(index)
            }
            result = deduplicateByLook(
                candidates,
                hidePeople: hidePeople,
                against: previousLooks,
                pageBreaks: true,
                storyEnd: storyEndPause(afterScreens: screens)
            )
            guard result.kept.isEmpty, end < timeline.paths.count else {
                break
            }
            from = end
        }
        previousLooks = result.looks
        // The screen covers everything up to the last photo it looked at, so the
        // next carries on right after it. If it looked at all of them, that
        // includes any unreadable ones at the end.
        let last = result.consumed < candidates.count ? timelineIndex[result.consumed - 1] : end - 1
        let screen = StoryScreen(items: result.kept, story: story)
        guard last >= start else {
            return screen
        }
        position = Position(
            time: timeline.times[last],
            path: timeline.paths[last],
            at: Date(),
            screens: screens
        )
        if persistent && !isForced {
            persist()
            var months: [String] = []
            for item in result.kept {
                if let time = item.captured, months.last != monthName(of: time) {
                    months.append(monthName(of: time))
                }
            }
            RecentMonthsStore.shared.record(months)
        }
        return screen
    }

    /// Debug aid: `LIGHTPAPER_FORCE_MONTH=2016-03` starts the first story of the
    /// process at that month, so a specific month can be inspected (e.g. de-dup
    /// tuning). That story is not recorded, so it doesn't disturb the real story or
    /// the recent-months history; the stories after it are.
    private func forcedStart(in timeline: PhotoTimeline) -> Int? {
        guard forcedMonthPending else {
            return nil
        }
        forcedMonthPending = false
        guard let forced = ProcessInfo.processInfo.environment["LIGHTPAPER_FORCE_MONTH"],
              let month = timeline.months.firstIndex(of: forced) else {
            return nil
        }
        isForced = true
        return timeline.monthStarts[month]
    }

    /// Where the story goes on from, or nil when it is over: the saver has been
    /// away too long, the story has reached the newest photos (a few stragglers
    /// aside), or it has run its course and come to a pause (see
    /// `storyMinimumScreens`).
    private func continuation(in timeline: PhotoTimeline) -> Int? {
        guard let position, isForced || Date().timeIntervalSince(position.at) < storyResumeWindow else {
            return nil
        }
        let next = timeline.index(after: position.time, path: position.path)
        guard timeline.paths.count - next >= Int(preferredPhotosPerScreen) else {
            return nil
        }
        if let awaited = storyEndPause(afterScreens: position.screens),
           captureSeconds(timeline.times[next]) - captureSeconds(position.time) >= awaited {
            return nil
        }
        return next
    }

    /// The pause in the photos at which a story that has shown `screens` screens
    /// ends: none before `storyMinimumScreens`, then `storyBreakGap`, halving every
    /// `storyBreakHalving` screens. A screen stops short at such a pause (see
    /// `deduplicateByLook`), so the story ends there rather than running past it.
    private func storyEndPause(afterScreens screens: Int) -> Int64? {
        guard screens >= storyMinimumScreens else {
            return nil
        }
        return Int64(Double(storyBreakGap) * pow(0.5, Double(screens - storyMinimumScreens) / storyBreakHalving))
    }

    /// The first photo of a month picked at random from those no recent story has
    /// passed through, in another year than the story just told, and with at least
    /// a full screen of photos from there to the newest. Each condition is dropped,
    /// last first, when it leaves no candidates — a small library, say — so a
    /// story can always begin.
    private func beginStory(in timeline: PhotoTimeline) -> Int {
        isForced = false
        let excluded = RecentMonthsStore.shared.recentlyShown(outOf: timeline.months.count)
        let endedYear = position.map { $0.time / 10_000_000_000 }
        let roomy = timeline.months.indices.filter {
            timeline.paths.count - timeline.monthStarts[$0] >= keptTilesPerScreen
        }
        let fresh = roomy.filter { !excluded.contains(timeline.months[$0]) }
        let elsewhere = fresh.filter { Int64(timeline.months[$0].prefix(4)) != endedYear }
        let month = elsewhere.randomElement()
            ?? fresh.randomElement()
            ?? roomy.randomElement()
            ?? timeline.months.indices.randomElement()
            ?? 0
        return timeline.monthStarts[month]
    }

    private func loadIfNeeded() {
        guard !loaded else {
            return
        }
        loaded = true
        guard persistent, let url = cacheFileURL("story.json"),
              let data = try? Data(contentsOf: url) else {
            return
        }
        position = try? JSONDecoder().decode(Position.self, from: data)
    }

    /// Best-effort, like `RecentMonthsStore.persist`: a lost position just means
    /// the next session begins a new story.
    private func persist() {
        guard let url = cacheFileURL("story.json"),
              let position,
              let data = try? JSONEncoder().encode(position) else {
            return
        }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: url, options: .atomic)
    }
}

/// The months recent stories have passed through, so a new story begins
/// somewhere else.
///
/// Shared by every saver view for the same reason `CatalogStore` is: the host
/// creates a view per display, wake and wallpaper refresh, so per-view memory is
/// wiped constantly. It is persisted for the same reason — a memory that resets
/// whenever the process does is no memory at all for a saver that is restarted
/// several times a day.
///
/// Oldest first; only the last `recentMonthMemory` entries are kept.
private final class RecentMonthsStore {
    static let shared = RecentMonthsStore()

    private let lock = NSLock()
    private var loaded = false
    private var recent: [String] = []

    /// The months to keep off screen right now. Capped at half the library so
    /// there is always a healthy pool left to draw from, however small the
    /// library or however large `recentMonthMemory` grows.
    func recentlyShown(outOf monthCount: Int) -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeeded()

        let window = min(recentMonthMemory, max(1, monthCount / 2))
        return Set(recent.suffix(window))
    }

    func record(_ months: [String]) {
        guard !months.isEmpty else {
            return
        }
        lock.lock()
        defer { lock.unlock() }
        loadIfNeeded()

        recent.removeAll { months.contains($0) }
        recent.append(contentsOf: months)
        if recent.count > recentMonthMemory {
            recent.removeFirst(recent.count - recentMonthMemory)
        }
        persist()
    }

    private func loadIfNeeded() {
        guard !loaded else {
            return
        }
        loaded = true
        guard let url = storeURL(),
              let data = try? Data(contentsOf: url),
              let months = try? JSONDecoder().decode([String].self, from: data) else {
            return
        }
        recent = months.suffix(recentMonthMemory)
    }

    /// Best-effort, and deliberately unthrottled: the file is a few hundred bytes
    /// and a screen changes at most every 14 seconds or so, so writing on
    /// every screen costs nothing measurable and keeps the window exact across a
    /// crash or a hard restart. Failures are ignored — a lost window just means
    /// the old, more repetitive behaviour until it is rebuilt.
    private func persist() {
        guard let url = storeURL(), let data = try? JSONEncoder().encode(recent) else {
            return
        }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: url, options: .atomic)
    }

    private func storeURL() -> URL? {
        cacheFileURL("recent-months.json")
    }
}

/// On-disk form of `PhotoTimeline`, so the last good timeline survives across
/// launches — and across periods when Lightroom is running and has removed
/// `previews.db`.
private struct CachedTimeline: Codable {
    let paths: [String]
    let times: [Int64]
}

/// What versions before the timeline cached: photos by month, without times.
private struct LegacyMonthCatalog: Codable {
    let months: [String]
    let pathsByMonth: [String: [String]]
}

/// A file in the saver's own cache directory. Note that under the
/// `legacyScreenSaver` host this resolves inside that host's container, not the
/// user's top-level `~/Library/Caches`.
private func cacheFileURL(_ name: String) -> URL? {
    guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
        return nil
    }
    return caches
        .appendingPathComponent("dev.lightpaper.Lightpaper", isDirectory: true)
        .appendingPathComponent(name)
}

/// Best-effort: writes the freshly built timeline to disk so it can be reused
/// while Lightroom is running. Failures are ignored — the cache is an optimisation.
private func saveTimelineCache(_ timeline: PhotoTimeline) {
    guard let url = cacheFileURL("timeline.json") else {
        return
    }
    do {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = try JSONEncoder().encode(CachedTimeline(paths: timeline.paths, times: timeline.times))
        try data.write(to: url, options: .atomic)
        // Superseded.
        if let legacy = cacheFileURL("month-catalog.json") {
            try? FileManager.default.removeItem(at: legacy)
        }
    } catch {
        // Ignore: a missing cache just means we rebuild or fall back next time.
    }
}

/// Reads the last timeline we saved. Stale preview paths are harmless —
/// `loadTileItem` skips any file that no longer exists.
private func loadTimelineCache() -> PhotoTimeline? {
    if let url = cacheFileURL("timeline.json"),
       let data = try? Data(contentsOf: url),
       let cached = try? JSONDecoder().decode(CachedTimeline.self, from: data),
       cached.paths.count == cached.times.count {
        return PhotoTimeline(entries: zip(cached.times, cached.paths).map { (time: $0, path: $1) })
    }

    // Only a month index from an earlier version: every photo then counts as
    // taken on "day 0" of its month, so the story still moves forward month by
    // month.
    guard let url = cacheFileURL("month-catalog.json"),
          let data = try? Data(contentsOf: url),
          let legacy = try? JSONDecoder().decode(LegacyMonthCatalog.self, from: data) else {
        return nil
    }
    var entries: [(time: Int64, path: String)] = []
    for (month, paths) in legacy.pathsByMonth {
        guard let yearMonth = Int64(month.replacingOccurrences(of: "-", with: "")) else {
            continue
        }
        entries.append(contentsOf: paths.map { (time: yearMonth * 100_000_000, path: $0) })
    }
    return PhotoTimeline(entries: entries)
}

/// Account folders that contain both the rendition map and the catalog.
private func findCatalogAccounts() -> [URL] {
    guard let libraryURL = defaultLibraryCandidates().first(where: { url in
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }) else {
        return []
    }

    guard let children = try? FileManager.default.contentsOfDirectory(
        at: libraryURL,
        includingPropertiesForKeys: [.isDirectoryKey],
        options: [.skipsHiddenFiles]
    ) else {
        return []
    }

    return children.filter { child in
        FileManager.default.fileExists(atPath: child.appendingPathComponent("previews.db").path)
            && FileManager.default.fileExists(atPath: child.appendingPathComponent("Managed Catalog.mcat").path)
    }
}

private func openReadOnlyDatabase(_ url: URL) -> OpaquePointer? {
    var db: OpaquePointer?
    // `immutable=1` skips locking and the -wal, so we can read even while
    // Lightroom holds the database open.
    let uri = url.absoluteString + "?immutable=1"
    guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
        sqlite3_close(db)
        return nil
    }
    return db
}

/// When the photo was taken, from an asset's MessagePack content blob, as a
/// `PhotoTimeline.times` value. It is stored under the key `captureDate` as an
/// ISO 8601 string — a fixstr (marker `0xA0...0xBF`) for most photos, a str8
/// (`0xD9` and a length byte) for the longer microsecond-and-offset timestamps of
/// recent imports.
private func captureTime(in bytes: UnsafeRawBufferPointer) -> Int64? {
    let key = Array("captureDate".utf8)
    let buffer = bytes.bindMemory(to: UInt8.self)
    let count = buffer.count
    let keyCount = key.count
    guard count > keyCount + 12 else {
        return nil
    }

    var i = 0
    let limit = count - keyCount - 2
    while i <= limit {
        var k = 0
        while k < keyCount && buffer[i + k] == key[k] {
            k += 1
        }
        guard k == keyCount else {
            i += 1
            continue
        }
        var start = i + keyCount + 1
        let length: Int
        switch buffer[i + keyCount] {
        case 0xA0...0xBF:
            length = Int(buffer[i + keyCount] - 0xA0)
        case 0xD9:
            length = Int(buffer[start])
            start += 1
        default:
            // The same text somewhere other than this key; keep looking.
            i += 1
            continue
        }
        // Not a date after all (an empty or malformed value); a later
        // `captureDate` may still hold one.
        guard length >= 10, start + length <= count else {
            i += 1
            continue
        }

        func number(_ offset: Int, _ digits: Int) -> Int64? {
            var value: Int64 = 0
            for j in offset..<(offset + digits) {
                let c = buffer[start + j]
                guard c >= UInt8(ascii: "0"), c <= UInt8(ascii: "9") else {
                    return nil
                }
                value = value * 10 + Int64(c - UInt8(ascii: "0"))
            }
            return value
        }
        func character(_ offset: Int, in set: String) -> Bool {
            set.utf8.contains(buffer[start + offset])
        }
        // "YYYY-MM-DD", then "THH:MM" and ":SS" when present; a malformed time of
        // day is left out rather than trusted.
        guard character(4, in: "-"), character(7, in: "-"),
              let year = number(0, 4), year > 0,
              let month = number(5, 2), (1...12).contains(month),
              let day = number(8, 2), (1...31).contains(day) else {
            i += 1
            continue
        }
        var time = ((year * 100 + month) * 100 + day) * 1_000_000
        if length >= 16, character(10, in: "T "), character(13, in: ":"),
           let hour = number(11, 2), (0...23).contains(hour),
           let minute = number(14, 2), (0...59).contains(minute) {
            var second: Int64 = 0
            if length >= 19, character(16, in: ":"), let parsed = number(17, 2), (0...60).contains(parsed) {
                second = min(parsed, 59)
            }
            time += (hour * 100 + minute) * 100 + second
        }
        return time
    }
    return nil
}

private func buildTimeline(accounts: [URL], minLongSide: Double) -> PhotoTimeline? {
    var entries: [(time: Int64, path: String)] = []

    for account in accounts {
        let previewsURL = account.appendingPathComponent("previews.db")
        let catalogURL = account.appendingPathComponent("Managed Catalog.mcat")

        // 1. Best (largest) qualifying rendition path per asset id.
        guard let previewsDB = openReadOnlyDatabase(previewsURL) else {
            continue
        }
        var bestLongSide: [Int64: Double] = [:]
        var bestPath: [Int64: String] = [:]
        var pathStmt: OpaquePointer?
        if sqlite3_prepare_v2(previewsDB, "SELECT localAssetId, longSide, path FROM RenditionPath", -1, &pathStmt, nil) == SQLITE_OK {
            while sqlite3_step(pathStmt) == SQLITE_ROW {
                let longSide = sqlite3_column_double(pathStmt, 1)
                guard longSide >= minLongSide else {
                    continue
                }
                let assetId = Int64(sqlite3_column_double(pathStmt, 0))
                if let existing = bestLongSide[assetId], existing >= longSide {
                    continue
                }
                guard let cString = sqlite3_column_text(pathStmt, 2) else {
                    continue
                }
                bestLongSide[assetId] = longSide
                bestPath[assetId] = String(cString: cString)
            }
        }
        sqlite3_finalize(pathStmt)
        sqlite3_close(previewsDB)

        guard !bestPath.isEmpty else {
            continue
        }

        // 2. Capture time per asset, joined to the rendition paths above.
        guard let catalogDB = openReadOnlyDatabase(catalogURL) else {
            continue
        }
        let query = """
        SELECT d.localDocId, r.content FROM docs d \
        JOIN revs r ON r.sequence = d.winningRevSequence \
        WHERE d.type = 'asset'
        """
        var assetStmt: OpaquePointer?
        if sqlite3_prepare_v2(catalogDB, query, -1, &assetStmt, nil) == SQLITE_OK {
            while sqlite3_step(assetStmt) == SQLITE_ROW {
                let assetId = sqlite3_column_int64(assetStmt, 0)
                guard let path = bestPath[assetId],
                      let blob = sqlite3_column_blob(assetStmt, 1) else {
                    continue
                }
                let length = Int(sqlite3_column_bytes(assetStmt, 1))
                guard length > 0 else {
                    continue
                }
                guard let time = captureTime(in: UnsafeRawBufferPointer(start: blob, count: length)) else {
                    continue
                }
                entries.append((time: time, path: path))
            }
        }
        sqlite3_finalize(assetStmt)
        sqlite3_close(catalogDB)
    }

    return PhotoTimeline(entries: entries)
}

private func defaultLibraryCandidates() -> [URL] {
    let home = FileManager.default.homeDirectoryForCurrentUser
    let pictures = home.appendingPathComponent("Pictures", isDirectory: true)
    var candidates = [
        pictures.appendingPathComponent("Lightroom Library.lrlibrary", isDirectory: true)
    ]

    if let contents = try? FileManager.default.contentsOfDirectory(
        at: pictures,
        includingPropertiesForKeys: [.isDirectoryKey],
        options: [.skipsHiddenFiles]
    ) {
        for url in contents where url.pathExtension == "lrlibrary" && !candidates.contains(url) {
            candidates.append(url)
        }
    }

    return candidates
}

private func collectSourceDirectories() -> [SourceDirectory] {
    guard let libraryURL = defaultLibraryCandidates().first(where: { url in
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }) else {
        return []
    }

    guard let children = try? FileManager.default.contentsOfDirectory(
        at: libraryURL,
        includingPropertiesForKeys: [.isDirectoryKey],
        options: [.skipsHiddenFiles]
    ) else {
        return []
    }

    var sourceDirectories: [SourceDirectory] = []
    for child in children {
        let managedCatalog = child.appendingPathComponent("Managed Catalog.mcat")
        let previews = child.appendingPathComponent("previews", isDirectory: true)
        let originals = child.appendingPathComponent("originals", isDirectory: true)

        guard FileManager.default.fileExists(atPath: managedCatalog.path)
                || FileManager.default.fileExists(atPath: previews.path)
                || FileManager.default.fileExists(atPath: originals.path) else {
            continue
        }
        if FileManager.default.fileExists(atPath: previews.path) {
            sourceDirectories.append(SourceDirectory(source: .preview, directory: previews))
        }
    }

    return sourceDirectories
}

private func collectCandidateURLs(from sourceDirectories: [SourceDirectory], limit: Int, excluding excludedURLs: Set<URL>) -> [URL] {
    var urls: [URL] = []
    var seenURLs = excludedURLs
    let leafDirectories = sourceDirectories
        .flatMap { candidateDirectories(for: $0.source, under: $0.directory) }
        .shuffled()

    for directory in leafDirectories {
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            continue
        }

        for url in contents.shuffled() {
            guard urls.count < limit else {
                return urls
            }
            guard !seenURLs.contains(url) else {
                continue
            }
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey]),
                  values.isRegularFile == true,
                  isLikelyImageURL(url) else {
                continue
            }
            seenURLs.insert(url)
            urls.append(url)
        }
    }

    return urls
}

private func candidateDirectories(for source: SourceKind, under root: URL) -> [URL] {
    switch source {
    case .preview:
        return [root] + childDirectories(under: root)
    case .original:
        let years = childDirectories(under: root)
        let dates = years.flatMap(childDirectories)
        return [root] + years + dates
    }
}

private func childDirectories(under root: URL) -> [URL] {
    guard let contents = try? FileManager.default.contentsOfDirectory(
        at: root,
        includingPropertiesForKeys: [.isDirectoryKey],
        options: [.skipsHiddenFiles]
    ) else {
        return []
    }

    return contents.filter { url in
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey]) else {
            return false
        }
        return values.isDirectory == true
    }
}

private func isLikelyImageURL(_ url: URL) -> Bool {
    let extensionName = url.pathExtension.lowercased()
    guard !extensionName.isEmpty else {
        return true
    }
    return ["jpg", "jpeg", "png", "heic", "heif", "tif", "tiff"].contains(extensionName)
}

private func loadTileItem(url: URL) -> TileItem? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? Int,
          let height = properties[kCGImagePropertyPixelHeight] as? Int else {
        return nil
    }

    let orientation = (properties[kCGImagePropertyOrientation] as? Int) ?? 1
    let swapsAxes = [5, 6, 7, 8].contains(orientation)
    let displayWidth = swapsAxes ? height : width
    let displayHeight = swapsAxes ? width : height
    guard max(displayWidth, displayHeight) >= minimumTileLongEdge else {
        return nil
    }
    return TileItem(
        url: url,
        pixelWidth: displayWidth,
        pixelHeight: displayHeight
    )
}

private struct PhotoAnalysis {
    /// A 768-dim on-device semantic embedding; `nil` when the image couldn't be
    /// decoded or the request failed.
    let featurePrint: VNFeaturePrintObservation?
    /// True when privacy detection ran and found a face or body large enough to
    /// make the photo "about a person".
    let hasProminentPerson: Bool
    /// True when the photo is blurred throughout or nearly black (see
    /// `blurryQualityScore`).
    let isBlurry: Bool
}

private final class CachedAnalysis {
    let analysis: PhotoAnalysis

    init(_ analysis: PhotoAnalysis) {
        self.analysis = analysis
    }
}

/// Analysis results keyed by preview path. Lightroom's preview files are
/// content-addressed — hash-named and never rewritten in place — so a path is a
/// stable key for the analysis of its pixels, with no need to stat for staleness.
/// This is what makes repeat screens cheap: a story told again over a stretch it
/// has covered before, or picked up by another display, finds its photos analysed.
///
/// Sized to cover the library rather than a few recent screens: stories wander
/// the whole library, so the hit rate tracks what fraction of it fits, not how
/// recently anything was used. A
/// 768-dim print is ~3KB, so a 29,503-preview library is ~90MB if fully resident;
/// the byte limit caps that at 64MB and `NSCache` sheds entries under memory
/// pressure regardless. A miss simply costs what it always cost.
private let analysisCache: NSCache<NSString, CachedAnalysis> = {
    let cache = NSCache<NSString, CachedAnalysis>()
    cache.countLimit = 20_000
    cache.totalCostLimit = 64 * 1024 * 1024
    return cache
}()

/// Approximate resident size of one cached entry: a 768-element float feature
/// print plus object overhead.
private let analysisCacheEntryCost = 768 * MemoryLayout<Float>.size + 1024

/// Decodes a small thumbnail and runs the Vision requests it needs in a single
/// pass, then checks for blur on a larger one (see `isBlurry`). The feature print
/// is always computed; face and body detection only run when `detectPeople` is
/// set. Distances between feature prints reflect how alike the
/// scenes/subjects look (not just composition), so frames from the same shoot
/// land close together. Results are memoised in `analysisCache`.
private func analyzePhoto(at url: URL, detectPeople: Bool) -> PhotoAnalysis {
    // Face/body detection only runs when asked for, so an entry cached without it
    // can't answer a `detectPeople` query — key the two variants apart rather than
    // let a privacy-mode lookup hit an entry that never ran the detectors.
    let cacheKey = "\(url.path)\(detectPeople ? "\u{0}people" : "")" as NSString
    if let cached = analysisCache.object(forKey: cacheKey) {
        return cached.analysis
    }

    // Memoise failures too: `loadTileItem` has already opened the file, so a
    // failure here means the file is unreadable rather than absent, and retrying
    // it on every screen would re-pay the decode to fail again.
    func remember(_ analysis: PhotoAnalysis) -> PhotoAnalysis {
        analysisCache.setObject(
            CachedAnalysis(analysis),
            forKey: cacheKey,
            cost: analysisCacheEntryCost
        )
        return analysis
    }

    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
              kCGImageSourceCreateThumbnailFromImageAlways: true,
              kCGImageSourceThumbnailMaxPixelSize: 360,
              kCGImageSourceShouldCache: false
          ] as CFDictionary) else {
        return remember(PhotoAnalysis(featurePrint: nil, hasProminentPerson: false, isBlurry: false))
    }

    let printRequest = VNGenerateImageFeaturePrintRequest()
    var requests: [VNRequest] = [printRequest]
    let faceRequest = detectPeople ? VNDetectFaceRectanglesRequest() : nil
    let bodyRequest = detectPeople ? VNDetectHumanRectanglesRequest() : nil
    if let faceRequest {
        requests.append(faceRequest)
    }
    if let bodyRequest {
        requests.append(bodyRequest)
    }

    let handler = VNImageRequestHandler(cgImage: thumbnail, options: [:])
    try? handler.perform(requests)

    // VN*Observation boundingBox is normalized to the image, so .height is the
    // fraction of frame height the subject occupies.
    let prominent =
        (faceRequest?.results ?? []).contains { $0.boundingBox.height >= minimumProminentFaceHeightFraction }
        || (bodyRequest?.results ?? []).contains { $0.boundingBox.height >= minimumProminentBodyHeightFraction }

    return remember(PhotoAnalysis(
        featurePrint: printRequest.results?.first as? VNFeaturePrintObservation,
        hasProminentPerson: prominent,
        isBlurry: isBlurry(source)
    ))
}

/// Whether a photo is too blurred, or too dark, to show: Vision's quality model
/// rates it poorly and no part of it is sharp. See `blurryQualityScore`.
///
/// This decodes its own, larger thumbnail rather than reuse the one feature prints
/// are made from. Prints are sensitive to the input size (the same photo at 360 and
/// 640 pixels is ~0.5 apart, against look-alike thresholds of 0.75–0.86), and blur
/// needs the extra pixels to show.
private func isBlurry(_ source: CGImageSource) -> Bool {
    guard #available(macOS 15.0, *),
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
              kCGImageSourceCreateThumbnailFromImageAlways: true,
              kCGImageSourceThumbnailMaxPixelSize: blurAnalysisLongSide,
              kCGImageSourceShouldCache: false
          ] as CFDictionary) else {
        return false
    }
    let quality = VNCalculateImageAestheticsScoresRequest()
    try? VNImageRequestHandler(cgImage: image, options: [:]).perform([quality])
    guard let score = quality.results?.first?.overallScore, score < blurryQualityScore else {
        return false
    }
    return sharpestRegion(of: image) < blurrySharpness
}

/// How sharp the sharpest part of `image` is: the largest variance of the
/// Laplacian over a `sharpnessGrid` × `sharpnessGrid` grid of tiles, on 8-bit
/// luma. A photo with one thing in focus scores as high as one sharp throughout.
private func sharpestRegion(of image: CGImage) -> Float {
    let width = image.width
    let height = image.height
    var luma = [UInt8](repeating: 0, count: width * height)
    let drawn = luma.withUnsafeMutableBytes { pixels -> Bool in
        guard let context = CGContext(
            data: pixels.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return false
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }
    // Unmeasurable counts as sharp, so a photo is never skipped for it.
    guard drawn else {
        return .infinity
    }

    var sharpest: Float = 0
    for row in 0..<sharpnessGrid {
        for column in 0..<sharpnessGrid {
            // The Laplacian needs a neighbour on every side, so the outermost
            // pixels are left out.
            let top = max(row * height / sharpnessGrid, 1)
            let bottom = min((row + 1) * height / sharpnessGrid, height - 1)
            let left = max(column * width / sharpnessGrid, 1)
            let right = min((column + 1) * width / sharpnessGrid, width - 1)
            guard top < bottom, left < right else {
                continue
            }
            var sum: Float = 0
            var squares: Float = 0
            for y in top..<bottom {
                for x in left..<right {
                    let i = y * width + x
                    let laplacian = Float(luma[i - width]) + Float(luma[i + width])
                        + Float(luma[i - 1]) + Float(luma[i + 1]) - 4 * Float(luma[i])
                    sum += laplacian
                    squares += laplacian * laplacian
                }
            }
            let count = Float((bottom - top) * (right - left))
            let mean = sum / count
            sharpest = max(sharpest, squares / count - mean * mean)
        }
    }
    return sharpest
}

/// A kept photo's feature print and capture time, for comparing later photos to.
private struct Look {
    let print: VNFeaturePrintObservation
    let captured: Int64?
}

/// What `deduplicateByLook` kept, how each looks, and how many of the input items
/// it examined to find them.
private struct Deduplicated {
    var kept: [TileItem] = []
    var looks: [Look] = []
    var consumed = 0
}

/// Drops tiles that look near-identical to one already kept — or to another frame
/// of the same moment among `seen`, the previous screen's (most of which were
/// never shown, so nothing else of theirs counts) — preserving order, so a burst
/// or a run of look-alikes is represented by its first frame. Photos of the same
/// moment (see `sameMomentSeconds`) need to look less alike to count. Also drops
/// blurred photos (see `blurryQualityScore`), so of a burst whose first frame
/// is shaken the first sharp one is kept, and with `hidePeople`, any photo that
/// prominently features a person (privacy mode). Items whose feature print can't
/// be computed are always kept rather than risk discarding something we couldn't
/// compare — but a confirmed blurred photo or prominent person is always dropped. Vision requests run here, on the background queue that calls this,
/// and never escape — so `TileItem` stays cheap and `Sendable`.
///
/// Stops as soon as `limit` tiles survive: `items` is a deliberately oversized
/// buffer (see `sampleCandidateLimit`) sized for the worst case where it is
/// nearly all look-alikes, and analysing the surplus would be pure waste. With
/// `pageBreaks`, `items` are in capture order and it also stops at a page break
/// (see `pageBreakGap`), and at a pause of at least `storyEnd` seconds, which
/// ends the story (see `lastPageMinimumPhotos`).
private func deduplicateByLook(
    _ items: [TileItem],
    hidePeople: Bool,
    limit: Int = keptTilesPerScreen,
    against seen: [Look] = [],
    pageBreaks: Bool = false,
    storyEnd: Int64? = nil
) -> Deduplicated {
    var result = Deduplicated()

    // A capture time shared by more photos than a burst takes — scans, or a batch
    // given one date in Lightroom — says nothing about the moment.
    var sharing: [Int64: Int] = [:]
    for case let time? in items.map(\.captured) {
        sharing[time, default: 0] += 1
    }
    func sameMoment(_ a: Int64?, _ b: Int64?) -> Bool {
        guard isSameMoment(a, b), let a, let b else {
            return false
        }
        return sharing[a, default: 0] <= maxBurstPhotos && sharing[b, default: 0] <= maxBurstPhotos
    }

    for (index, item) in items.enumerated() {
        guard result.kept.count < limit else {
            break
        }
        if pageBreaks, index > 0, let previous = items[index - 1].captured, let next = item.captured {
            let pause = captureSeconds(next) - captureSeconds(previous)
            if result.kept.count >= pageMinimumPhotos && pause > pageBreakGap {
                break
            }
            if let storyEnd, result.kept.count >= lastPageMinimumPhotos && pause >= storyEnd {
                break
            }
        }
        result.consumed += 1
        let analysis = analyzePhoto(at: item.url, detectPeople: hidePeople)
        if analysis.isBlurry || (hidePeople && analysis.hasProminentPerson) {
            continue
        }
        guard let print = analysis.featurePrint else {
            result.kept.append(item)
            continue
        }
        func isLookalike(_ existing: Look) -> Bool {
            var distance: Float = 0
            guard (try? existing.print.computeDistance(&distance, to: print)) != nil else {
                return false
            }
            return distance <= (sameMoment(existing.captured, item.captured)
                ? sameMomentFeaturePrintDistance
                : nearDuplicateFeaturePrintDistance)
        }
        let seenBefore = seen.contains { sameMoment($0.captured, item.captured) && isLookalike($0) }
        if !seenBefore && !result.looks.contains(where: isLookalike) {
            result.kept.append(item)
            result.looks.append(Look(print: print, captured: item.captured))
        }
    }

    return result
}

/// Whether two capture times (`PhotoTimeline.times` values) are within
/// `sameMomentSeconds` of each other. Unknown times never are, nor are times
/// without a time of day (month-only, or a bare date read as midnight).
private func isSameMoment(_ a: Int64?, _ b: Int64?) -> Bool {
    guard let a, let b,
          a / 1_000_000 % 100 != 0, b / 1_000_000 % 100 != 0,
          a % 1_000_000 != 0, b % 1_000_000 != 0 else {
        return false
    }
    return abs(captureSeconds(a) - captureSeconds(b)) <= sameMomentSeconds
}

/// Seconds since 1970 for a `PhotoTimeline.times` value, taking it as UTC — it is
/// only used for differences, so the zone doesn't matter. Days from the civil
/// date as in Howard Hinnant's `days_from_civil`.
private func captureSeconds(_ time: Int64) -> Int64 {
    let month = time / 100_000_000 % 100
    let day = time / 1_000_000 % 100
    let year = time / 10_000_000_000 - (month <= 2 ? 1 : 0)
    let era = (year >= 0 ? year : year - 399) / 400
    let yearOfEra = year - era * 400
    let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
    let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
    let days = era * 146_097 + dayOfEra - 719_468
    return days * 86_400 + time / 10_000 % 100 * 3_600 + time / 100 % 100 * 60 + time % 100
}

/// Privacy mode: when on, photos that prominently feature a person are skipped.
/// `LIGHTPAPER_HIDE_PEOPLE=1` overrides for testing (mirrors LIGHTPAPER_FORCE_MONTH);
/// otherwise the persisted screen-saver default is read.
private func hidePeopleEnabled() -> Bool {
    if let raw = ProcessInfo.processInfo.environment["LIGHTPAPER_HIDE_PEOPLE"] {
        return (raw as NSString).boolValue
    }
    let defaults = ScreenSaverDefaults(forModuleWithName: "dev.lightpaper.Lightpaper.ScreenSaver")
    return defaults?.bool(forKey: "hidePeople") ?? false
}
