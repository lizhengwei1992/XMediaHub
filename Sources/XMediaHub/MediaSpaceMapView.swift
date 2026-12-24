import SwiftUI
import AppKit
import MapKit

/// Full native map view: Apple attribution, legal links and map controls remain visible.
/// App controls and the filmstrip live outside these bounds.
struct MediaSpaceMapView: NSViewRepresentable {
    var store: MediaSpaceStore? = nil
    let items: [MediaSpaceItem]
    let selectedID: String?
    let fitRequest: Int
    let satellite: Bool
    let onSelect: (String) -> Void
    let onCluster: ([String]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> MKMapView {
        let map = MKMapView(frame: .zero)
        map.delegate = context.coordinator
        map.appearance = NSAppearance(named: .darkAqua)
        map.showsUserLocation = false
        map.showsCompass = true
        map.showsZoomControls = true
        map.showsScale = true
        map.isPitchEnabled = true
        map.isRotateEnabled = true
        map.register(MediaSpaceAnnotationView.self, forAnnotationViewWithReuseIdentifier: "media")
        map.register(MediaSpaceAnnotationView.self, forAnnotationViewWithReuseIdentifier: "cluster")
        return map
    }
    func updateNSView(_ map: MKMapView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        if coordinator.satellite != satellite {
            coordinator.satellite = satellite
            if satellite {
                map.preferredConfiguration = MKHybridMapConfiguration(elevationStyle: .realistic)
            } else {
                let config = MKStandardMapConfiguration(elevationStyle: .flat, emphasisStyle: .muted)
                config.pointOfInterestFilter = .excludingAll
                map.preferredConfiguration = config
            }
        }
        let valid = items.filter { $0.location?.isMappable == true }
        let nextIDs = Set(valid.map(\.id))
        let revised = Set(valid.compactMap { item -> String? in
            guard let old = coordinator.annotations[item.id]?.item,
                  old.location != item.location || old.thumbnailPath != item.thumbnailPath else { return nil }
            return item.id
        })
        let changed = !revised.isEmpty || nextIDs != Set(coordinator.annotations.keys)
        if changed {
            let removed = coordinator.annotations.filter { !nextIDs.contains($0.key) || revised.contains($0.key) }
            map.removeAnnotations(Array(removed.values))
            for key in removed.keys { coordinator.annotations.removeValue(forKey: key) }
            var additions: [MediaSpaceAnnotation] = []
            for item in valid where coordinator.annotations[item.id] == nil {
                let annotation = MediaSpaceAnnotation(item: item)
                coordinator.annotations[item.id] = annotation
                additions.append(annotation)
            }
            map.addAnnotations(additions)
        }
        if coordinator.fitRequest != fitRequest || (!coordinator.hasFitted && !valid.isEmpty) {
            coordinator.fitRequest = fitRequest
            coordinator.hasFitted = true
            fit(map, annotations: Array(coordinator.annotations.values))
        }
        if coordinator.selectedID != selectedID {
            coordinator.selectedID = selectedID
            if let selectedID, let annotation = coordinator.annotations[selectedID] {
                // Selecting from the filmstrip may reveal a point outside the current viewport.
                if !map.visibleMapRect.contains(MKMapPoint(annotation.coordinate)) {
                    map.setCenter(annotation.coordinate, animated: false)
                }
            }
            for annotation in map.annotations {
                if let view = map.view(for: annotation) as? MediaSpaceAnnotationView {
                    coordinator.configure(view, annotation: annotation)
                }
            }
        }
    }
    static func dismantleNSView(_ map: MKMapView, coordinator: Coordinator) {
        map.delegate = nil
        map.removeAnnotations(map.annotations)
        coordinator.annotations.removeAll()
    }
    private func fit(_ map: MKMapView, annotations: [MediaSpaceAnnotation]) {
        guard !annotations.isEmpty else { return }
        if annotations.count == 1, let coordinate = annotations.first?.coordinate {
            map.setRegion(MKCoordinateRegion(center: coordinate, latitudinalMeters: 5000, longitudinalMeters: 5000), animated: false)
        } else {
            map.showAnnotations(annotations, animated: false)
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var parent: MediaSpaceMapView
        var annotations: [String: MediaSpaceAnnotation] = [:]
        var fitRequest: Int?
        var hasFitted = false
        var satellite: Bool?
        var selectedID: String?
        private var pendingSelection: ObjectIdentifier?
        init(_ parent: MediaSpaceMapView) { self.parent = parent }

        func mapView(_ mapView: MKMapView, viewFor annotation: any MKAnnotation) -> MKAnnotationView? {
            guard annotation is MediaSpaceAnnotation || annotation is MKClusterAnnotation else { return nil }
            let isCluster = annotation is MKClusterAnnotation
            guard let view = mapView.dequeueReusableAnnotationView(withIdentifier: isCluster ? "cluster" : "media", for: annotation) as? MediaSpaceAnnotationView else { return nil }
            view.clusteringIdentifier = isCluster ? nil : "media-space"
            view.displayPriority = isCluster ? .required : .defaultHigh
            view.collisionMode = .rectangle
            view.canShowCallout = false
            configure(view, annotation: annotation)
            return view
        }
        func configure(_ view: MediaSpaceAnnotationView, annotation: any MKAnnotation) {
            view.activate = { [weak self] marker in
                guard let self, let annotation = marker.annotation else { return }
                self.open(annotation)
            }
            if let single = annotation as? MediaSpaceAnnotation {
                view.present(store: parent.store, item: single.item, count: 1, selected: single.item.id == parent.selectedID)
            } else if let cluster = annotation as? MKClusterAnnotation {
                let members = cluster.memberAnnotations.compactMap { $0 as? MediaSpaceAnnotation }.sorted { $0.item.id < $1.item.id }
                if let cover = members.first {
                    view.present(store: parent.store, item: cover.item, count: members.count,
                                 selected: members.contains { $0.item.id == parent.selectedID })
                }
            }
        }
        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            // Native selection is only a click signal. Keeping it across camera changes
            // lets MapKit transfer a selected member to a cluster asynchronously, which
            // must not become a new user-selected collection. Store drives visual focus.
            guard let annotation = view.annotation else { return }
            mapView.deselectAnnotation(annotation, animated: false)
            open(annotation)
            if parent.store != nil, let group = annotation as? MKClusterAnnotation {
                mapView.showAnnotations(group.memberAnnotations, animated: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            }
        }
        private func open(_ annotation: any MKAnnotation) {
            // The click recognizer and MapKit delegate may report the same native click.
            let token = ObjectIdentifier(annotation)
            guard pendingSelection != token else { return }
            pendingSelection = token
            DispatchQueue.main.async { [weak self] in
                if self?.pendingSelection == token { self?.pendingSelection = nil }
            }
            if let item = (annotation as? MediaSpaceAnnotation)?.item {
                DispatchQueue.main.async { [weak self] in self?.parent.onSelect(item.id) }
            } else if let cluster = annotation as? MKClusterAnnotation {
                let members = cluster.memberAnnotations.compactMap { $0 as? MediaSpaceAnnotation }.sorted { $0.item.id < $1.item.id }
                let ids = members.map { $0.item.id }
                DispatchQueue.main.async { [weak self] in self?.parent.onCluster(ids) }
            }
        }
    }
}

final class MediaSpaceAnnotation: NSObject, MKAnnotation {
    let item: MediaSpaceItem
    @objc dynamic var coordinate: CLLocationCoordinate2D
    var title: String? { item.filename }
    init(item: MediaSpaceItem) {
        self.item = item
        coordinate = CLLocationCoordinate2D(latitude: item.location?.latitude ?? 0, longitude: item.location?.longitude ?? 0)
        super.init()
    }
}

final class MediaSpaceAnnotationView: MKAnnotationView {
    var activate: ((MediaSpaceAnnotationView) -> Void)?
    private var host: NSHostingView<MediaSpaceMapCover>?
    private var presentationKey: String?
    override init(annotation: (any MKAnnotation)?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        frame = NSRect(x: 0, y: 0, width: 78, height: 78)
        centerOffset = NSPoint(x: 0, y: -35)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(openMarker)))
    }
    required init?(coder: NSCoder) { super.init(coder: coder) }
    override func prepareForReuse() {
        super.prepareForReuse()
        host?.removeFromSuperview(); host = nil; presentationKey = nil; activate = nil
    }
    @objc private func openMarker() { activate?(self) }
    override func accessibilityPerformPress() -> Bool {
        guard let activate, annotation != nil else { return false }
        activate(self)
        return true
    }
    func present(store: MediaSpaceStore?, item: MediaSpaceItem, count: Int, selected: Bool) {
        let key = "\(item.id)-\(item.thumbnailPath ?? "")-\(count)-\(selected)"
        guard key != presentationKey else { return }
        presentationKey = key
        let content = MediaSpaceMapCover(store: store, item: item, count: count, selected: selected)
        if let host { host.rootView = content }
        else {
            let next = NSHostingView(rootView: content)
            next.frame = bounds; next.autoresizingMask = [.width, .height]
            addSubview(next); host = next
        }
        setAccessibilityLabel(count > 1 ? "\(count) 份素材的地点集合" : item.filename)
    }
}

private struct MediaSpaceMapCover: View {
    var store: MediaSpaceStore? = nil
    let item: MediaSpaceItem
    let count: Int
    let selected: Bool
    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                if count > 1 {
                    RoundedRectangle(cornerRadius: 8).fill(Color(red: 0.24, green: 0.35, blue: 0.39)).frame(width: 58, height: 51).rotationEffect(.degrees(-9)).offset(x: -3, y: -4)
                    RoundedRectangle(cornerRadius: 8).fill(Color(red: 0.32, green: 0.44, blue: 0.47)).frame(width: 58, height: 51).rotationEffect(.degrees(7)).offset(x: 3, y: -2)
                }
                Group {
                    if let store { MediaSpaceThumbnail(store: store, item: item) }
                    else { WorkbenchImage(url: item.thumbnailPath.map(URL.init(fileURLWithPath:)), symbol: "photo") }
                }.frame(width: 60, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(selected ? WorkspaceTheme.mint : .white.opacity(0.9), lineWidth: selected ? 3 : 2))
                    .overlay(alignment: .bottomTrailing) {
                        if count > 1 {
                            Text("\(count)").font(.system(size: 10, weight: .bold, design: .monospaced))
                                .padding(.horizontal, 5).padding(.vertical, 3)
                                .foregroundStyle(.black).background(WorkspaceTheme.mint, in: RoundedRectangle(cornerRadius: 4)).offset(x: 4, y: 4)
                        }
                    }
            }.frame(width: 74, height: 64)
            Image(systemName: "triangle.fill").font(.system(size: 9)).rotationEffect(.degrees(180))
                .foregroundStyle(selected ? WorkspaceTheme.mint : .white).offset(y: -3)
        }.shadow(color: .black.opacity(0.4), radius: 4, y: 2).allowsHitTesting(false)
    }
}
