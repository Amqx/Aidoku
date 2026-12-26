// swift-tools-version:5.9
import PackageDescription

// Built by `ffi/build-xcframework.sh` in the cfsolve fork.
let package = Package(
    name: "CFSolve",
    platforms: [.iOS(.v15)],
    products: [.library(name: "CFSolve", targets: ["CFSolve"])],
    targets: [.binaryTarget(name: "CFSolve", path: "CFSolve.xcframework")]
)
