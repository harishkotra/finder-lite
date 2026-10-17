// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FinderLite",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "finder-lite", targets: ["FinderLite"])
    ],
    targets: [
        // Official prebuilt llama.cpp Apple framework (Metal enabled), pinned by release + checksum.
        .binaryTarget(
            name: "llama",
            url: "https://github.com/ggml-org/llama.cpp/releases/download/b11706/llama-b11706-xcframework.zip",
            checksum: "9da6066024821f0851da91c1f1af900db31ea5464909961dc8cc8ae972855f64"
        ),
        .target(
            name: "FinderLiteCore",
            dependencies: ["llama"],
            linkerSettings: [
                .linkedFramework("Accelerate"),
                .linkedFramework("PDFKit"),
                .linkedFramework("AppKit"),
            ]
        ),
        .executableTarget(
            name: "FinderLite",
            dependencies: ["FinderLiteCore"],
            linkerSettings: [
                .linkedFramework("PDFKit"),
                .linkedFramework("AppKit"),
            ]
        ),
    ],
    swiftLanguageModes: [.v5]
)
