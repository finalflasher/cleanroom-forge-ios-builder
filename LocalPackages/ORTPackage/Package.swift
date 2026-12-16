// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ORTPackage",
    platforms: [
        .iOS(.v15)
    ],
    products: [
        .library(
            name: "ORTPackage",
            targets: ["ORTStub"]
        )
    ],
    targets: [
        .target(
            name: "ORTStub",
            dependencies: ["onnxruntime"],
            path: "Sources/ORTStub",
            linkerSettings: [
                .linkedFramework("Foundation"),
                .linkedFramework("CoreML"),
                .linkedFramework("Accelerate"),
                .linkedLibrary("c++")
            ]
        ),
        .binaryTarget(
            name: "onnxruntime",
            url: "https://github.com/fdddf/sherpa-onnx-spm/releases/download/1.13.8/onnxruntime.xcframework.zip",
            checksum: "dc2ceefa314357543b7a6a309432947600ead338acf6f879ec7da168ede0a7e7"
        )
    ]
)
