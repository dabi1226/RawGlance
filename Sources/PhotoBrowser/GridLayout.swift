import AppKit

/// 缩略图墙的排版：**先定一行几张，再由窗口宽度算出每张多大**。
///
/// 这是苹果相册的做法，也是这个布局存在的唯一理由：列数是用户的选择，窗口缩放只改变照片的
/// 尺寸，不改变一行的张数。`NSCollectionViewFlowLayout` 做不到这一点——它接受的是"格子多大"
/// 然后按可用宽度塞尽量多个，所以窗口一变列数就变。
///
/// 尺寸由布局自己从 `collectionView.bounds.width` 算出来（`itemSize` 是只读的计算值），
/// 调用方只负责设置 `columns` / `gap` / `sectionInset`。
final class GridLayout: NSCollectionViewLayout {
    /// 一行几张。这是这个布局唯一的"尺寸"输入。
    var columns: Int = 5 {
        didSet { if columns != oldValue, !isConfiguring { invalidateLayout() } }
    }
    /// 两格之间的缝，横竖一样宽。
    var gap: CGFloat = 12 {
        didSet { if gap != oldValue, !isConfiguring { invalidateLayout() } }
    }
    var sectionInset: NSEdgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0) {
        didSet { if !NSEdgeInsetsEqual(sectionInset, oldValue), !isConfiguring { invalidateLayout() } }
    }

    /// 一格的照片区边长。照片区永远是正方形，宽度等于格子宽。
    private(set) var photoArea: CGFloat = 0
    /// 照片区下方预留的文件名标题高度（关闭文件名时为 0）。适应与正方形两种排列共用同一高度，切换比例不改行高。
    var captionHeight: CGFloat = 0 { didSet { if captionHeight != oldValue, !isConfiguring { invalidateLayout() } } }

    private var itemCount = 0
    private var columnCount = 1
    private var tileHeight: CGFloat = 1
    private var left: CGFloat = 0
    private var pitchX: CGFloat = 1
    /// 一行的步进（格高 + 缝）。滚动方向的落点外推要用它换算"第几行"，所以暴露出来。
    private(set) var pitchY: CGFloat = 1
    private var contentSize: CGSize = .zero

    /// 一次改完所有几何输入，**只失效一次**。
    ///
    /// 换档位要同时改列数、缝、名字高度，每个 `didSet` 各自 `invalidateLayout()` 就会在中间
    /// 排出半新半旧的版面（列数是新的、名字高度还是旧的），滚动锚点按那种版面算出来的位置
    /// 是错的。这里先把值全落定，最后统一失效一次。
    func configure(columns: Int, gap: CGFloat, captionHeight: CGFloat, sectionInset: NSEdgeInsets) {
        let changed = self.columns != columns
            || self.gap != gap
            || self.captionHeight != captionHeight
            || !NSEdgeInsetsEqual(self.sectionInset, sectionInset)
        isConfiguring = true
        self.columns = columns
        self.gap = gap
        self.captionHeight = captionHeight
        self.sectionInset = sectionInset
        isConfiguring = false
        if changed { invalidateLayout() }
    }

    /// `configure` 期间压住 `didSet` 里的单点失效，避免一次改动被拆成好几次重排。
    private var isConfiguring = false

    override func prepare() {
        super.prepare()
        guard let collection = collectionView else { return }
        let count = collection.numberOfItems(inSection: 0)
        itemCount = count
        let clipWidth = collection.enclosingScrollView?.contentView.bounds.width ?? 0
        let width = clipWidth > 0 ? clipWidth : collection.bounds.width
        let available = max(1, width - sectionInset.left - sectionInset.right)
        columnCount = max(1, columns)
        // 一行正好铺满可用宽度：缝隙固定，照片尺寸是算出来的结果。
        let area = max(1, (available - CGFloat(columnCount - 1) * gap) / CGFloat(columnCount))
        photoArea = area
        let filled = CGFloat(columnCount) * area + CGFloat(columnCount - 1) * gap
        left = sectionInset.left + max(0, (available - filled) / 2)
        tileHeight = area + (captionHeight > 0 ? captionHeight + 4 : 0)
        pitchX = area + gap
        pitchY = tileHeight + gap

        let rows = count == 0 ? 0 : (count - 1) / columnCount + 1
        contentSize = CGSize(width: width,
                             height: sectionInset.top + sectionInset.bottom
                                 + CGFloat(rows) * tileHeight
                                 + CGFloat(max(0, rows - 1)) * gap)
    }

    override var collectionViewContentSize: CGSize { contentSize }

    /// 框选松手时也要覆盖已回收的行，不为它们创建格子或布局属性。
    func candidateIndices(in rect: CGRect) -> Range<Int> {
        let region = rect.intersection(CGRect(origin: .zero, size: contentSize))
        guard itemCount > 0, pitchY > 0, !region.isEmpty else { return 0..<0 }
        let firstRow = max(0, Int(floor((region.minY - sectionInset.top) / pitchY)))
        let lastRow = min((itemCount - 1) / columnCount, Int(floor((region.maxY - sectionInset.top) / pitchY)))
        guard firstRow <= lastRow else { return 0..<0 }
        return firstRow * columnCount..<min(itemCount, (lastRow + 1) * columnCount)
    }

    func photoAreaFrame(at index: Int) -> CGRect {
        CGRect(x: left + CGFloat(index % columnCount) * pitchX,
               y: sectionInset.top + CGFloat(index / columnCount) * pitchY,
               width: photoArea, height: photoArea)
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [NSCollectionViewLayoutAttributes] {
        // Only construct attributes for intersecting rows, even with 100,000 files.
        candidateIndices(in: rect).compactMap {
            let attribute = layoutAttributesForItem(at: IndexPath(item: $0, section: 0))!
            return attribute.frame.intersects(rect) ? attribute : nil
        }
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> NSCollectionViewLayoutAttributes? {
        guard indexPath.section == 0, indexPath.item >= 0, indexPath.item < itemCount else { return nil }
        let attribute = NSCollectionViewLayoutAttributes(forItemWith: indexPath)
        var frame = photoAreaFrame(at: indexPath.item)
        frame.size.height = tileHeight
        attribute.frame = frame
        return attribute
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        // AppKit may already have written collectionView.bounds by the time
        // it asks. Compare against the width that actually produced the rows.
        abs(newBounds.width - contentSize.width) > 0.05
    }
}
