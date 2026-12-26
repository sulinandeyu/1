// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MasterCameraDecisionCore",
    platforms: [.iOS(.v17), .macOS(.v13)],
    products: [
        .library(name: "MasterCameraDecisionCore", targets: ["MasterCameraDecisionCore"])
    ],
    targets: [
        .target(
            name: "MasterCameraDecisionCore",
            path: "MasterCamera",
            exclude: [
                "App",
                "Assets.xcassets",
                "Camera",
                "Configuration",
                "MLModels",
                "Models",
                "ODDResources",
                "Processing",
                "Storage/PhotoLibraryManager.swift",
                "Utilities",
                "ViewModels",
                "Views",
                "Analysis/PhotoAnalyzer.swift",
                "Analysis/SkySegmentationService.swift",
                "ImageEngine/CoreImageRenderer.swift",
                "ImageEngine/LocalAdjustmentProcessor.swift",
                "ImageEngine/ODDEngine.swift",
                "ImageEngine/ODDVision.swift",
                "ImageEngine/ODDExport.swift",
                "ImageEngine/ODDMemory.swift",
                "ImageEngine/ODDFeedback.inc",
                "ImageEngine/ODDPrint.c",
                "ImageEngine/ODDPrint.h",
                "ImageEngine/ODDStyles.inc",
                "ImageEngine/SkinTextureProtectionProcessor.swift",
                "ImageEngine/SkyAdjustmentProcessor.swift"
            ],
            sources: [
                "Analysis/PhotoAnalysis.swift",
                "Analysis/PhotoProblemDetector.swift",
                "ImageEngine/AutomaticEditingRecipe.swift",
                "ImageEngine/CinematicImagingEngines.swift",
                "ImageEngine/DisplayRGBFilmCube.swift",
                "PhotographerAI/PhotographyDecision.swift",
                "PhotographerAI/PhotographyDecisionEngine.swift",
                "PhotographerAI/PhotographyReferenceMatcher.swift",
                "PhotographerAI/AutomaticPhotographyDirectorV2.swift",
                "PhotographerAI/SceneStrategy.swift",
                "QualityControl/QualityCheckResult.swift",
                "Storage/OriginalPhotoRetentionStore.swift"
            ],
            resources: [.process("ReferenceData")]
        ),
        .testTarget(
            name: "MasterCameraDecisionCoreTests",
            dependencies: ["MasterCameraDecisionCore"],
            path: "MasterCameraDecisionCoreTests"
        )
    ]
)
