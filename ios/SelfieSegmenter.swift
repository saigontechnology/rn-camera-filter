//
//  SelfieSegmenter.swift
//  VisionCameraBackgroundFilter
//
//  The segmentation core. Deliberately NOT a Nitro HybridObject: no mask ever
//  crosses into JS. Both the live renderer and the offline bake own an instance
//  and call `segment` directly, which is what keeps the two paths producing
//  identical masks.
//

import CoreVideo
import Foundation
import Vision

/// How much time the segmenter may spend on a frame.
enum SegmentationQuality {
  /// Fallback only — see `SelfieSegmenter.segment`. Never requested directly.
  case fast
  /// Live preview — must fit inside a frame interval.
  case balanced
  /// Offline bake — no frame deadline, so we can afford the better model.
  case accurate

  var requestLevel: VNGeneratePersonSegmentationRequest.QualityLevel {
    switch self {
    case .fast: return .fast
    case .balanced: return .balanced
    case .accurate: return .accurate
    }
  }

  /// The next lighter model to try when this one cannot run, or nil at the bottom.
  var fallback: SegmentationQuality? {
    switch self {
    case .accurate: return .balanced
    case .balanced: return .fast
    case .fast: return nil
    }
  }
}

enum SegmentationUnsupportedReason: String {
  case osVersion = "os-version"
  case noModel = "no-model"
  case unsupportedDevice = "unsupported-device"
}

final class SelfieSegmenter {
  /// `VNGeneratePersonSegmentationRequest` is iOS 15+.
  static var isSupported: Bool {
    if #available(iOS 15.0, *) {
      return true
    }
    return false
  }

  static var unsupportedReason: SegmentationUnsupportedReason? {
    isSupported ? nil : .osVersion
  }

  /// Reused across frames — `VNSequenceRequestHandler` keeps Vision's internal
  /// state warm, which is the difference between hitting 30fps and not.
  private let sequenceHandler = VNSequenceRequestHandler()
  private var request: VNGeneratePersonSegmentationRequest?
  private var quality: SegmentationQuality
  /// `segment` can mutate the request on failure, and the offline bake's CoreImage
  /// handler is invoked from more than one AVFoundation thread.
  ///
  /// Intentionally held across the whole `perform` call, not just the request swap:
  /// `VNSequenceRequestHandler` and the request's `results` are not thread-safe, so
  /// narrowing it would race two frames through the same handler.
  private let lock = NSLock()

  /// Whether a thrown error steps down to a lighter model (and, at the bottom,
  /// records `failure`). Only the offline bake opts in — see `init`.
  private let allowsFallback: Bool

  /**
   * The error that made Vision unusable, once every quality level has failed.
   *
   * Set at most once, and from then on `segment` returns nil without calling Vision
   * at all. Callers that need to tell "no person in this frame" from "segmentation
   * cannot run here" — the offline bake, which would otherwise spend minutes
   * re-encoding a clip it can never composite — read this.
   */
  var failure: Error? {
    lock.lock()
    defer { lock.unlock() }
    return storedFailure
  }
  private var storedFailure: Error?

  /// - Parameter allowsFallback: Step down to a lighter model when Vision throws,
  ///   and give up for good once `.fast` has failed too. Off by default, and meant
  ///   for the offline bake only: the live renderer is a process-wide singleton, so
  ///   a permanent `failure` there would switch background segmentation off until
  ///   the app restarts, with nothing reporting it. Without fallback a throw just
  ///   returns nil for that frame and the next frame tries again.
  init(quality: SegmentationQuality, allowsFallback: Bool = false) {
    self.quality = quality
    self.allowsFallback = allowsFallback
    self.request = Self.makeRequest(quality: quality)
  }

  private static func makeRequest(quality: SegmentationQuality) -> VNGeneratePersonSegmentationRequest? {
    guard #available(iOS 15.0, *) else { return nil }
    let request = VNGeneratePersonSegmentationRequest()
    request.qualityLevel = quality.requestLevel
    // One-channel 8-bit mask: the cheapest format Vision offers that a GPU
    // sampler can read directly.
    request.outputPixelFormat = kCVPixelFormatType_OneComponent8
    return request
  }

  /// Segments a pixel buffer.
  ///
  /// Returns a mask `CVPixelBuffer` (`kCVPixelFormatType_OneComponent8`, 1.0 =
  /// person) whose dimensions may be SMALLER than the input — Vision picks its
  /// own working resolution. Callers must scale it when sampling, never assume
  /// it matches the frame.
  ///
  /// Returns `nil` when no person was found or the request failed; callers draw
  /// the unmodified frame in that case rather than reusing a stale mask, which
  /// would smear the previous frame's silhouette.
  ///
  /// A THROWN error is treated differently from an empty result. "No person" is a
  /// normal frame; a throw means the model itself could not run (the simulator, for
  /// one, throws `VisionCore` "E5RT is not supported" on every frame). Retrying the
  /// same model per frame then pays the full load attempt every time — which turns a
  /// bake into minutes of work that produces no background. So, when the segmenter
  /// was created with `allowsFallback`, a throw steps down to the next lighter model,
  /// and once `.fast` has failed too the segmenter records `failure` and stops calling
  /// Vision. Without it, a throw returns nil for that frame only.
  func segment(pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) -> CVPixelBuffer? {
    lock.lock()
    defer { lock.unlock() }
    while storedFailure == nil, let request {
      do {
        try sequenceHandler.perform([request], on: pixelBuffer, orientation: orientation)
        guard let result = request.results?.first else { return nil }
        return result.pixelBuffer
      } catch {
        // Not surfaced per frame: a failed frame must not tear down the pipeline,
        // and the package does not log. A model that cannot run at all is
        // reported once, through `failure`.
        guard allowsFallback else { return nil }
        guard let lighter = quality.fallback else {
          storedFailure = error
          return nil
        }
        quality = lighter
        self.request = Self.makeRequest(quality: lighter)
      }
    }
    return nil
  }
}
