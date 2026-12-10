import Foundation
import UIKit

enum ImagePreparerError: LocalizedError {
    case unreadableImage
    case encodingFailed

    var errorDescription: String? {
        switch self {
        case .unreadableImage:
            return "Could not decode shared image."
        case .encodingFailed:
            return "Could not encode image as JPEG."
        }
    }
}

/// Normalizes orientation, downscales to max 2048 px on the longest side, and encodes JPEG
/// so Chronicle's `/api/manual-memories` endpoint accepts iOS HEIC/PNG/ProRAW photos reliably.
enum ImagePreparer {
    static let maxDimension: CGFloat = 2048
    static let maxBytes = 9_500_000

    static func prepareAttachment(from image: UIImage, index: Int) throws -> ImageAttachment {
        let resized = resizeIfNeeded(image, maxDimension: maxDimension)
        guard let jpeg = encodeUnderLimit(resized) else {
            throw ImagePreparerError.encodingFailed
        }
        return ImageAttachment(
            filename: "photo-\(index + 1).jpg",
            mimeType: "image/jpeg",
            bytes: jpeg
        )
    }

    static func prepareAttachment(from data: Data, index: Int) throws -> ImageAttachment {
        guard let image = UIImage(data: data) else {
            throw ImagePreparerError.unreadableImage
        }
        return try prepareAttachment(from: image, index: index)
    }

    private static func resizeIfNeeded(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > 0 else { return image }

        let scale = longest > maxDimension ? (maxDimension / longest) : 1.0
        let targetSize = CGSize(
            width: floor(size.width * scale),
            height: floor(size.height * scale)
        )

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }

    private static func encodeUnderLimit(_ image: UIImage) -> Data? {
        for quality in [CGFloat(0.85), CGFloat(0.70), CGFloat(0.55)] {
            if let data = image.jpegData(compressionQuality: quality), data.count <= maxBytes {
                return data
            }
        }
        return image.jpegData(compressionQuality: 0.45)
    }
}
