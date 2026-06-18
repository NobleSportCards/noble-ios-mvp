#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Objective-C façade over the OpenCV (C++) scanner core. This header is C++-free
/// on purpose — it exposes only Foundation / UIKit types so Swift can call it
/// through a bridging header without importing any `cv::` symbols. All OpenCV
/// code is confined to `OpenCVBridge.mm`; image I/O uses `UIImage` for clean ARC
/// bridging (no Unmanaged/CF dance on the Swift side).
@interface OpenCVBridge : NSObject

/// OpenCV runtime version string (e.g. "4.13.0"). Empty if the framework failed
/// to link. Used as the availability probe by the Swift façade.
+ (NSString *)openCVVersion;

/// Smoke test: round-trips an image through `cv::Mat` (RGBA→BGR→RGBA), proving
/// the bridge + framework + colour-space conversions are wired correctly.
/// Returns nil on failure.
+ (nullable UIImage *)identityRoundTrip:(UIImage *)image;

/// Detects the dominant card-like quadrilateral via a multi-strategy contour
/// search (bilateral → {auto-Canny, adaptive-threshold} → findContours →
/// approxPolyDP → rectangularity scoring) and refines the corners to sub-pixel
/// (`cornerSubPix`). Returns the 4 corners as `NSValue`-wrapped CGPoints in the
/// image's PIXEL space, ordered TL, TR, BR, BL — or an empty array when no
/// confident quad is found (the caller then falls back to the Vision pipeline).
+ (NSArray<NSValue *> *)detectCardQuad:(UIImage *)image;

/// As `detectCardQuad:`, restricted to a normalized ROI rect (top-left origin).
/// Cropping to the card's region (e.g. Vision's detected bbox, slightly expanded)
/// makes the card's OWN edge the dominant rectangle, so detection sits on it
/// rather than the surrounding sleeve / toploader outline. Corners are returned
/// in the FULL image's pixel space.
+ (NSArray<NSValue *> *)detectCardQuad:(UIImage *)image
                                  roiX:(double)roiX roiY:(double)roiY
                                  roiW:(double)roiW roiH:(double)roiH;

/// Sub-pixel-refines `seed` corners (e.g. from Vision's robust card detection)
/// toward the true card corners via `cornerSubPix`. Returns the refined corners
/// in the same order, or an empty array on failure. A corner that diverges far
/// from its seed (onto internal card art) is kept at the seed — so this is
/// never-worse than the Vision corners. `seed`: NSValue CGPoints, image px space.
+ (NSArray<NSValue *> *)refineCorners:(UIImage *)image seed:(NSArray<NSValue *> *)seed;

/// Warps the quad `corners` (TL, TR, BR, BL pixel points in `image`) to a
/// fronto-parallel, centered rectangle of the given `aspect` (width/height) and
/// `outHeight` px, leaving a uniform `gutter` (fraction) of background so the
/// downstream cutout can hug the true edge. Lanczos resampling. nil on failure.
+ (nullable UIImage *)warpCard:(UIImage *)image
                       corners:(NSArray<NSValue *> *)corners
                        aspect:(double)aspect
                     outHeight:(double)outHeight
                        gutter:(double)gutter;

/// Aligns a rectified moving frame onto a rectified reference using ECC
/// homography (`findTransformECC` + `MOTION_HOMOGRAPHY`). Returns
/// `{ image: UIImage, residual: NSNumber }`, or nil when alignment fails.
+ (nullable NSDictionary<NSString *, id> *)alignForMergeReference:(UIImage *)reference
                                                           moving:(UIImage *)moving;

/// Deterministic "vivid colour" grade: CLAHE (local contrast) on the LAB L
/// channel only — so hue/chroma are untouched and nothing oversaturates — then a
/// bounded HSV saturation bump. `clipLimit` ~2.0, `saturation` ~1.08. Returns nil
/// on failure. Determinism preserves the SHA-256 image cache.
+ (nullable UIImage *)vividGrade:(UIImage *)image
                       clipLimit:(double)clipLimit
                      saturation:(double)saturation;

@end

NS_ASSUME_NONNULL_END
