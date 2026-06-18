// OpenCV (C++) is imported FIRST, before any Apple header, so the UIKit/
// Foundation `NO`/`YES`/`min`/`max` macros can't clobber the OpenCV C++ headers.
#import <opencv2/opencv.hpp>

#import "OpenCVBridge.h"

namespace {

/// CGImage → cv::Mat (BGR). Renders through a tight RGBA CGContext rather than
/// trusting the source's native byte layout / padded stride, then drops alpha.
bool CGImageToBGR(CGImageRef image, cv::Mat &outBGR) {
    if (image == nullptr) { return false; }
    const size_t w = CGImageGetWidth(image);
    const size_t h = CGImageGetHeight(image);
    if (w == 0 || h == 0) { return false; }

    cv::Mat rgba((int)h, (int)w, CV_8UC4);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(
        rgba.data, w, h, 8, rgba.step[0], cs,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (ctx == nullptr) { return false; }

    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), image);
    CGContextRelease(ctx);

    cv::cvtColor(rgba, outBGR, cv::COLOR_RGBA2BGR);
    return true;
}

/// cv::Mat (BGR) → UIImage (opaque RGBA). Copies pixels into the data provider so
/// the Mat can go out of scope.
UIImage *BGRToUIImage(const cv::Mat &bgr) {
    cv::Mat rgba;
    cv::cvtColor(bgr, rgba, cv::COLOR_BGR2RGBA);

    NSData *data = [NSData dataWithBytes:rgba.data length:rgba.total() * rgba.elemSize()];
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGImageRef cg = CGImageCreate(
        rgba.cols, rgba.rows, 8, 32, rgba.step[0], cs,
        (CGBitmapInfo)(kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big),
        provider, nullptr, false, kCGRenderingIntentDefault);
    CGColorSpaceRelease(cs);
    CGDataProviderRelease(provider);
    if (cg == nullptr) { return nil; }

    UIImage *image = [UIImage imageWithCGImage:cg scale:1 orientation:UIImageOrientationUp];
    CGImageRelease(cg);
    return image;
}

double AlignmentResidual(const cv::Mat &referenceBGR, const cv::Mat &alignedBGR) {
    if (referenceBGR.empty() || alignedBGR.empty() ||
        referenceBGR.size() != alignedBGR.size()) {
        return 1.0;
    }
    cv::Mat refGray, alignedGray;
    cv::cvtColor(referenceBGR, refGray, cv::COLOR_BGR2GRAY);
    cv::cvtColor(alignedBGR, alignedGray, cv::COLOR_BGR2GRAY);
    cv::GaussianBlur(refGray, refGray, cv::Size(3, 3), 0);
    cv::GaussianBlur(alignedGray, alignedGray, cv::Size(3, 3), 0);

    const int insetX = std::max(1, (int)std::lround(referenceBGR.cols * 0.04));
    const int insetY = std::max(1, (int)std::lround(referenceBGR.rows * 0.04));
    const cv::Rect roi(
        insetX,
        insetY,
        std::max(1, referenceBGR.cols - insetX * 2),
        std::max(1, referenceBGR.rows - insetY * 2));

    cv::Mat diff;
    cv::absdiff(refGray(roi), alignedGray(roi), diff);
    return cv::mean(diff)[0] / 255.0;
}

bool PrepareECCGray(const cv::Mat &bgr, cv::Mat &gray32, double &scale) {
    if (bgr.empty()) { return false; }
    const int longSide = std::max(bgr.cols, bgr.rows);
    scale = std::min(1.0, 640.0 / std::max(1, longSide));

    cv::Mat small = bgr;
    if (scale < 0.999) {
        cv::resize(bgr, small, cv::Size(), scale, scale, cv::INTER_AREA);
    }

    cv::Mat gray8;
    cv::cvtColor(small, gray8, cv::COLOR_BGR2GRAY);
    cv::GaussianBlur(gray8, gray8, cv::Size(5, 5), 0);
    gray8.convertTo(gray32, CV_32F, 1.0 / 255.0);
    return !gray32.empty();
}

/// Orders four points as TL, TR, BR, BL using the sum/difference heuristic
/// (TL has the smallest x+y, BR the largest; TR the largest x−y, BL the smallest).
std::vector<cv::Point2f> OrderQuad(const std::vector<cv::Point2f> &pts) {
    cv::Point2f tl, tr, br, bl;
    double minSum = 1e18, maxSum = -1e18, minDiff = 1e18, maxDiff = -1e18;
    for (const auto &p : pts) {
        const double sum = p.x + p.y;
        const double diff = p.x - p.y;
        if (sum < minSum) { minSum = sum; tl = p; }
        if (sum > maxSum) { maxSum = sum; br = p; }
        if (diff > maxDiff) { maxDiff = diff; tr = p; }
        if (diff < minDiff) { minDiff = diff; bl = p; }
    }
    return {tl, tr, br, bl};
}

double QuadArea(const std::vector<cv::Point2f> &quad) {
    if (quad.size() != 4) { return 0.0; }
    double area = 0.0;
    for (size_t i = 0; i < quad.size(); i++) {
        const auto &a = quad[i];
        const auto &b = quad[(i + 1) % quad.size()];
        area += a.x * b.y - b.x * a.y;
    }
    return std::abs(area) * 0.5;
}

std::vector<cv::Point2f> RotatedRectQuad(const cv::RotatedRect &rect) {
    cv::Point2f pts[4];
    rect.points(pts);
    return OrderQuad({pts[0], pts[1], pts[2], pts[3]});
}

double EdgeSupportScore(const cv::Mat &gray, const std::vector<cv::Point2f> &quad) {
    if (gray.empty() || quad.size() != 4) { return 0.0; }
    cv::Mat gradX, gradY, grad;
    cv::Sobel(gray, gradX, CV_32F, 1, 0, 3);
    cv::Sobel(gray, gradY, CV_32F, 0, 1, 3);
    cv::magnitude(gradX, gradY, grad);

    std::vector<float> samples;
    samples.reserve(128);
    for (size_t edge = 0; edge < 4; edge++) {
        const cv::Point2f a = quad[edge];
        const cv::Point2f b = quad[(edge + 1) % 4];
        const double length = cv::norm(b - a);
        const int steps = std::max(8, std::min(40, (int)std::lround(length / 18.0)));
        for (int i = 1; i < steps; i++) {
            const float t = (float)i / (float)steps;
            const float x = a.x + (b.x - a.x) * t;
            const float y = a.y + (b.y - a.y) * t;
            if (x < 1 || y < 1 || x >= gray.cols - 1 || y >= gray.rows - 1) { continue; }
            samples.push_back(grad.at<float>((int)std::lround(y), (int)std::lround(x)));
        }
    }
    if (samples.empty()) { return 0.0; }
    std::nth_element(samples.begin(), samples.begin() + samples.size() / 2, samples.end());
    const double median = samples[samples.size() / 2];
    // 70 Sobel units is already a clear physical boundary on iPhone stills.
    return std::max(0.0, std::min(1.0, median / 70.0));
}

bool QuadTouchesFrame(const std::vector<cv::Point2f> &quad, int width, int height, double margin) {
    int onBorder = 0;
    for (const auto &p : quad) {
        if (p.x <= margin || p.y <= margin ||
            p.x >= width - 1 - margin || p.y >= height - 1 - margin) {
            onBorder++;
        }
    }
    return onBorder >= 4;
}

void AddQuadCandidate(
    const std::vector<cv::Point2f> &rawQuad,
    double contourArea,
    double imgArea,
    int width,
    int height,
    const cv::Mat &gray,
    double &bestScore,
    std::vector<cv::Point2f> &best
) {
    if (rawQuad.size() != 4) { return; }
    std::vector<cv::Point2f> quad = OrderQuad(rawQuad);
    const double borderMargin = 0.01 * std::sqrt(imgArea);
    if (QuadTouchesFrame(quad, width, height, borderMargin)) { return; }

    const double quadArea = QuadArea(quad);
    if (quadArea <= 1 || contourArea <= 1) { return; }
    const double quadAreaRatio = quadArea / imgArea;
    if (quadAreaRatio < 0.025 || quadAreaRatio > 0.985) { return; }

    const double rectangularity = std::min(contourArea, quadArea) / std::max(contourArea, quadArea);
    if (rectangularity < 0.45) { return; }

    const double top = cv::norm(quad[1] - quad[0]);
    const double bottom = cv::norm(quad[2] - quad[3]);
    const double left = cv::norm(quad[3] - quad[0]);
    const double right = cv::norm(quad[2] - quad[1]);
    const double widthAvg = std::max(1.0, (top + bottom) * 0.5);
    const double heightAvg = std::max(1.0, (left + right) * 0.5);
    const double aspect = std::min(widthAvg, heightAvg) / std::max(widthAvg, heightAvg);
    const double cardAspect = 63.0 / 88.0;
    const double dA = aspect - cardAspect;
    const double aspectScore = std::exp(-(dA * dA) / (2.0 * 0.24 * 0.24));
    if (aspectScore < 0.18) { return; }

    const double fill = std::min(1.0, quadAreaRatio / 0.72);
    const double edgeSupport = EdgeSupportScore(gray, quad);
    // Larger plausible quads are preferred over inner art/text boxes. Edge
    // support prevents a big patch of table grain from winning purely on area.
    const double score =
        rectangularity * 0.25 +
        fill * 0.25 +
        aspectScore * 0.18 +
        edgeSupport * 0.32;

    if (score > bestScore) {
        bestScore = score;
        best = quad;
    }
}

/// Multi-strategy quad detection on a BGR image. Returns 4 ordered, sub-pixel
/// corners (TL,TR,BR,BL) or an empty vector when nothing scores above threshold.
std::vector<cv::Point2f> DetectQuad(const cv::Mat &bgr) {
    cv::Mat gray;
    cv::cvtColor(bgr, gray, cv::COLOR_BGR2GRAY);
    cv::Mat filtered;
    cv::bilateralFilter(gray, filtered, 9, 75, 75);

    const double imgArea = (double)bgr.cols * (double)bgr.rows;
    std::vector<std::vector<cv::Point>> contours;

    // Strategy 1 — auto-Canny (thresholds from the image median) + dilate to
    // close small gaps in the card's edge.
    {
        std::vector<uchar> vals;
        vals.assign(filtered.begin<uchar>(), filtered.end<uchar>());
        std::nth_element(vals.begin(), vals.begin() + vals.size() / 2, vals.end());
        const double med = vals[vals.size() / 2];
        const double lo = std::max(0.0, 0.66 * med);
        const double hi = std::min(255.0, 1.33 * med);
        cv::Mat edges;
        cv::Canny(filtered, edges, lo, hi);
        cv::dilate(edges, edges, cv::getStructuringElement(cv::MORPH_RECT, cv::Size(5, 5)));
        std::vector<std::vector<cv::Point>> cs;
        cv::findContours(edges, cs, cv::RETR_LIST, cv::CHAIN_APPROX_SIMPLE);
        contours.insert(contours.end(), cs.begin(), cs.end());
    }

    // Strategy 1b — sensitive Canny for pale/silver/white card borders against
    // light tables. The normal auto-Canny can miss the low-contrast OUTER card
    // edge and then a high-contrast artwork rectangle wins; this pass keeps the
    // physical boundary in the candidate set.
    {
        std::vector<uchar> vals;
        vals.assign(filtered.begin<uchar>(), filtered.end<uchar>());
        std::nth_element(vals.begin(), vals.begin() + vals.size() / 2, vals.end());
        const double med = vals[vals.size() / 2];
        const double lo = std::max(8.0, 0.28 * med);
        const double hi = std::min(180.0, std::max(lo + 18.0, 0.82 * med));
        cv::Mat edges;
        cv::Canny(filtered, edges, lo, hi);
        cv::morphologyEx(edges, edges, cv::MORPH_CLOSE,
                         cv::getStructuringElement(cv::MORPH_RECT, cv::Size(7, 7)));
        cv::dilate(edges, edges, cv::getStructuringElement(cv::MORPH_RECT, cv::Size(3, 3)));
        std::vector<std::vector<cv::Point>> cs;
        cv::findContours(edges, cs, cv::RETR_LIST, cv::CHAIN_APPROX_SIMPLE);
        contours.insert(contours.end(), cs.begin(), cs.end());
    }

    // Strategy 2 — adaptive threshold (wins on low-contrast white-on-white).
    {
        cv::Mat th;
        cv::adaptiveThreshold(filtered, th, 255, cv::ADAPTIVE_THRESH_GAUSSIAN_C,
                              cv::THRESH_BINARY, 15, 4);
        cv::morphologyEx(th, th, cv::MORPH_CLOSE,
                         cv::getStructuringElement(cv::MORPH_RECT, cv::Size(5, 5)));
        std::vector<std::vector<cv::Point>> cs;
        cv::findContours(th, cs, cv::RETR_LIST, cv::CHAIN_APPROX_SIMPLE);
        contours.insert(contours.end(), cs.begin(), cs.end());
    }

    double bestScore = -1.0;
    std::vector<cv::Point2f> best;
    for (const auto &c : contours) {
        const double area = cv::contourArea(c);
        // Reject specks and anything essentially the whole frame. Use a lower
        // minimum than before: guided captures can leave generous table margin,
        // and the detector/ROI path often crops around the card first.
        if (area < 0.025 * imgArea || area > 0.985 * imgArea) { continue; }

        const double perimeter = cv::arcLength(c, true);
        for (double epsilon : {0.012, 0.018, 0.026, 0.038}) {
            std::vector<cv::Point> approx;
            cv::approxPolyDP(c, approx, epsilon * perimeter, true);
            if (approx.size() == 4 && cv::isContourConvex(approx)) {
                std::vector<cv::Point2f> quad;
                quad.reserve(4);
                for (const auto &p : approx) { quad.emplace_back((float)p.x, (float)p.y); }
                AddQuadCandidate(quad, area, imgArea, bgr.cols, bgr.rows, gray, bestScore, best);
            }
        }

        // Rounded corners, bow, glare gaps and older cards often produce a
        // contour with many vertices rather than exactly four. Its rotated
        // rectangle is not the final matte; it is a conservative physical-edge
        // seed that preserves the whole card for the later cleanup gates.
        const cv::RotatedRect rr = cv::minAreaRect(c);
        AddQuadCandidate(RotatedRectQuad(rr), area, imgArea, bgr.cols, bgr.rows, gray, bestScore, best);

        std::vector<cv::Point> hull;
        cv::convexHull(c, hull);
        if (hull.size() >= 4) {
            const cv::RotatedRect hullRect = cv::minAreaRect(hull);
            AddQuadCandidate(RotatedRectQuad(hullRect), area, imgArea, bgr.cols, bgr.rows, gray, bestScore, best);
        }
    }

    if (best.size() != 4 || bestScore < 0.50) { return {}; }

    const std::vector<cv::Point2f> seed = OrderQuad(best);
    best = seed;
    cv::cornerSubPix(
        gray, best, cv::Size(11, 11), cv::Size(-1, -1),
        cv::TermCriteria(cv::TermCriteria::EPS + cv::TermCriteria::COUNT, 40, 0.001));
    const double maxMove = 0.014 * std::sqrt((double)bgr.cols * bgr.cols + (double)bgr.rows * bgr.rows);
    for (size_t i = 0; i < 4; i++) {
        const double dx = best[i].x - seed[i].x;
        const double dy = best[i].y - seed[i].y;
        if (std::sqrt(dx * dx + dy * dy) > maxMove) {
            best[i] = seed[i];
        }
    }
    return best;
}

} // namespace

@implementation OpenCVBridge

+ (NSString *)openCVVersion {
    return [NSString stringWithUTF8String:CV_VERSION];
}

+ (UIImage *)identityRoundTrip:(UIImage *)image {
    @autoreleasepool {
        if (image.CGImage == nullptr) { return nil; }
        cv::Mat bgr;
        if (!CGImageToBGR(image.CGImage, bgr) || bgr.empty()) { return nil; }
        return BGRToUIImage(bgr);
    }
}

+ (NSArray<NSValue *> *)detectCardQuad:(UIImage *)image {
    return [self detectCardQuad:image roiX:0 roiY:0 roiW:1 roiH:1];
}

+ (NSArray<NSValue *> *)detectCardQuad:(UIImage *)image
                                  roiX:(double)roiX roiY:(double)roiY
                                  roiW:(double)roiW roiH:(double)roiH {
    @autoreleasepool {
        if (image.CGImage == nullptr) { return @[]; }
        cv::Mat bgr;
        if (!CGImageToBGR(image.CGImage, bgr) || bgr.empty()) { return @[]; }

        // Restrict the search to a pixel ROI (clamped). Cropping to the card's
        // region makes the card's OWN edge the dominant rectangle, so DetectQuad
        // sits on it instead of the surrounding sleeve/holder outline.
        const int x = std::max(0, (int)std::floor(roiX * bgr.cols));
        const int y = std::max(0, (int)std::floor(roiY * bgr.rows));
        const int w = std::min(bgr.cols - x, (int)std::ceil(roiW * bgr.cols));
        const int h = std::min(bgr.rows - y, (int)std::ceil(roiH * bgr.rows));
        if (w <= 1 || h <= 1) { return @[]; }
        const cv::Mat region = bgr(cv::Rect(x, y, w, h));

        const std::vector<cv::Point2f> quad = DetectQuad(region);
        if (quad.size() != 4) { return @[]; }
        NSMutableArray<NSValue *> *out = [NSMutableArray arrayWithCapacity:4];
        for (const auto &p : quad) {
            // Offset ROI-space corners back to full-image pixel space.
            [out addObject:[NSValue valueWithCGPoint:CGPointMake(p.x + x, p.y + y)]];
        }
        return out;
    }
}

+ (NSArray<NSValue *> *)refineCorners:(UIImage *)image seed:(NSArray<NSValue *> *)seed {
    @autoreleasepool {
        if (image.CGImage == nullptr || seed.count != 4) { return @[]; }
        cv::Mat bgr;
        if (!CGImageToBGR(image.CGImage, bgr) || bgr.empty()) { return @[]; }
        cv::Mat gray;
        cv::cvtColor(bgr, gray, cv::COLOR_BGR2GRAY);

        std::vector<cv::Point2f> seedPts, corners;
        for (NSValue *v in seed) {
            const CGPoint p = v.CGPointValue;
            const float x = std::max(0.f, std::min((float)bgr.cols - 1.f, (float)p.x));
            const float y = std::max(0.f, std::min((float)bgr.rows - 1.f, (float)p.y));
            seedPts.emplace_back(x, y);
            corners.emplace_back(x, y);
        }

        cv::cornerSubPix(
            gray, corners, cv::Size(9, 9), cv::Size(-1, -1),
            cv::TermCriteria(cv::TermCriteria::EPS + cv::TermCriteria::COUNT, 40, 0.001));

        // Never-worse: if cornerSubPix diverged far from the seed (locked onto
        // internal card art rather than the true corner), keep the seed corner.
        const double maxMove = 0.012 * std::sqrt((double)bgr.cols * bgr.cols + (double)bgr.rows * bgr.rows);
        NSMutableArray<NSValue *> *out = [NSMutableArray arrayWithCapacity:4];
        for (size_t i = 0; i < 4; i++) {
            const double dx = corners[i].x - seedPts[i].x, dy = corners[i].y - seedPts[i].y;
            const cv::Point2f kept = (std::sqrt(dx * dx + dy * dy) > maxMove) ? seedPts[i] : corners[i];
            [out addObject:[NSValue valueWithCGPoint:CGPointMake(kept.x, kept.y)]];
        }
        return out;
    }
}

+ (UIImage *)warpCard:(UIImage *)image
              corners:(NSArray<NSValue *> *)corners
               aspect:(double)aspect
            outHeight:(double)outHeight
               gutter:(double)gutter {
    @autoreleasepool {
        if (image.CGImage == nullptr || corners.count != 4 || aspect <= 0 || outHeight <= 0) {
            return nil;
        }
        cv::Mat bgr;
        if (!CGImageToBGR(image.CGImage, bgr) || bgr.empty()) { return nil; }

        std::vector<cv::Point2f> src;
        src.reserve(4);
        for (NSValue *v in corners) {
            const CGPoint p = v.CGPointValue;
            src.emplace_back((float)p.x, (float)p.y);
        }

        const double cardH = outHeight;
        const double cardW = outHeight * aspect;
        const double offX = cardW * gutter;
        const double offY = cardH * gutter;
        const double canvasW = cardW * (1.0 + 2.0 * gutter);
        const double canvasH = cardH * (1.0 + 2.0 * gutter);

        // Centered, axis-aligned destination ⇒ centered + zero-deformation by
        // construction; the homography undoes the perspective.
        const std::vector<cv::Point2f> dst = {
            {(float)offX, (float)offY},
            {(float)(offX + cardW), (float)offY},
            {(float)(offX + cardW), (float)(offY + cardH)},
            {(float)offX, (float)(offY + cardH)},
        };

        const cv::Mat H = cv::getPerspectiveTransform(src, dst);
        cv::Mat out;
        cv::warpPerspective(bgr, out, H, cv::Size((int)std::lround(canvasW), (int)std::lround(canvasH)),
                            cv::INTER_LANCZOS4, cv::BORDER_REPLICATE);
        return BGRToUIImage(out);
    }
}

+ (NSDictionary<NSString *, id> *)alignForMergeReference:(UIImage *)reference
                                                   moving:(UIImage *)moving {
    @autoreleasepool {
        if (reference.CGImage == nullptr || moving.CGImage == nullptr) { return nil; }

        cv::Mat refBGR, movingBGR;
        if (!CGImageToBGR(reference.CGImage, refBGR) || refBGR.empty() ||
            !CGImageToBGR(moving.CGImage, movingBGR) || movingBGR.empty()) {
            return nil;
        }
        if (refBGR.size() != movingBGR.size()) {
            cv::resize(movingBGR, movingBGR, refBGR.size(), 0, 0, cv::INTER_LANCZOS4);
        }

        cv::Mat refGray, movGray;
        double scale = 1.0, movingScale = 1.0;
        if (!PrepareECCGray(refBGR, refGray, scale) ||
            !PrepareECCGray(movingBGR, movGray, movingScale) ||
            std::abs(scale - movingScale) > 1e-6 ||
            refGray.size() != movGray.size()) {
            return nil;
        }

        cv::Mat warp = cv::Mat::eye(3, 3, CV_32F);
        try {
            cv::findTransformECC(
                refGray,
                movGray,
                warp,
                cv::MOTION_HOMOGRAPHY,
                cv::TermCriteria(cv::TermCriteria::COUNT + cv::TermCriteria::EPS, 70, 1e-5),
                cv::noArray(),
                5);
        } catch (const cv::Exception &) {
            return nil;
        }

        cv::Mat S = (cv::Mat_<double>(3, 3) << scale, 0, 0, 0, scale, 0, 0, 0, 1);
        cv::Mat SInv;
        cv::invert(S, SInv);
        cv::Mat warp64;
        warp.convertTo(warp64, CV_64F);
        cv::Mat fullWarp = SInv * warp64 * S;

        cv::Mat aligned;
        cv::warpPerspective(
            movingBGR,
            aligned,
            fullWarp,
            refBGR.size(),
            cv::INTER_LINEAR + cv::WARP_INVERSE_MAP,
            cv::BORDER_REPLICATE);

        UIImage *alignedImage = BGRToUIImage(aligned);
        if (alignedImage == nil) { return nil; }
        const double residual = AlignmentResidual(refBGR, aligned);
        return @{
            @"image": alignedImage,
            @"residual": @(residual)
        };
    }
}

+ (UIImage *)vividGrade:(UIImage *)image clipLimit:(double)clipLimit saturation:(double)saturation {
    @autoreleasepool {
        if (image.CGImage == nullptr) { return nil; }
        cv::Mat bgr;
        if (!CGImageToBGR(image.CGImage, bgr) || bgr.empty()) { return nil; }

        // Local contrast on L only (LAB) — leaves hue/chroma alone, so colour
        // pops without oversaturating or shifting.
        cv::Mat lab;
        cv::cvtColor(bgr, lab, cv::COLOR_BGR2Lab);
        std::vector<cv::Mat> labCh;
        cv::split(lab, labCh);
        cv::Ptr<cv::CLAHE> clahe = cv::createCLAHE(std::max(0.1, clipLimit), cv::Size(8, 8));
        clahe->apply(labCh[0], labCh[0]);
        cv::merge(labCh, lab);
        cv::cvtColor(lab, bgr, cv::COLOR_Lab2BGR);

        // Gentle, bounded saturation bump (saturate_cast clamps highlights).
        if (std::abs(saturation - 1.0) > 1e-3) {
            cv::Mat hsv;
            cv::cvtColor(bgr, hsv, cv::COLOR_BGR2HSV);
            std::vector<cv::Mat> hsvCh;
            cv::split(hsv, hsvCh);
            hsvCh[1].convertTo(hsvCh[1], -1, saturation, 0);
            cv::merge(hsvCh, hsv);
            cv::cvtColor(hsv, bgr, cv::COLOR_HSV2BGR);
        }
        return BGRToUIImage(bgr);
    }
}

@end
