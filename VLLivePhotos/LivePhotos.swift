//
//  LivePhotos.swift
//  LivePhotos
//
//  Created by yangjie.layer on 2023/3/31.
//

import UIKit
import Photos
import AVFoundation
import MobileCoreServices

enum LivePhotosError: Error {
    case noCachesDirectory
}

public enum LivePhotosDisassembleError: Error {
    case requestDataFailed
    case noFilenameExtension
    case noVideoTrack
    case failedComposition
    case failedExporter
    case exportFailed
}

enum LivePhotosAssembleError: Error {
    case addPhotoIdentifierFailed
    case createDestinationImageFailed
    case writingVideoFailed
    case writingAudioFailed
    case requestFailed
    case loadTracksFailed
}

// MARK: - 错误定义


public actor LivePhotos {
   public static let sharedInstance = LivePhotos()
}

// MARK: - disassemble

// MARK: - disassemble (加上视频方向校正)

extension LivePhotos {
    
    public func disassemble(livePhoto: PHLivePhoto) async throws -> (photoURL: URL, videoURL: URL) {
        let assetResources = PHAssetResource.assetResources(for: livePhoto)
        let list = try await withThrowingTaskGroup(of: (PHAssetResource, Data).self) { taskGroup in
            for assetResource in assetResources {
                taskGroup.addTask {
                    return try await withCheckedThrowingContinuation { continuation in
                        let dataBuffer = NSMutableData()
                        let options = PHAssetResourceRequestOptions()
                        options.isNetworkAccessAllowed = true
                        PHAssetResourceManager.default().requestData(for: assetResource, options: options) { data in
                            dataBuffer.append(data)
                        } completionHandler: { error in
                            guard error == nil else {
                                continuation.resume(throwing: LivePhotosDisassembleError.requestDataFailed)
                                return
                            }
                            continuation.resume(returning: (assetResource, dataBuffer as Data))
                        }
                    }
                }
            }
            var results: [(PHAssetResource, Data)] = []
            for try await result in taskGroup {
                results.append(result)
            }
            return results
        }
        
        guard let photo = (list.first { $0.0.type == .photo }),
              let video = (list.first { $0.0.type == .pairedVideo }) else {
            throw LivePhotosDisassembleError.requestDataFailed
        }
        
        let cachesDirectory = try cachesDirectory()
        let photoURL = try save(photo.0, data: photo.1, to: cachesDirectory)
        let rawVideoURL = try save(video.0, data: video.1, to: cachesDirectory)
        

        return (photoURL, rawVideoURL)
    }
    
    private func save(_ assetResource: PHAssetResource, data: Data, to url: URL) throws -> URL {
        guard let ext = UTType(assetResource.uniformTypeIdentifier)?.preferredFilenameExtension else {
            throw LivePhotosDisassembleError.noFilenameExtension
        }
        let destinationURL = url.appendingPathComponent(NSUUID().uuidString).appendingPathExtension(ext as String)
        try data.write(to: destinationURL, options: [.atomic])
        return destinationURL
    }
    
    private func exportCorrectedVideo(inputURL: URL, outputURL: URL) async throws {
        let asset = AVAsset(url: inputURL)

        guard let videoTrack = asset.tracks(withMediaType: .video).first else {
            throw LivePhotosDisassembleError.noVideoTrack
        }

        let composition = AVMutableComposition()
        guard let compositionVideoTrack = composition.addMutableTrack(withMediaType: .video,
                                                                       preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw LivePhotosDisassembleError.failedComposition
        }

        try compositionVideoTrack.insertTimeRange(CMTimeRange(start: .zero, duration: asset.duration),
                                                  of: videoTrack,
                                                  at: .zero)

        // 添加音频轨道（可选）
        if let audioTrack = asset.tracks(withMediaType: .audio).first,
           let compositionAudioTrack = composition.addMutableTrack(withMediaType: .audio,
                                                                    preferredTrackID: kCMPersistentTrackID_Invalid) {
            try compositionAudioTrack.insertTimeRange(CMTimeRange(start: .zero, duration: asset.duration),
                                                      of: audioTrack,
                                                      at: .zero)
        }

        // 视频尺寸和旋转后的尺寸
        let naturalSize = videoTrack.naturalSize
        let preferredTransform = videoTrack.preferredTransform
        let videoRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let videoSizeAfterTransform = CGSize(width: abs(videoRect.width), height: abs(videoRect.height))

        // 判断是否横屏
        let isLandscape = videoSizeAfterTransform.width / videoSizeAfterTransform.height >= 1.3

        // 目标画布尺寸（横屏 1280x720，竖屏 720x1280）
        let targetSize = isLandscape ? CGSize(width: 1280, height: 720) : CGSize(width: 720, height: 1280)

        // 缩放比例
        let scale = min(targetSize.width / videoSizeAfterTransform.width,
                        targetSize.height / videoSizeAfterTransform.height)

        // 缩放后的尺寸
        let scaledWidth = videoSizeAfterTransform.width * scale
        let scaledHeight = videoSizeAfterTransform.height * scale

        // 居中偏移（以目标尺寸为基准）
        let tx = (targetSize.width - scaledWidth) / 2
        let ty = (targetSize.height - scaledHeight) / 2

        // 构建最终 transform：缩放 → 平移（需除以缩放）→ 旋转
        var finalTransform = CGAffineTransform.identity
        finalTransform = finalTransform
            .scaledBy(x: scale, y: scale)
            .translatedBy(x: tx / scale, y: ty / scale)
            .concatenating(preferredTransform)

        // 配置 LayerInstruction
        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: compositionVideoTrack)
        layerInstruction.setTransform(finalTransform, at: .zero)

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: asset.duration)
        instruction.layerInstructions = [layerInstruction]

        let videoComposition = AVMutableVideoComposition()
        videoComposition.instructions = [instruction]
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
        videoComposition.renderSize = targetSize

        // 创建导出会话
        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw LivePhotosDisassembleError.failedExporter
        }

        exporter.outputURL = outputURL
        exporter.outputFileType = .mov
        exporter.videoComposition = videoComposition
        exporter.shouldOptimizeForNetworkUse = true

        try await withCheckedThrowingContinuation { continuation in
            exporter.exportAsynchronously {
                switch exporter.status {
                case .completed:
                    continuation.resume()
                case .failed, .cancelled:
                    continuation.resume(throwing: exporter.error ?? LivePhotosDisassembleError.exportFailed)
                default:
                    break
                }
            }
        }
    }
}



// MARK: - Assemble

extension LivePhotos {
    
    public func assemble(
        photoURL: URL,
        videoURL: URL,
        progress: ((Float) -> Void)? = nil
    ) async throws -> (PHLivePhoto, (URL, URL)) {
        
        let cacheDirectory = try cachesDirectory()
        let identifier = UUID().uuidString
        
        let pairedPhotoURL = try addIdentifier(
            identifier,
            fromPhotoURL: photoURL,
            to: cacheDirectory.appendingPathComponent(identifier).appendingPathExtension("heic")
        )
        
        let pairedVideoURL = try await addIdentifier(
            identifier,
            fromVideoURL: videoURL,
            to: cacheDirectory.appendingPathComponent(identifier).appendingPathExtension("mov"),
            progress: progress
        )
        
        // 请求生成 Live Photo
        let livePhoto = try await withCheckedThrowingContinuation({ continuation in
            PHLivePhoto.request(
                withResourceFileURLs: [pairedPhotoURL, pairedVideoURL],
                placeholderImage: nil,
                targetSize: .zero,
                contentMode: .aspectFill
            ) { livePhoto, info in
                if let isDegraded = info[PHLivePhotoInfoIsDegradedKey] as? Bool, isDegraded {
                    return
                }
                if let livePhoto {
                    continuation.resume(returning: livePhoto)
                } else {
                    continuation.resume(throwing: LivePhotosAssembleError.requestFailed)
                }
            }
        })
        
        // 自动保存到相册
        try await withCheckedThrowingContinuation { continuation in
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                
                let photoOptions = PHAssetResourceCreationOptions()
                photoOptions.uniformTypeIdentifier = "public.heic"
                request.addResource(with: .photo, fileURL: pairedPhotoURL, options: photoOptions)

                let videoOptions = PHAssetResourceCreationOptions()
                videoOptions.uniformTypeIdentifier = "com.apple.quicktime-movie"
                request.addResource(with: .pairedVideo, fileURL: pairedVideoURL, options: videoOptions)
                
            }, completionHandler: { success, error in
                if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: error ?? NSError(domain: "LivePhotoSave", code: -1, userInfo: [NSLocalizedDescriptionKey: "保存 Live Photo 到相册失败"]))
                }
            })
        }

        return (livePhoto, (pairedPhotoURL, pairedVideoURL))
    }

    
    private func addIdentifier(_ identifier: String, fromPhotoURL photoURL: URL, to destinationURL: URL) throws -> URL {
        // 打印输入的图片 URL 和目标保存的路径
        print("Input photo URL: \(photoURL)")
        print("Destination URL: \(destinationURL)")

        // 读取图像源
        guard let imageSource = CGImageSourceCreateWithURL(photoURL as CFURL, nil) else {
            print("❌ Failed to create image source from photo URL.")
            throw LivePhotosAssembleError.addPhotoIdentifierFailed
        }
        
        // 获取图片引用
        guard let imageRef = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) else {
            print("❌ Failed to create image reference.")
            throw LivePhotosAssembleError.addPhotoIdentifierFailed
        }
        
        // 获取图像属性
        guard var imageProperties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [AnyHashable: Any] else {
            print("❌ Failed to get image properties.")
            throw LivePhotosAssembleError.addPhotoIdentifierFailed
        }
        
        // 添加自定义标识符
        let makerAppleDictionary = [
            "17": identifier,  // 17 对应 assetIdentifier
            "25": 1            // 25 表示是否是关键帧（1 是 still image）
        ] as [String : Any]
        imageProperties[kCGImagePropertyMakerAppleDictionary] = makerAppleDictionary

        print("Image properties with identifier: \(imageProperties)")

        // 创建图像目标并指定保存为 HEIC 格式
        guard let imageDestination = CGImageDestinationCreateWithURL(destinationURL as CFURL, UTType.heic.identifier as CFString, 1, nil) else {
            print("❌ Failed to create image destination for HEIC format.")
            throw LivePhotosAssembleError.createDestinationImageFailed
        }

        // 将图像添加到目标
        CGImageDestinationAddImage(imageDestination, imageRef, imageProperties as CFDictionary)
        
        // 完成图像保存
        let success = CGImageDestinationFinalize(imageDestination)
        if success {
            print("✅ Image successfully saved to HEIC format at \(destinationURL)")
            return destinationURL
        } else {
            print("❌ Failed to finalize the image destination.")
            throw LivePhotosAssembleError.createDestinationImageFailed
        }
    }


    private func addIdentifier(
        _ identifier: String,
        fromVideoURL videoURL: URL,
        to destinationURL: URL,
        progress: ((Float) -> Void)? = nil
    ) async throws -> URL {
        
        let asset = AVURLAsset(url: videoURL)
        // --- Reader ---
        
        // Create the video reader
        let videoReader = try AVAssetReader(asset: asset)
        
        // Create the video reader output
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else { throw LivePhotosAssembleError.loadTracksFailed }
        let videoReaderOutputSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        let videoReaderOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: videoReaderOutputSettings)
        
        // Add the video reader output to video reader
        videoReader.add(videoReaderOutput)
        
        // --- Writer ---
        
        // Create the asset writer
        let assetWriter = try AVAssetWriter(outputURL: destinationURL, fileType: .mov)
        
        // Create the video writer input
        let videoWriterInputOutputSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: try await videoTrack.load(.naturalSize).width,
            AVVideoHeightKey: try await videoTrack.load(.naturalSize).height
        ]
        let videoWriterInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoWriterInputOutputSettings)
        videoWriterInput.transform = try await videoTrack.load(.preferredTransform)
        videoWriterInput.expectsMediaDataInRealTime = false
        
        // Add the video writer input to asset writer
        assetWriter.add(videoWriterInput)
        
        // Create the identifier metadata
        let identifierMetadata = metadataItem(for: identifier)
        // Create still image time metadata track
        let stillImageTimeMetadataAdaptor = stillImageTimeMetadataAdaptor()
        assetWriter.metadata = [identifierMetadata]
        assetWriter.add(stillImageTimeMetadataAdaptor.assetWriterInput)
        
        // Start the asset writer
        assetWriter.startWriting()
        assetWriter.startSession(atSourceTime: .zero)
        
        // Add still image metadata
        let frameCount = try await asset.frameCount()
        let stillImagePercent: Float = 0.5
        await stillImageTimeMetadataAdaptor.append(
            AVTimedMetadataGroup(
                items: [stillImageTimeMetadataItem()],
                timeRange: try asset.makeStillImageTimeRange(percent: stillImagePercent, inFrameCount: frameCount)))
        
        // Write video samples
        async let writingVideoFinished: Bool = withCheckedThrowingContinuation { continuation in
            Task {
                videoReader.startReading()
                var currentFrameCount = 0
                videoWriterInput.requestMediaDataWhenReady(on: DispatchQueue(label: "videoWriterInputQueue")) {
                    while videoWriterInput.isReadyForMoreMediaData {
                        if let sampleBuffer = videoReaderOutput.copyNextSampleBuffer() {
                            currentFrameCount += 1
                            if let progress {
                                let progressValue = min(Float(currentFrameCount)/Float(frameCount), 1.0)
                                Task { @MainActor in
                                    progress(progressValue)
                                }
                            }
                            if !videoWriterInput.append(sampleBuffer) {
                                videoReader.cancelReading()
                                continuation.resume(throwing: LivePhotosAssembleError.writingVideoFailed)
                                return
                            }
                        } else {
                            videoWriterInput.markAsFinished()
                            continuation.resume(returning: true)
                            return
                        }
                    }
                }
            }
        }
        
        _ = try await writingVideoFinished
        await assetWriter.finishWriting()
        return destinationURL
    }

    
    private func metadataItem(for identifier: String) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = AVMetadataIdentifier.quickTimeMetadataContentIdentifier
        item.value = identifier as (NSCopying & NSObjectProtocol)?
        item.dataType = "com.apple.metadata.datatype.UTF-8"
        return item

    }
    
    private func stillImageTimeMetadataAdaptor() -> AVAssetWriterInputMetadataAdaptor {
        let keyStillImageTime = "com.apple.quicktime.still-image-time"
        let keySpaceQuickTimeMetadata = "mdta"
        let spec : NSDictionary = [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as NSString:
            "\(keySpaceQuickTimeMetadata)/\(keyStillImageTime)",
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as NSString:
            "com.apple.metadata.datatype.int8"            ]
        var desc : CMFormatDescription? = nil
        CMMetadataFormatDescriptionCreateWithMetadataSpecifications(allocator: kCFAllocatorDefault, metadataType: kCMMetadataFormatType_Boxed, metadataSpecifications: [spec] as CFArray, formatDescriptionOut: &desc)
        let input = AVAssetWriterInput(mediaType: .metadata,
                                       outputSettings: nil, sourceFormatHint: desc)
        return AVAssetWriterInputMetadataAdaptor(assetWriterInput: input)
    }
    
    private func stillImageTimeMetadataItem() -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.key = "com.apple.quicktime.still-image-time" as any NSCopying & NSObjectProtocol
        item.keySpace = AVMetadataKeySpace.quickTimeMetadata // "mdta"
        item.value = 0 as any NSCopying & NSObjectProtocol
        item.dataType = kCMMetadataBaseDataType_SInt8 as String // "com.apple.metadata.datatype.int8"
        return item
    }
}

extension LivePhotos {
    
    private func cachesDirectory() throws -> URL {
        if let cachesDirectoryURL = try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: false) {
            let cachesDirectory = cachesDirectoryURL.appendingPathComponent("livePhotos", isDirectory: true)
            if !FileManager.default.fileExists(atPath: cachesDirectory.absoluteString) {
                try? FileManager.default.createDirectory(at: cachesDirectory, withIntermediateDirectories: true, attributes: nil)
            }
            return cachesDirectory
        }
        throw LivePhotosError.noCachesDirectory
    }
}

