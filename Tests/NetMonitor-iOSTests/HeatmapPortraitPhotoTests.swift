import NetMonitorCore
import SwiftUI
import Testing
import UIKit
@testable import NetMonitor_iOS

// MARK: - A portrait photo as the plan (#1275)

extension HeatmapPlanShapeTests {
    /// A portrait phone photo is stored on its side with an orientation mark. A point on a wall stays on it (#1275).
    @Test func aPortraitPhotoIsSavedUprightAndItsPointStaysOnTheWall() async throws {
        let photo = try portraitPhoto()
        let folder = throwawayHeatmapFolder()
        let files = HeatmapFileManager(directory: folder)
        let vm = HeatmapSurveyViewModel(service: MockHeatmapService(), fileManager: files)
        try vm.importFloorPlan(imageData: photo, name: "Flat")
        await vm.takeMeasurement(at: CGPoint(x: 0.25, y: 0.5))

        let saved = try files.load(from: folder.appendingPathComponent("Flat.netmonsurvey"))
        #expect(saved.floorPlan.pixelWidth == 300)
        #expect(saved.floorPlan.pixelHeight == 400)
        #expect(saved.floorPlan.imageData == photo)
        #expect(saved.measurementPoints.map(\.floorPlanX) == [0.25])

        let page = try #require(ImageRenderer(content: HeatmapCanvasView(viewModel: vm).frame(width: 300, height: 400)).cgImage)
        let shared = try #require(vm.exportImage()?.cgImage)
        for (name, picture) in [("page", page), ("shared", shared)] {
            let (width, height) = (CGFloat(picture.width), CGFloat(picture.height))
            let dot = try pixel(of: picture, x: width * 0.25, y: height * 0.5)
            #expect(dot[1] > 100, "\(name): the dot's white middle: \(dot)")
            let wall = try pixel(of: picture, x: width * 0.25, y: height * 0.4)
            #expect(wall[0] > 200 && wall[1] < 60, "\(name): the wall, above the dot: \(wall)")
            let room = try pixel(of: picture, x: width * 0.35, y: height * 0.4)
            #expect(room[1] > 200, "\(name): no wall beside it: \(room)")
        }
    }

    /// Its points were placed on the wide canvas, so turning its size would move them (#1275).
    @Test func aSurveySavedWithTheOldSizeKeepsIt() async throws {
        let folder = throwawayHeatmapFolder()
        let (files, file) = (HeatmapFileManager(directory: folder), folder.appendingPathComponent("Flat.netmonsurvey"))
        let plan = try FloorPlan(imageData: portraitPhoto(), widthMeters: 8, heightMeters: 6, pixelWidth: 400, pixelHeight: 300)
        let old = MeasurementPoint(floorPlanX: 0.36, floorPlanY: 0.5, rssi: -50)
        try files.save(project: SurveyProject(name: "Flat", floorPlan: plan, measurementPoints: [old]), to: file)
        let vm = HeatmapSurveyViewModel(service: MockHeatmapService(), fileManager: files)
        try vm.loadProject(from: file)
        await vm.takeMeasurement(at: CGPoint(x: 0.5, y: 0.5))

        let saved = try files.load(from: file)
        #expect(saved.floorPlan == plan)
        #expect(saved.measurementPoints.map(\.floorPlanX) == [0.36, 0.5])
    }

    /// 400 x 300 stored pixels that show as 300 x 400, with a red wall from 20 to 30% of the width.
    private func portraitPhoto() throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let sideways = UIGraphicsImageRenderer(size: CGSize(width: 400, height: 300), format: format).image {
            UIColor.white.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
            UIColor.red.setFill()
            $0.fill(CGRect(x: 0, y: 210, width: 400, height: 30))
        }
        let pixels = try #require(sideways.cgImage)
        let photo = try #require(UIImage(cgImage: pixels, scale: 1, orientation: .right).jpegData(compressionQuality: 1))
        let read = try #require(UIImage(data: photo))
        try #require(read.imageOrientation == .right && read.cgImage?.width == 400, "stored on its side, with a mark")
        return photo
    }
}
