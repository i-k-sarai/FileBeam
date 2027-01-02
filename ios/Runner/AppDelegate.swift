import Flutter
import AVFoundation
import PhotosUI
import UIKit
import UniformTypeIdentifiers

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "FileBeamVaultBackup") {
      let channel = FlutterMethodChannel(
        name: "com.filebeam/vault_backup",
        binaryMessenger: registrar.messenger()
      )
      channel.setMethodCallHandler { call, result in
        guard call.method == "excludeVaultFromBackup" else {
          result(FlutterMethodNotImplemented)
          return
        }
        do {
          let manager = FileManager.default
          let directories: [FileManager.SearchPathDirectory] = [.applicationSupportDirectory, .documentDirectory]
          for directory in directories {
            for base in manager.urls(for: directory, in: .userDomainMask) {
              var vault = base.appendingPathComponent(".vault", isDirectory: true)
              guard manager.fileExists(atPath: vault.path) else { continue }
              let info = try vault.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
              guard info.isDirectory == true, info.isSymbolicLink != true else { continue }
              var values = URLResourceValues()
              values.isExcludedFromBackup = true
              try vault.setResourceValues(values)
            }
          }
          result(nil)
        } catch {
          result(FlutterError(code: "vault_backup_policy", message: "Could not exclude the Vault from backup.", details: nil))
        }
      }
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "FileBeamMediaThumbnail") {
      FileBeamMediaThumbnail.register(with: registrar)
    }
    guard let registrar = engineBridge.pluginRegistry.registrar(
      forPlugin: "FileBeamGalleryPicker"
    ) else {
      return
    }
    FileBeamGalleryPicker.register(with: registrar)
  }
}

private final class FileBeamGalleryPicker: NSObject, FlutterPlugin, PHPickerViewControllerDelegate {
  private let registrar: FlutterPluginRegistrar
  private var pendingResult: FlutterResult?

  private init(registrar: FlutterPluginRegistrar) {
    self.registrar = registrar
  }

  static func register(with registrar: FlutterPluginRegistrar) {
    let instance = FileBeamGalleryPicker(registrar: registrar)
    let channel = FlutterMethodChannel(
      name: "com.filebeam/gallery_picker",
      binaryMessenger: registrar.messenger()
    )
    registrar.addMethodCallDelegate(instance, channel: channel)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard call.method == "pickMultipleMedia" else {
      result(FlutterMethodNotImplemented)
      return
    }
    guard pendingResult == nil else {
      result(FlutterError(code: "picker_busy", message: "The media picker is already open.", details: nil))
      return
    }
    guard #available(iOS 14.0, *), let presenter = registrar.viewController else {
      result(FlutterError(code: "picker_unavailable", message: "The iOS media picker is unavailable.", details: nil))
      return
    }

    var configuration = PHPickerConfiguration(photoLibrary: .shared())
    configuration.filter = .any(of: [.images, .videos])
    configuration.selectionLimit = 0
    configuration.preferredAssetRepresentationMode = .current

    let picker = PHPickerViewController(configuration: configuration)
    picker.delegate = self
    pendingResult = result
    presenter.present(picker, animated: true)
  }

  @available(iOS 14.0, *)
  func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    picker.dismiss(animated: true)
    guard !results.isEmpty else {
      finish(with: [])
      return
    }

    let group = DispatchGroup()
    let lock = NSLock()
    var pickedFiles = [[String: String]?](repeating: nil, count: results.count)
    var failures: [String] = []

    for (index, item) in results.enumerated() {
      let provider = item.itemProvider
      guard let typeIdentifier = provider.registeredTypeIdentifiers.first(where: { identifier in
        guard let type = UTType(identifier) else { return false }
        return type.conforms(to: .image) || type.conforms(to: .movie)
      }) else {
        lock.lock()
        failures.append("Selected media has no supported file representation.")
        lock.unlock()
        continue
      }

      group.enter()
      provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { sourceURL, error in
        defer { group.leave() }
        guard let sourceURL else {
          lock.lock()
          failures.append(error?.localizedDescription ?? "Could not read a selected media file.")
          lock.unlock()
          return
        }

        let suggestedName = provider.suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceName = sourceURL.lastPathComponent
        var fileName = (suggestedName?.isEmpty == false ? suggestedName! : sourceName)
        fileName = URL(fileURLWithPath: fileName).lastPathComponent
        if URL(fileURLWithPath: fileName).pathExtension.isEmpty {
          let fileExtension = sourceURL.pathExtension.isEmpty
            ? (UTType(typeIdentifier)?.preferredFilenameExtension ?? "")
            : sourceURL.pathExtension
          if !fileExtension.isEmpty {
            fileName += ".\(fileExtension)"
          }
        }

        let destination = FileManager.default.temporaryDirectory
          .appendingPathComponent("\(UUID().uuidString)-\(fileName)")
        do {
          try FileManager.default.copyItem(at: sourceURL, to: destination)
          lock.lock()
          pickedFiles[index] = ["path": destination.path, "name": fileName]
          lock.unlock()
        } catch {
          lock.lock()
          failures.append("\(fileName): \(error.localizedDescription)")
          lock.unlock()
        }
      }
    }

    group.notify(queue: .main) {
      let files = pickedFiles.compactMap { $0 }
      if files.isEmpty && !failures.isEmpty {
        self.finish(
          with: FlutterError(
            code: "media_read_failed",
            message: "Could not prepare the selected media.",
            details: failures.joined(separator: "\n")
          )
        )
      } else {
        self.finish(with: files)
      }
    }
  }

  private func finish(with value: Any) {
    let callback = pendingResult
    pendingResult = nil
    callback?(value)
  }
}

private final class FileBeamMediaThumbnail: NSObject, FlutterPlugin {
  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "com.filebeam/media_thumbnail",
      binaryMessenger: registrar.messenger()
    )
    registrar.addMethodCallDelegate(FileBeamMediaThumbnail(), channel: channel)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard call.method == "video",
          let args = call.arguments as? [String: Any],
          let path = args["path"] as? String else {
      result(nil)
      return
    }
    DispatchQueue.global(qos: .utility).async {
      let asset = AVURLAsset(url: URL(fileURLWithPath: path))
      let generator = AVAssetImageGenerator(asset: asset)
      generator.appliesPreferredTrackTransform = true
      generator.maximumSize = CGSize(width: 112, height: 112)
      let image = try? generator.copyCGImage(at: .zero, actualTime: nil)
      let data = image.flatMap { UIImage(cgImage: $0).pngData() }
      DispatchQueue.main.async {
        if let data = data {
          result(FlutterStandardTypedData(bytes: data))
        } else {
          result(nil)
        }
      }
    }
  }
}
