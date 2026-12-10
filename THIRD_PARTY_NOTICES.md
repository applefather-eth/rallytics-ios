# Third-party components

- The iOS app integrates the Ultralytics YOLO11x pose model. Its original weights are available from [Ultralytics](https://github.com/ultralytics/assets/releases/tag/v8.3.0), and [Ultralytics documents AGPL-3.0 and Enterprise licensing for YOLO11](https://docs.ultralytics.com/models/yolo11/). The extraction and conversion recipe pins the upstream asset's SHA-256 and its conversion dependencies. The generated Core ML bundle is not checked into this repository.
- Swift Package Manager dependencies retain their own licenses. The Xcode project lists the upstream repositories; `Package.resolved` pins their versions. See each upstream package's license and notices before redistribution.
- The AGPL-3.0 text is in [LICENSE](LICENSE).
