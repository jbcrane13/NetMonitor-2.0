/// Keeps the heatmap and its survey while other pages are open (#708). Made when the heatmap first opens.
@MainActor
final class KeptHeatmap {
    static let shared = KeptHeatmap()
    private(set) lazy var model = make()
    private let make: @MainActor () -> WiFiHeatmapViewModel

    init(make: @escaping @MainActor () -> WiFiHeatmapViewModel = { WiFiHeatmapViewModel() }) {
        self.make = make
    }
}
