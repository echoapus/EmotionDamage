import CoreGraphics
import CoreImage
import Foundation
import os

public enum Resampler {
    private static let logger = Logger(subsystem: "StabCore", category: "Resampler")

    static let metalSource: String = """
    #include <metal_stdlib>
    #include <CoreImage/CIKernelMetalLib.h>
    using namespace metal;

    constant float kResamplerPi = 3.14159265358979323846f;

    static inline float4 catmullRomWeights(float t) {
        float t2 = t * t;
        float t3 = t2 * t;
        return float4(
            -0.5f * t + t2 - 0.5f * t3,
            1.0f - 2.5f * t2 + 1.5f * t3,
            0.5f * t + 2.0f * t2 - 1.5f * t3,
            -0.5f * t2 + 0.5f * t3
        );
    }

    static inline float lanczos3Weight(float x) {
        float ax = abs(x);
        if (ax < 1e-5f) {
            return 1.0f;
        }
        if (ax >= 3.0f) {
            return 0.0f;
        }
        float pix = kResamplerPi * ax;
        float pix3 = pix * (1.0f / 3.0f);
        return (sin(pix) / pix) * (sin(pix3) / pix3);
    }

    extern "C" float4 bicubicResample(
        coreimage::sampler src,
        float4 invLinear,
        float2 invTrans,
        coreimage::destination dest
    ) {
        float2 d = dest.coord();
        float2 s = float2(
            invLinear.x * d.x + invLinear.z * d.y + invTrans.x,
            invLinear.y * d.x + invLinear.w * d.y + invTrans.y
        );
        float2 sIdx = s - 0.5f;
        float2 base = floor(sIdx);
        float2 f = sIdx - base;

        float4 wx = catmullRomWeights(f.x);
        float4 wy = catmullRomWeights(f.y);
        float wxArr[4] = { wx.x, wx.y, wx.z, wx.w };
        float wyArr[4] = { wy.x, wy.y, wy.z, wy.w };

        float4 acc = float4(0.0f);
        for (int j = 0; j < 4; ++j) {
            float y = base.y + float(j - 1) + 0.5f;
            float4 row = float4(0.0f);
            for (int i = 0; i < 4; ++i) {
                float x = base.x + float(i - 1) + 0.5f;
                row += wxArr[i] * float4(src.sample(src.transform(float2(x, y))));
            }
            acc += wyArr[j] * row;
        }
        acc.xyz = max(acc.xyz, float3(0.0f));
        acc.w = clamp(acc.w, 0.0f, 1.0f);
        return acc;
    }

    extern "C" float4 lanczosResample(
        coreimage::sampler src,
        float4 invLinear,
        float2 invTrans,
        coreimage::destination dest
    ) {
        float2 d = dest.coord();
        float2 s = float2(
            invLinear.x * d.x + invLinear.z * d.y + invTrans.x,
            invLinear.y * d.x + invLinear.w * d.y + invTrans.y
        );
        float2 sIdx = s - 0.5f;
        float2 base = floor(sIdx);
        float2 f = sIdx - base;

        float wx[6];
        float wy[6];
        float sumX = 0.0f;
        float sumY = 0.0f;
        for (int k = 0; k < 6; ++k) {
            float offset = float(k - 2);
            wx[k] = lanczos3Weight(f.x - offset);
            wy[k] = lanczos3Weight(f.y - offset);
            sumX += wx[k];
            sumY += wy[k];
        }
        float invSumX = (abs(sumX) > 1e-6f) ? (1.0f / sumX) : 1.0f;
        float invSumY = (abs(sumY) > 1e-6f) ? (1.0f / sumY) : 1.0f;

        float4 acc = float4(0.0f);
        for (int j = 0; j < 6; ++j) {
            float y = base.y + float(j - 2) + 0.5f;
            float4 row = float4(0.0f);
            for (int i = 0; i < 6; ++i) {
                float x = base.x + float(i - 2) + 0.5f;
                row += (wx[i] * invSumX) * float4(src.sample(src.transform(float2(x, y))));
            }
            acc += (wy[j] * invSumY) * row;
        }
        acc.xyz = max(acc.xyz, float3(0.0f));
        acc.w = clamp(acc.w, 0.0f, 1.0f);
        return acc;
    }
    """

    private struct CompiledKernels {
        let bicubic: CIKernel?
        let lanczos: CIKernel?
    }

    private static let kernels: CompiledKernels = {
        do {
            // VERIFY: confirm CIKernel.kernels(withMetalString:) compiles CIKernelMetalLib.h extern "C" kernels at runtime under SwiftPM on macOS 15 without extra Metal flags.
            let loaded = try CIKernel.kernels(withMetalString: metalSource)
            let bicubic = loaded.first(where: { $0.name == "bicubicResample" })
                ?? (loaded.count >= 1 ? loaded[0] : nil)
            let lanczos = loaded.first(where: { $0.name == "lanczosResample" })
                ?? (loaded.count >= 2 ? loaded[1] : nil)
            if bicubic == nil || lanczos == nil {
                logger.error("Custom resampling Metal kernels incomplete (loaded \(loaded.count) kernels); falling back to bilinear where missing.")
            }
            return CompiledKernels(bicubic: bicubic, lanczos: lanczos)
        } catch {
            logger.error("Failed compiling resampling Metal kernels, falling back to bilinear: \(error.localizedDescription, privacy: .public)")
            return CompiledKernels(bicubic: nil, lanczos: nil)
        }
    }()

    /// Returns `image` transformed by `transform` (Core Image pixel space, origin bottom-left), cropped to
    /// `outputExtent`, sampled with `mode`. GPU only (Core Image), never via CPU bitmaps.
    public static func apply(
        _ image: CIImage,
        transform: CGAffineTransform,
        outputExtent: CGRect,
        mode: Resampling
    ) -> CIImage {
        guard !outputExtent.isEmpty, !outputExtent.isNull else {
            return CIImage.empty()
        }

        let det = transform.a * transform.d - transform.b * transform.c
        guard det.isFinite, abs(det) > 1e-12 else {
            return applyBilinear(image, transform: transform, outputExtent: outputExtent)
        }

        let selectedKernel: CIKernel?
        let tapPadding: CGFloat
        switch mode {
        case .bilinear:
            return applyBilinear(image, transform: transform, outputExtent: outputExtent)
        case .bicubic:
            selectedKernel = kernels.bicubic
            tapPadding = 3.0
        case .lanczos:
            selectedKernel = kernels.lanczos
            tapPadding = 4.0
        }

        guard let kernel = selectedKernel else {
            return applyBilinear(image, transform: transform, outputExtent: outputExtent)
        }

        let inv = transform.inverted()
        let invLinear = CIVector(x: inv.a, y: inv.b, z: inv.c, w: inv.d)
        let invTrans = CIVector(x: inv.tx, y: inv.ty)
        let sampler = CISampler(
            image: image,
            options: [
                kCISamplerWrapMode: kCISamplerWrapClamp,
                kCISamplerFilterMode: kCISamplerFilterNearest
            ]
        )

        let roiCallback: CIKernelROICallback = { _, destRect in
            if destRect.isNull || destRect.isInfinite {
                return destRect
            }
            return destRect
                .applying(inv)
                .insetBy(dx: -tapPadding, dy: -tapPadding)
                .integral
        }

        guard let output = kernel.apply(
            extent: outputExtent,
            roiCallback: roiCallback,
            arguments: [sampler, invLinear, invTrans]
        ) else {
            return applyBilinear(image, transform: transform, outputExtent: outputExtent)
        }

        return output.cropped(to: outputExtent)
    }

    private static func applyBilinear(
        _ image: CIImage,
        transform: CGAffineTransform,
        outputExtent: CGRect
    ) -> CIImage {
        let source = image.extent.isInfinite ? image : image.clampedToExtent()
        return source
            .samplingLinear()
            .transformed(by: transform)
            .cropped(to: outputExtent)
    }
}
